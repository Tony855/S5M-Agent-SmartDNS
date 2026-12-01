#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY_SCRIPT="$ROOT/scripts/deploy-s5m-agent.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
: > "$TMP/docker.log"
cat > "$TMP/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$DOCKER_CALL_LOG"
cmd="$1"; shift || true
get_status() {
  awk -F'|' -v n="$1" '$1 == n { print $2; found=1 } END { if (!found) exit 1 }' "$STATE_FILE"
}
write_state() {
  local name="$1" status="$2" tmp="${STATE_FILE}.tmp"
  awk -F'|' -v n="$name" '$1 != n { print }' "$STATE_FILE" > "$tmp" || true
  printf '%s|%s\n' "$name" "$status" >> "$tmp"
  mv "$tmp" "$STATE_FILE"
  chmod 666 "$STATE_FILE"
}
delete_state() {
  local name="$1" tmp="${STATE_FILE}.tmp"
  awk -F'|' -v n="$name" '$1 != n { print }' "$STATE_FILE" > "$tmp" || true
  mv "$tmp" "$STATE_FILE"
  chmod 666 "$STATE_FILE"
}
case "$cmd" in
  info) exit 0 ;;
  ps)
    if [[ " $* " == *" -a "* ]]; then cut -d'|' -f1 "$STATE_FILE"; fi
    exit 0
    ;;
  pull)
    [[ "${FAIL_PULL:-false}" != "true" ]] || exit 1
    exit 0
    ;;
  stop)
    status="$(get_status "$1")" || exit 1
    [[ "${FAIL_STOP:-false}" != "true" ]] || exit 1
    write_state "$1" stopped
    exit 0
    ;;
  rename)
    status="$(get_status "$1")" || exit 1
    delete_state "$1"
    write_state "$2" "$status"
    exit 0
    ;;
  start)
    write_state "$1" running
    exit 0
    ;;
  run)
    printf '%q\n' "$@" >> "$DOCKER_RUN_ARGS_LOG"
    [[ "${FAIL_RUN:-false}" != "true" ]] || exit 1
    write_state "s5m-agent" running
    echo mock-container-id
    exit 0
    ;;
  inspect)
    name="$1"
    status="$(get_status "$name")" || exit 1
    format=""
    while (($#)); do
      if [[ "$1" == "--format" ]]; then format="$2"; break; fi
      shift
    done
    case "$format" in
      "{{.State.Status}}") printf '%s\n' "$status" ;;
      "{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}") printf '%s\n' "${VERIFY_HEALTH:-healthy}" ;;
      *) printf '{}\n' ;;
    esac
    exit 0
    ;;
  rm)
    [[ "${FAIL_RM:-false}" != "true" ]] || exit 1
    delete_state "${@: -1}"
    exit 0
    ;;
  image)
    if [[ "${1:-}" == "inspect" ]]; then
      if [[ "${2:-}" == "--format" && "${3:-}" == *".Id"* ]]; then
        printf '%s\\n' "${MOCK_IMAGE_ID:-sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
      elif [[ "${2:-}" == "--format" ]]; then
        printf 'https://github.com/Tony855/S5M-Agent-SmartDNS|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'
      else
        printf '%s\\n' "${MOCK_IMAGE_ID:-sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
      fi
    fi
    exit 0
    ;;
  rmi) exit 0 ;;
  logs) exit 0 ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$TMP/bin/docker"

cat > "$TMP/agent.conf" <<EOF
DATA_DIR="$TMP/data"
EOF
printf 's5m-agent|running\n' > "$TMP/state"

run_deploy() {
  sudo env PATH="$TMP/bin:$PATH" \
    DOCKER_CALL_LOG="$TMP/docker.log" DOCKER_RUN_ARGS_LOG="$TMP/docker-run-args.log" \
    STATE_FILE="$TMP/state" CONFIG_FILE="$TMP/agent.conf" "${@:1}" bash "$DEPLOY_SCRIPT" deploy
}

# Registry failure must leave the old container running and untouched.
: > "$TMP/docker.log"
if run_deploy FAIL_PULL=true; then
  echo "deploy unexpectedly succeeded when image pull failed" >&2
  exit 1
fi
[[ "$(cat "$TMP/state")" == "s5m-agent|running" ]]

# A failed stop must abort before rename/run and must preserve the original
# running container and persistent data.
mkdir -p "$TMP/stop-failure-data"
printf 'preserve-me\n' > "$TMP/stop-failure-data/identity"
cat > "$TMP/stop-failure.conf" <<EOF
DATA_DIR="$TMP/stop-failure-data"
EOF
printf 's5m-agent|running\n' > "$TMP/state"
: > "$TMP/docker.log"
if run_deploy CONFIG_FILE="$TMP/stop-failure.conf" FAIL_STOP=true; then
  echo "deploy unexpectedly proceeded after docker stop failure" >&2
  exit 1
fi
[[ "$(cat "$TMP/state")" == "s5m-agent|running" ]]
[[ "$(cat "$TMP/stop-failure-data/identity")" == "preserve-me" ]]
if grep -Eq '^(rename|run) ' "$TMP/docker.log"; then
  echo "stop failure must abort before rename or new container creation" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi

# A failed container removal during explicit wipe must never delete the data
# directory, even though the old container has already stopped.
mkdir -p "$TMP/rm-failure-data"
printf 'preserve-me-too\n' > "$TMP/rm-failure-data/identity"
cat > "$TMP/rm-failure.conf" <<EOF
DATA_DIR="$TMP/rm-failure-data"
EOF
printf 's5m-agent|running\n' > "$TMP/state"
: > "$TMP/docker.log"
if run_deploy CONFIG_FILE="$TMP/rm-failure.conf" FAIL_RM=true FULL_RESET=true \
  WIPE_DATA=true ALLOW_DATA_WIPE=true CONFIRM_DATA_WIPE="DELETE:$TMP/rm-failure-data"; then
  echo "data wipe unexpectedly proceeded after docker rm failure" >&2
  exit 1
fi
[[ -f "$TMP/rm-failure-data/identity" ]]
[[ "$(cat "$TMP/rm-failure-data/identity")" == "preserve-me-too" ]]
[[ "$(cat "$TMP/state")" == "s5m-agent|stopped" ]]

# Exercise the explicit ingress gate independently from Docker and prove the
# old-container deletion is ordered after routed network provisioning.
ingress_fn="$(mktemp)"
trap 'rm -rf "$TMP"; rm -f "$ingress_fn"' EXIT
awk '/^provision_per_client_ingress\(\)/ { copy=1 } copy { print } copy && /^}/ { exit }' "$DEPLOY_SCRIPT" >"$ingress_fn"
log() { :; }
err() { :; }
source "$ingress_fn"
ENABLE_PER_CLIENT_INGRESS=0
provision_per_client_ingress "$TMP/missing-helper" "$TMP/missing-network" "$TMP/missing-firewall"
ENABLE_PER_CLIENT_INGRESS=1
if provision_per_client_ingress "$TMP/missing-helper" "$TMP/missing-network" "$TMP/missing-firewall"; then
  echo "enabled per-client ingress unexpectedly accepted missing host controller/config" >&2
  exit 1
fi
cat >"$TMP/helper" <<'HELPER'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$INGRESS_HELPER_LOG"
exit "${INGRESS_HELPER_EXIT:-0}"
HELPER
chmod +x "$TMP/helper"
: >"$TMP/network.json"
: >"$TMP/firewall.json"
export INGRESS_HELPER_LOG="$TMP/helper.log" INGRESS_HELPER_EXIT=0
provision_per_client_ingress "$TMP/helper" "$TMP/network.json" "$TMP/firewall.json" "s5m-agent.rollback.test"
grep -Fxq "provision --config $TMP/network.json --firewall-config $TMP/firewall.json --previous-container s5m-agent.rollback.test" "$INGRESS_HELPER_LOG"
export INGRESS_HELPER_EXIT=1
if provision_per_client_ingress "$TMP/helper" "$TMP/network.json" "$TMP/firewall.json"; then
  echo "enabled per-client ingress unexpectedly accepted a failed routed network provision" >&2
  exit 1
fi
provision_call_line="$(grep -n '^  if ! provision_per_client_ingress "" "" "" "$backup_container"; then' "$DEPLOY_SCRIPT" | cut -d: -f1)"
backup_delete_line="$(grep -n 'docker rm "${backup_container}"' "$DEPLOY_SCRIPT" | head -n1 | cut -d: -f1)"
rollback_apply_line="$(grep -n 'controller.py apply' "$DEPLOY_SCRIPT" | head -n1 | cut -d: -f1)"
rollback_reprovision_line="$(grep -n 'network-lifecycle.py provision' "$DEPLOY_SCRIPT" | head -n1 | cut -d: -f1)"
[[ -n "$provision_call_line" && -n "$backup_delete_line" && -n "$rollback_apply_line" && -n "$rollback_reprovision_line" ]]
(( provision_call_line < backup_delete_line && rollback_apply_line < rollback_reprovision_line )) || {
  echo "legacy deployer must provision ingress before deleting its rollback container" >&2
  exit 1
}

echo "Legacy Agent deployment stop, data-wipe safety and rollback paths verified."
