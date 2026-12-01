#!/usr/bin/env bash
# Deploy/update OpenHands Agent Canvas: one isolated instance per user from
# OPENHANDS_USERS. Idempotent; does not touch Gitea.
#
# Users removed from OPENHANDS_USERS are stopped but their data is KEPT.
# Delete it explicitly with: sudo 1s openhands purge-user <name> --yes
set -euo pipefail

# shellcheck source=scripts/lib/deploy.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/deploy.sh"

RT_BASE="${RUNTIME_DIR}/openhands"

oh_compose() { # oh_compose USER ARGS...
  local user="$1"; shift
  local d="${ONES_ROOT}/compose/openhands" overlays=()
  if is_true "${OPENHANDS_AGENT_SUDO}"; then overlays+=("${d}/compose.sudo.yml"); else overlays+=("${d}/compose.hardened.yml"); fi
  is_true "${OPENHANDS_DOCKER}" && overlays+=("${d}/compose.docker.yml")
  compose_cmd "${d}" "${RT_BASE}/${user}/compose.env" "${overlays[@]}" -- "$@"
}

# Create a named volume the way Compose would (so it does not warn about a
# volume it did not create). Returns 1 when the volume already exists.
oh_volume_create() { # USER KEY
  local project="${ONES_PREFIX}-openhands-$1" v="${ONES_PREFIX}-openhands-$1-$2"
  docker volume inspect "${v}" >/dev/null 2>&1 && return 1
  docker volume create --label "com.docker.compose.project=${project}" \
    --label "com.docker.compose.volume=$2" "${v}" >/dev/null
}

# One-time move from the old single-container layout: the agent's workspace
# lived in the container's writable layer (lost on every recreate) and the
# container itself published the port that the "net" holder now owns. Some
# instances never created a workspace; there is nothing to copy then.
migrate_legacy_layout() {
  local user="$1" c="${ONES_PREFIX}-openhands-$1" v="${ONES_PREFIX}-openhands-$1-workspace" has_ws=false
  docker container inspect "${c}" >/dev/null 2>&1 || return 0
  docker container inspect "${c}.net" >/dev/null 2>&1 && return 0
  if [[ "$(docker inspect -f '{{.State.Running}}' "${c}")" == true ]]; then
    if docker exec "${c}" test -d /home/openhands/workspace; then has_ws=true; fi
  elif docker cp "${c}:/home/openhands/workspace" - >/dev/null 2>&1; then
    has_ws=true
  fi
  if [[ "${has_ws}" == true ]] && oh_volume_create "${user}" workspace; then
    log "OpenHands ${user}: moving /home/openhands/workspace from the container into volume ${v}"
    if ! docker cp "${c}:/home/openhands/workspace" - \
      | docker run --rm -i --network none -v "${v}:/dst" "${HELPER_IMAGE}" tar -x -C /dst --strip-components=1; then
      docker volume rm "${v}" >/dev/null 2>&1 || true
      die "OpenHands ${user}: workspace migration failed; the old container is untouched."
    fi
  fi
  log "OpenHands ${user}: replacing the old container with the pod layout"
  docker stop -t 60 "${c}" >/dev/null
  docker rm "${c}" >/dev/null
}

# Volumes whose root must belong to the agent (uid 10001): the image has no
# /home/openhands/workspace, so Compose would create that volume root-owned,
# and the Docker sidecar mounts its data volume with nocopy.
prepare_agent_volume() { # USER KEY
  local v="${ONES_PREFIX}-openhands-$1-$2"
  oh_volume_create "$1" "$2" || true
  docker run --rm --network none -v "${v}:/v" "${HELPER_IMAGE}" chown 10001:10001 /v
}

wait_docker() { # USER
  local c="${ONES_PREFIX}-openhands-$1" i
  for ((i = 0; i < 60; i++)); do
    docker exec "${c}" docker version >/dev/null 2>&1 && return 0
    sleep 2
  done
  docker logs --tail 30 "${c}.docker" >&2 2>&1 || true
  die "OpenHands $1: the agent cannot reach its Docker daemon (${c}.docker)."
}

render_user() {
  local user="$1" idx="$2" dir="${RT_BASE}/$1"
  install -d -m 0700 "${dir}"
  # Consumed by write_env through indirection.
  # shellcheck disable=SC2034
  { OH_USER="${user}"; OH_LOCAL_PORT="$(oh_local_port "${idx}")"; OH_SUBNET="$(oh_subnet "${idx}")"; OH_RUNTIME_DIR="${dir}"; }
  write_env "${dir}/compose.env" 0600 ONES_PREFIX OH_USER OH_LOCAL_PORT OH_SUBNET OH_RUNTIME_DIR \
    HELPER_IMAGE OPENHANDS_IMAGE OPENHANDS_CPUS OPENHANDS_MEMORY OPENHANDS_PIDS_LIMIT \
    OPENHANDS_DOCKER_IMAGE OPENHANDS_DOCKER_CPUS OPENHANDS_DOCKER_MEMORY OPENHANDS_DOCKER_PIDS_LIMIT \
    OPENHANDS_DOCKER_APPARMOR_PROFILE
  write_kv "${dir}/canvas.env" 0600 \
    "OH_SESSION_API_KEYS_0=$(oh_user_api_key "${user}")" \
    "OH_SECRET_KEY=$(oh_user_secret_key "${user}")"
}

# The Agent Server API must reject requests without the session key.
verify_auth() {
  local user="$1" port="$2" code
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/api/settings" || true)"
  [[ "${code}" == 401 || "${code}" == 403 ]] || die "SECURITY: OpenHands API of ${user} answered ${code} without an API key (expected 401). Refusing to expose it."
}

main() {
  require_root
  require_config
  config_load_server
  config_validate shared openhands
  require_shared
  ensure_base_dirs

  predeploy_backup openhands "${OPENHANDS_BACKUP_BEFORE_DEPLOY}"

  log "Pulling ${OPENHANDS_IMAGE} (large image, first pull takes a while)"
  ensure_image "${OPENHANDS_IMAGE}"
  ensure_image "${HELPER_IMAGE}"
  if is_true "${OPENHANDS_DOCKER}"; then
    [[ -c /dev/net/tun ]] || die "/dev/net/tun is missing; the agents' rootless Docker cannot start (or set OPENHANDS_DOCKER=false)."
    ensure_image "${OPENHANDS_DOCKER_IMAGE}"
    OPENHANDS_DOCKER_APPARMOR_PROFILE="$(userns_apparmor_profile "${OPENHANDS_DOCKER_APPARMOR_PROFILE}" "OpenHands Docker")"
  fi

  local user port idx active=" "
  while read -r user port; do
    idx="$(oh_user_index "${user}")"
    render_user "${user}" "${idx}"
    migrate_legacy_layout "${user}"
    prepare_agent_volume "${user}" workspace
    if is_true "${OPENHANDS_DOCKER}"; then prepare_agent_volume "${user}" docker; fi
    oh_compose "${user}" up -d --remove-orphans
    active+="${user} "
  done < <(oh_users)

  while read -r user port; do
    idx="$(oh_user_index_get "${user}")"
    wait_healthy "${ONES_PREFIX}-openhands-${user}" 600
    verify_auth "${user}" "$(oh_local_port "${idx}")"
    if is_true "${OPENHANDS_DOCKER}"; then wait_docker "${user}"; fi
    log "OpenHands ${user}: https://${OPENHANDS_DOMAIN}:${port}/"
  done < <(oh_users)

  # Stop instances of users no longer configured (data volumes are kept).
  local c u
  for c in $(docker ps -a --format '{{.Names}}' | grep -E "^${ONES_PREFIX}-openhands-[a-z][a-z0-9-]*$" || true); do
    u="${c#"${ONES_PREFIX}-openhands-"}"
    [[ "${active}" == *" ${u} "* ]] && continue
    log "OpenHands ${u}: no longer configured; stopping (data kept)."
    if [[ -f "${RT_BASE}/${u}/compose.env" ]]; then oh_compose "${u}" down --remove-orphans
    else docker rm -f "${c}" "${c}.docker" "${c}.net" >/dev/null 2>&1 || true; fi
  done

  "${ONES_ROOT}/scripts/certificates/certs.sh" ensure "${OPENHANDS_DOMAIN}"
  mark_deployed openhands
  nginx_apply
  firewall_apply

  if [[ -f "${TLS_DIR}/${OPENHANDS_DOMAIN}/.placeholder" ]]; then
    "${ONES_ROOT}/scripts/certificates/certs.sh" issue "${OPENHANDS_DOMAIN}" \
      || warn "Certificate issuance failed; temporary certificate in use. Retry: sudo 1s certs issue ${OPENHANDS_DOMAIN}"
  fi

  systemd_available && install_backup_timer openhands "${OPENHANDS_BACKUP_SCHEDULE}"
  mark_deployed openhands "$(this_release)"
  "${ONES_ROOT}/scripts/health/health.sh" openhands
  log "OpenHands deployed. Per-user API keys: sudo 1s openhands key <user>  (or on your Mac: scripts/macos/server.sh openhands key <user>)"
}

main "$@"
