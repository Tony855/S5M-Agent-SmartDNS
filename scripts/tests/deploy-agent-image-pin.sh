#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
IMAGE_ID_OK="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

mock_docker() {
  [[ "$1" == image && "$2" == inspect && "$3" == --format && "$4" == '{{.Id}}' ]] || {
    echo "unexpected docker invocation: $*" >&2
    return 90
  }
  [[ "${MOCK_INSPECT_FAIL:-0}" != 1 ]] || return 1
  printf '%s\n' "${MOCK_IMAGE_ID:-$IMAGE_ID_OK}"
}

for deploy_script in scripts/deploy-agent.sh scripts/deploy-s5m-agent.sh; do
  awk '
    /^resolve_image_id\(\)/ { copy=1 }
    copy { print }
    copy && /^}/ { exit }
  ' "$ROOT/$deploy_script" >"$TMP/resolve.sh"
  [[ -s "$TMP/resolve.sh" ]] || { echo "$deploy_script: resolver missing" >&2; exit 1; }

  docker() { mock_docker "$@"; }
  err() { :; }
  # shellcheck disable=SC1091
  source "$TMP/resolve.sh"

  resolved="$(resolve_image_id ghcr.io/tony855/s5m-agent-smartdns:dev)"
  [[ "$resolved" == "$IMAGE_ID_OK" ]]

  if MOCK_IMAGE_ID="not-an-image-id" resolve_image_id test:tag >/dev/null 2>&1; then
    echo "$deploy_script: invalid image ID was accepted" >&2
    exit 1
  fi
  if MOCK_INSPECT_FAIL=1 resolve_image_id test:tag >/dev/null 2>&1; then
    echo "$deploy_script: failed image inspect was accepted" >&2
    exit 1
  fi
done

agent="$ROOT/scripts/deploy-agent.sh"
legacy="$ROOT/scripts/deploy-s5m-agent.sh"
grep -Fq 'IMAGE_ID="$(resolve_image_id "$IMAGE")" || die' "$agent"
grep -Fq 'args+=("$IMAGE_ID")' "$agent"
if grep -Fq 'args+=("$IMAGE")' "$agent"; then
  echo "deploy-agent.sh still launches mutable image reference" >&2
  exit 1
fi

grep -Fq 'image_id="$(resolve_image_id "${IMAGE}")"' "$legacy"
grep -Fq '"${image_id}" >/dev/null; then' "$legacy"
if grep -Fq '"${IMAGE}" >/dev/null; then' "$legacy"; then
  echo "deploy-s5m-agent.sh still launches mutable image reference" >&2
  exit 1
fi

bash -n "$agent" "$legacy"

# Both deploy entry points must verify OCI source and a full Git revision.
for deploy_script in scripts/deploy-agent.sh scripts/deploy-s5m-agent.sh; do
  awk '
    /^verify_image_provenance\(\)/ { copy=1 }
    copy { print }
    copy && /^}/ { exit }
  ' "$ROOT/$deploy_script" >"$TMP/provenance.sh"
  [[ -s "$TMP/provenance.sh" ]] || { echo "$deploy_script: provenance verifier missing" >&2; exit 1; }
  log() { :; }
  err() { :; }
  docker() {
    [[ "$1" == image && "$2" == inspect && "$3" == --format ]] || return 90
    case "${MOCK_PROVENANCE:-valid}" in
      valid) printf 'https://github.com/Tony855/S5M-Agent-SmartDNS|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n' ;;
      wrong-source) printf 'https://github.com/Tony855/S5M-Master|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n' ;;
      missing-revision) printf 'https://github.com/Tony855/S5M-Agent-SmartDNS|\\n' ;;
    esac
  }
  # shellcheck disable=SC1091
  source "$TMP/provenance.sh"
  verify_image_provenance test:latest
  if MOCK_PROVENANCE=wrong-source verify_image_provenance test:latest >/dev/null 2>&1; then
    echo "$deploy_script accepted an image from the wrong repository" >&2
    exit 1
  fi
  if MOCK_PROVENANCE=missing-revision verify_image_provenance test:latest >/dev/null 2>&1; then
    echo "$deploy_script accepted an image without a Git revision" >&2
    exit 1
  fi
done

grep -Fq 'IMAGE="ghcr.io/tony855/s5m-agent-smartdns:latest"' scripts/deploy-agent.sh
grep -Fq 'IMAGE="ghcr.io/tony855/s5m-agent-smartdns:latest"' scripts/deploy-s5m-agent.sh
grep -Fq 'NO_SMARTDNS_IMAGE="ghcr.io/tony855/s5m-agent-no-smartdns:latest"' scripts/deploy-s5m-agent.sh

echo "Agent deployment immutable image-ID and OCI provenance tests passed."
