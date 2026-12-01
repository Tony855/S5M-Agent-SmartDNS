#!/usr/bin/env bash
set -euo pipefail
set -x

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-s5m-agent.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$DOCKER_CALL_LOG"
case "${1:-} ${2:-}" in
  "info") exit 0 ;;
  "pull"*)
    [[ "${MOCK_PULL_FAIL:-0}" != 1 ]] || exit 1
    exit 0
    ;;
  "image inspect")
    [[ "${MOCK_INSPECT_FAIL:-0}" != 1 ]] || exit 1
    printf '%s\\n' 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    exit 0
    ;;
  "ps"*) exit 0 ;;
  *) exit 0 ;;
esac
DOCKER
chmod +x "$TMP/bin/docker"

run_menu() {
  local config="$1"
  shift
  sudo chown root:root "$config"
  sudo chmod 0600 "$config"
  if ! printf '20\n0\n' | sudo env PATH="$TMP/bin:$PATH" \
    CONFIG_FILE="$config" DOCKER_CALL_LOG="$TMP/docker.log" "$@" \
    bash "$SCRIPT" menu >"$TMP/output.log" 2>&1; then
    cat "$TMP/output.log" >&2
    return 1
  fi
}

# Successful pull selects and persists only the no-SmartDNS image.
cat > "$TMP/success.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
CONF
: > "$TMP/docker.log"
run_menu "$TMP/success.conf"
sudo grep -Fxq 'IMAGE=ghcr.io/tony855/s5m-agent:dev' "$TMP/success.conf"
grep -Fq 'pull ghcr.io/tony855/s5m-agent:dev' "$TMP/docker.log"
if grep -Eq '^(stop|rm|run|restart) ' "$TMP/docker.log"; then
  echo "Image selection unexpectedly changed container lifecycle" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi

# Failed pull must not change the selected image or persisted configuration.
cat > "$TMP/failure.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
CONF
cp "$TMP/failure.conf" "$TMP/failure.expected"
: > "$TMP/docker.log"
run_menu "$TMP/failure.conf" MOCK_PULL_FAIL=1
cmp -s "$TMP/failure.expected" "$TMP/failure.conf"
if grep -Eq '^(stop|rm|run|restart) ' "$TMP/docker.log"; then
  echo "Failed image pull unexpectedly changed container lifecycle" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi

# A successful pull followed by a failed local inspect must also keep selection.
cat > "$TMP/inspect-failure.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
CONF
cp "$TMP/inspect-failure.conf" "$TMP/inspect-failure.expected"
: > "$TMP/docker.log"
run_menu "$TMP/inspect-failure.conf" MOCK_INSPECT_FAIL=1
cmp -s "$TMP/inspect-failure.expected" "$TMP/inspect-failure.conf"

# Saving configuration must round-trip arrays and use private file permissions.
cat > "$TMP/roundtrip.conf" <<'CONF'
CONTAINER_NAME='agent test'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
PORT_MAP=("-p" "127.0.0.1:8080:80/tcp")
DEVICE_MAP=("--device" "/dev/net/tun:/dev/net/tun")
CAP_ADD=("--cap-add" "NET_ADMIN")
EXTRA_ENVS=("-e" "CUSTOM_VALUE=hello world")
CONF
sudo chown root:root "$TMP/roundtrip.conf"
sudo chmod 0600 "$TMP/roundtrip.conf"
printf '21\n0\n' | sudo env PATH="$TMP/bin:$PATH" \
  CONFIG_FILE="$TMP/roundtrip.conf" DOCKER_CALL_LOG="$TMP/docker.log" \
  bash "$SCRIPT" menu >"$TMP/save-config.log" 2>&1
sudo test "$(stat -c '%a' "$TMP/roundtrip.conf")" = "600"
sudo bash -c '
  source "$1"
  [[ "$CONTAINER_NAME" == "agent test" ]]
  [[ "${PORT_MAP[*]}" == "-p 127.0.0.1:8080:80/tcp" ]]
  [[ "${DEVICE_MAP[*]}" == "--device /dev/net/tun:/dev/net/tun" ]]
  [[ "${CAP_ADD[*]}" == "--cap-add NET_ADMIN" ]]
  [[ "${EXTRA_ENVS[*]}" == "-e CUSTOM_VALUE=hello world" ]]
' _ "$TMP/roundtrip.conf"

echo "No-SmartDNS image pull selection, config round-trip and failure-path tests passed."

# Config files are executable shell input: reject symlinks and non-private files.
cat > "$TMP/insecure.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
CONF
sudo chown root:root "$TMP/insecure.conf"
sudo chmod 0666 "$TMP/insecure.conf"
if sudo env PATH="$TMP/bin:$PATH" CONFIG_FILE="$TMP/insecure.conf" \
  DOCKER_CALL_LOG="$TMP/docker.log" bash "$SCRIPT" menu </dev/null >"$TMP/insecure.log" 2>&1; then
  echo "world-readable config unexpectedly loaded" >&2
  exit 1
fi
grep -Fq '配置文件必须由 root 拥有且权限不得向组或其他用户开放' "$TMP/insecure.log"

ln -s "$TMP/success.conf" "$TMP/config-link.conf"
if sudo env PATH="$TMP/bin:$PATH" CONFIG_FILE="$TMP/config-link.conf" \
  DOCKER_CALL_LOG="$TMP/docker.log" bash "$SCRIPT" menu </dev/null >"$TMP/symlink.log" 2>&1; then
  echo "symlink config unexpectedly loaded" >&2
  exit 1
fi
grep -Fq '拒绝加载非普通文件或符号链接配置' "$TMP/symlink.log"

# Legacy root-owned readable configs remain loadable but are tightened before sourcing.
cat > "$TMP/legacy-readable.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:dev
CONF
sudo chown root:root "$TMP/legacy-readable.conf"
sudo chmod 0644 "$TMP/legacy-readable.conf"
sudo env PATH="$TMP/bin:$PATH" CONFIG_FILE="$TMP/legacy-readable.conf" \
  DOCKER_CALL_LOG="$TMP/docker.log" bash "$SCRIPT" menu </dev/null >"$TMP/legacy-readable.log" 2>&1
sudo test "$(stat -c '%a' "$TMP/legacy-readable.conf")" = "600"



# Full reset archives and verifies data before removal, and retains the prior
# container as a rollback target until replacement health and ingress checks pass.
grep -Fq '数据备份及完整性校验通过' "$SCRIPT"
grep -Fq 'tar -tzf "${wipe_backup_path}"' "$SCRIPT"
grep -Fq 'docker rename "${CONTAINER_NAME}" "${backup_container}"' "$SCRIPT"
grep -Fq 'restore_wiped_data "${wipe_backup_path}"' "$SCRIPT"
grep -Fq 'docker rm "${backup_container}"' "$SCRIPT"
provision_line="$(grep -nF 'if ! provision_per_client_ingress "" "" "" "$backup_container"; then' "$SCRIPT" | cut -d: -f1)"
rollback_cleanup_line="$(grep -nF 'docker rm "${backup_container}"' "$SCRIPT" | cut -d: -f1)"
[[ -n "$provision_line" && -n "$rollback_cleanup_line" ]]
(( provision_line < rollback_cleanup_line ))

# The legacy automatic deploy entry point must preserve data by default.
grep -Fqx 'FULL_RESET="${FULL_RESET:-false}"' "$SCRIPT"
grep -Fqx 'WIPE_DATA="${WIPE_DATA:-false}"' "$SCRIPT"
grep -Fq 'if [[ "${wipe_data}" == "true" ]] && ! confirm_data_wipe; then' "$SCRIPT"

# A non-interactive full reset without an explicit path confirmation must stop
# before touching any container, image, or data directory.
: > "$TMP/docker.log"
if sudo env PATH="$TMP/bin:$PATH" CONFIG_FILE="$TMP/empty.conf" \
  DATA_DIR="$TMP/auto-reset-data" DOCKER_CALL_LOG="$TMP/docker.log" FULL_RESET=true \
  bash "$SCRIPT" deploy >"$TMP/auto-reset.log" 2>&1; then
  echo "Automatic full reset unexpectedly proceeded without data-wipe consent" >&2
  cat "$TMP/auto-reset.log" >&2
  exit 1
fi
if grep -Eq '^(stop|rm|run|pull|rmi|image prune) ' "$TMP/docker.log"; then
  echo "Unconfirmed full reset touched Docker resources" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi
grep -Fq 'ALLOW_DATA_WIPE=true' "$TMP/auto-reset.log"

