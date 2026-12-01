#!/usr/bin/env bash
set -euo pipefail

LOCK_FILE="${MIHOMO_UPDATE_LOCK_FILE:-/var/lib/s5m-server/.mihomo-update.lock}"
PENDING_FILE="${MIHOMO_UPDATE_PENDING_FILE:-/var/lib/s5m-server/.mihomo-update.pending}"
BACKUP_FILE="${MIHOMO_UPDATE_BACKUP_FILE:-/opt/mihomo/mihomo.bak}"
BINARY_FILE="${MIHOMO_UPDATE_BINARY_FILE:-/opt/mihomo/mihomo}"
MIHOMO_DIR="$(dirname "$BINARY_FILE")"
STATE_DIR="$(dirname "$PENDING_FILE")"

[[ -e "$PENDING_FILE" ]] || exit 0

# A live updater or installer owns this lock while it intentionally starts
# Mihomo. Only a later, independent service start may consume the crash marker.
exec 9<>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Mihomo update lock is held; skipping crash recovery during an active transaction."
  exit 0
fi
[[ -e "$PENDING_FILE" ]] || exit 0

if [[ ! -s "$PENDING_FILE" || ! -f "$PENDING_FILE" ]]; then
  echo "Invalid Mihomo update recovery marker: $PENDING_FILE" >&2
  exit 1
fi
EXPECTED_VERSION="$(tr -d '\r\n' < "$PENDING_FILE")"
if [[ ! "$EXPECTED_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Invalid previous Mihomo version in recovery marker." >&2
  exit 1
fi
if [[ ! -s "$BACKUP_FILE" || ! -f "$BACKUP_FILE" ]]; then
  echo "Mihomo recovery backup is missing or empty; refusing to start an unverified binary." >&2
  exit 1
fi

TMP_FILE="$(mktemp "$MIHOMO_DIR/.mihomo-recovery.XXXXXX")"
trap 'rm -f "$TMP_FILE"' EXIT
install -m 0755 "$BACKUP_FILE" "$TMP_FILE"
sync -f "$TMP_FILE"
mv -f "$TMP_FILE" "$BINARY_FILE"
sync -f "$MIHOMO_DIR"

ACTUAL_VERSION="$("$BINARY_FILE" -v 2>&1 | sed -nE 's/.*(v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1 || true)"
if [[ "$ACTUAL_VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "Restored Mihomo version mismatch: expected $EXPECTED_VERSION, got ${ACTUAL_VERSION:-unknown}." >&2
  exit 1
fi

rm -f "$PENDING_FILE"
sync -f "$STATE_DIR"
echo "Recovered Mihomo to verified previous version $EXPECTED_VERSION after an interrupted update."
