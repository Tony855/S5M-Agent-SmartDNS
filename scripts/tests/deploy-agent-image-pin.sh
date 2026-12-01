#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY="$ROOT/scripts/deploy-agent.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

awk '
  /^resolve_image_id\(\)/ { copy=1 }
  copy { print }
  copy && /^}/ { exit }
' "$DEPLOY" >"$TMP/resolve.sh"
[[ -s "$TMP/resolve.sh" ]] || { echo "resolve_image_id function not found" >&2; exit 1; }

docker() {
  [[ "$1" == image && "$2" == inspect && "$3" == --format && "$4" == '{{.Id}}' ]] || {
    echo "unexpected docker invocation: $*" >&2
    return 90
  }
  [[ "${MOCK_INSPECT_FAIL:-0}" != 1 ]] || return 1
  printf '%s\n' "${MOCK_IMAGE_ID:-sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
}
# shellcheck disable=SC1091
source "$TMP/resolve.sh"

IMAGE_ID="$(resolve_image_id ghcr.io/tony855/s5m-agent-smartdns:dev)"
[[ "$IMAGE_ID" == "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]]

if MOCK_IMAGE_ID="not-an-image-id" resolve_image_id test:tag >/dev/null 2>&1; then
  echo "invalid image ID was accepted" >&2
  exit 1
fi
if MOCK_INSPECT_FAIL=1 resolve_image_id test:tag >/dev/null 2>&1; then
  echo "failed image inspect was accepted" >&2
  exit 1
fi

grep -Fq 'IMAGE_ID="$(resolve_image_id "$IMAGE")" || die' "$DEPLOY"
grep -Fq 'args+=("$IMAGE_ID")' "$DEPLOY"
if grep -Fq 'args+=("$IMAGE")' "$DEPLOY"; then
  echo "deployment still launches mutable image reference" >&2
  exit 1
fi
bash -n "$DEPLOY"
echo "Agent deployment immutable local image-ID pinning tests passed."
