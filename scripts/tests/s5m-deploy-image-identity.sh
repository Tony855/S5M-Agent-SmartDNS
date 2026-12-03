#!/usr/bin/env bash
# Regression tests for strict offline image identity and architecture checks.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY="$ROOT/scripts/s5m-deploy.sh"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

awk '
  /^pin_imported_image\(\) \{$/ { capture=1 }
  capture { print }
  capture && /^\}$/ { exit }
' "$DEPLOY" >"$tmp"
grep -q '^pin_imported_image() {$' "$tmp"
# shellcheck disable=SC1090
source "$tmp"

IMAGE_SRC="s5m-agent:amd64-test"
IMAGE_LOCAL="s5m-agent:local"
IMAGE_ID="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
PLATFORM="linux/amd64"
TAGGED=0
TAG_FAIL=0
MISSING=0
LOCAL_ID_OVERRIDE=""

die() { printf 'expected rejection: %s\n' "$*" >&2; return 1; }
log() { :; }

docker() {
  if [[ "$1" == image && "$2" == inspect ]]; then
    local format="$4" ref="$5"
    [[ "$MISSING" == 0 ]] || return 1
    case "$format" in
      '{{.Os}}/{{.Architecture}}') [[ "$ref" == "$IMAGE_SRC" ]] || return 2; printf '%s\n' "$PLATFORM" ;;
      '{{.Id}}')
        if [[ "$ref" == "$IMAGE_SRC" ]]; then printf '%s\n' "$IMAGE_ID"
        elif [[ "$ref" == "$IMAGE_LOCAL" ]]; then printf '%s\n' "${LOCAL_ID_OVERRIDE:-$IMAGE_ID}"
        else return 3
        fi
        ;;
      *) return 4 ;;
    esac
  elif [[ "$1" == tag && "$2" == "$IMAGE_SRC" && "$3" == "$IMAGE_LOCAL" ]]; then
    [[ "$TAG_FAIL" == 0 ]] || return 1
    TAGGED=1
  else
    printf 'unexpected docker invocation: %s\n' "$*" >&2
    return 90
  fi
}

pin_imported_image
[[ "$TAGGED" == 1 ]] || { echo "validated source image was not tagged" >&2; exit 1; }

TAGGED=0
PLATFORM="linux/arm64"
if pin_imported_image; then echo "ARM64 image must be rejected by AMD64 installer" >&2; exit 1; fi
[[ "$TAGGED" == 0 ]] || { echo "wrong-architecture image was tagged" >&2; exit 1; }

PLATFORM="linux/amd64"
MISSING=1
if pin_imported_image; then echo "missing expected image must be rejected" >&2; exit 1; fi
MISSING=0

LOCAL_ID_OVERRIDE="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
if pin_imported_image; then echo "mismatched local tag identity must be rejected" >&2; exit 1; fi
LOCAL_ID_OVERRIDE=""

TAG_FAIL=1
if pin_imported_image; then echo "tag failure must be rejected" >&2; exit 1; fi

if grep -Fq 'docker images --format' "$DEPLOY"; then
  echo "unsafe arbitrary local image fallback remains in deployment script" >&2
  exit 1
fi

echo "offline image identity and architecture tests passed"
