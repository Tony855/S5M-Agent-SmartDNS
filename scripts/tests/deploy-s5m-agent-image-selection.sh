#!/usr/bin/env bash
set -euo pipefail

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
    if [[ "${3:-}" == "--format" ]]; then
      if [[ "${4:-}" == *".Id"* ]]; then
        printf 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'
      elif [[ "${MOCK_SOURCE_FAIL:-0}" == 1 ]]; then
        printf 'https://github.com/Tony855/S5M-Master|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'
      else
        printf 'https://github.com/Tony855/S5M-Agent-SmartDNS|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'
      fi
    fi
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
  printf '20\n0\n' | sudo env PATH="$TMP/bin:$PATH" \
    CONFIG_FILE="$config" DOCKER_CALL_LOG="$TMP/docker.log" "$@" \
    bash "$SCRIPT" menu >"$TMP/output.log" 2>&1
}

# Successful pull selects and persists only the no-SmartDNS image.
cat > "$TMP/success.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:latest
CONF
: > "$TMP/docker.log"
run_menu "$TMP/success.conf"
grep -Fxq 'IMAGE=ghcr.io/tony855/s5m-agent-no-smartdns:latest' "$TMP/success.conf"
grep -Fq 'pull ghcr.io/tony855/s5m-agent-no-smartdns:latest' "$TMP/docker.log"
grep -Fq 'https://github.com/Tony855/S5M-Agent-SmartDNS' "$TMP/output.log"
if grep -Eq '^(stop|rm|run|restart) ' "$TMP/docker.log"; then
  echo "Image selection unexpectedly changed container lifecycle" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi

# Failed pull must not change the selected image or persisted configuration.
cat > "$TMP/failure.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:latest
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
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:latest
CONF
cp "$TMP/inspect-failure.conf" "$TMP/inspect-failure.expected"
: > "$TMP/docker.log"
run_menu "$TMP/inspect-failure.conf" MOCK_INSPECT_FAIL=1
cmp -s "$TMP/inspect-failure.expected" "$TMP/inspect-failure.conf"

# A successful registry pull with an image from the wrong repository must not
# switch the configured image or touch the running container.
cat > "$TMP/wrong-source.conf" <<'CONF'
IMAGE=ghcr.io/tony855/s5m-agent-smartdns:latest
CONF
cp "$TMP/wrong-source.conf" "$TMP/wrong-source.expected"
: > "$TMP/docker.log"
run_menu "$TMP/wrong-source.conf" MOCK_SOURCE_FAIL=1
cmp -s "$TMP/wrong-source.expected" "$TMP/wrong-source.conf"
if grep -Eq '^(stop|rm|run|restart) ' "$TMP/docker.log"; then
  echo "Wrong-source image unexpectedly changed container lifecycle" >&2
  cat "$TMP/docker.log" >&2
  exit 1
fi
grep -Fq '镜像来源不匹配' "$TMP/output.log"

echo "No-SmartDNS image pull selection and failure-path tests passed."


# Explicit data wipe must create and verify an external archive before removing
# either the old container or its persistent data directory.
grep -Fq '破坏性清理前备份持久化数据到' "$SCRIPT"
grep -Fq '数据备份失败，拒绝删除数据' "$SCRIPT"
grep -Fq 'tar -tzf "${backup_path}"' "$SCRIPT"
backup_line="$(grep -nF 'tar -C "$(dirname "${DATA_DIR}")" -czf "${backup_path}" "$(basename "${DATA_DIR}")"' "$SCRIPT" | cut -d: -f1)"
container_remove_line="$(grep -nF 'docker rm "${CONTAINER_NAME}"' "$SCRIPT" | head -n1 | cut -d: -f1)"
data_remove_line="$(grep -nF 'rm -rf -- "${DATA_DIR}"' "$SCRIPT" | head -n1 | cut -d: -f1)"
[[ -n "$backup_line" && -n "$container_remove_line" && -n "$data_remove_line" ]]
(( backup_line < container_remove_line && backup_line < data_remove_line ))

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

