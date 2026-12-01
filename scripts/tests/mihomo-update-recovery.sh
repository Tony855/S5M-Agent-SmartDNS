#!/usr/bin/env bash
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/recover-mihomo-update.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LOCK="$TMP/run/lock/s5m-server/mihomo-update.lock"
PENDING="$TMP/state/.mihomo-update.pending"
BACKUP="$TMP/mihomo.bak"
BINARY="$TMP/mihomo-dir/mihomo"
mkdir -p "$TMP/state" "$(dirname "$LOCK")" "$TMP/mihomo-dir" "$TMP/bin"
: > "$LOCK"
chmod 0660 "$LOCK"

write_version() {
  local path="$1" version="$2"
  cat > "$path" <<EOF
#!/bin/sh
echo "Mihomo Meta $version linux amd64"
EOF
  chmod 0755 "$path"
}
run_recovery() {
  MIHOMO_UPDATE_LOCK_FILE="$LOCK" \
  MIHOMO_UPDATE_PENDING_FILE="$PENDING" \
  MIHOMO_UPDATE_BACKUP_FILE="$BACKUP" \
  MIHOMO_UPDATE_BINARY_FILE="$BINARY" \
    bash "$SCRIPT"
}
write_marker() {
  local version="$1"
  printf '%s\n' "$version" > "$PENDING"
  if [[ -f "$BACKUP" ]]; then
    sha256sum "$BACKUP" | awk '{print $1}' >> "$PENDING"
  fi
}

# A pending update with an unlocked transaction restores the verified backup.
write_version "$BACKUP" v1.2.3
write_version "$BINARY" v2.0.0
write_marker v1.2.3
run_recovery
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v1.2.3" ]]
[[ ! -e "$PENDING" ]]

# While the updater/installer owns the shared lock, recovery must not race it.
write_version "$BINARY" v2.0.0
write_marker v1.2.3
touch "$TMP/mihomo-dir/.mihomo-candidate-stale" "$TMP/mihomo-dir/.mihomo-copy-stale" "$TMP/mihomo-dir/.mihomo-recovery.stale"
touch "$TMP/state/.mihomo-update-journal-stale"
touch "$TMP/symlink-target"
ln -s "$TMP/symlink-target" "$TMP/mihomo-dir/.mihomo-candidate-link"
(
  flock -n 8
  run_recovery
) 8>"$LOCK"
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v2.0.0" ]]
[[ -s "$PENDING" ]]
[[ -e "$TMP/mihomo-dir/.mihomo-candidate-stale" ]]
[[ -e "$TMP/state/.mihomo-update-journal-stale" ]]
run_recovery
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v1.2.3" ]]
[[ ! -e "$PENDING" ]]
[[ ! -e "$TMP/mihomo-dir/.mihomo-candidate-stale" ]]
[[ ! -e "$TMP/mihomo-dir/.mihomo-copy-stale" ]]
[[ ! -e "$TMP/mihomo-dir/.mihomo-recovery.stale" ]]
[[ ! -e "$TMP/state/.mihomo-update-journal-stale" ]]
[[ -L "$TMP/mihomo-dir/.mihomo-candidate-link" ]]

# A digest mismatch must fail closed without replacing the installed binary.
write_version "$BACKUP" v1.2.3
write_version "$BINARY" v2.0.0
write_marker v1.2.3
printf 'tampered backup\n' > "$BACKUP"
if run_recovery; then
  echo "recovery unexpectedly accepted a backup with a digest mismatch" >&2
  exit 1
fi
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v2.0.0" ]]
[[ -s "$PENDING" ]]

# Legacy version-only markers remain recoverable for upgrades interrupted by
# the immediately preceding release, which did not persist a backup digest.
write_version "$BACKUP" v1.2.3
write_version "$BINARY" v2.0.0
printf 'v1.2.3\n' > "$PENDING"
run_recovery
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v1.2.3" ]]
[[ ! -e "$PENDING" ]]

# Recovery must also restore a missing installed binary; systemd must not
# gate ExecStartPre on ConditionPathExists for the binary itself.
write_version "$BACKUP" v1.2.3
rm -f "$BINARY"
write_marker v1.2.3
run_recovery
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')" == "v1.2.3" ]]
[[ ! -e "$PENDING" ]]

# Missing backup fails closed and preserves the marker for operator diagnosis.
write_version "$BINARY" v2.0.0
write_marker v1.2.3
rm -f "$BACKUP"
if run_recovery; then
  echo "recovery unexpectedly accepted a missing backup" >&2
  exit 1
fi
[[ -s "$PENDING" ]]

# Recovery must reject a symlinked lock file rather than following it.
write_version "$BACKUP" v1.2.3
write_version "$BINARY" v2.0.0
write_marker v1.2.3
mv "$LOCK" "$TMP/real-lock"
ln -s "$TMP/real-lock" "$LOCK"
if run_recovery; then
  echo "recovery unexpectedly followed a symlinked lock file" >&2
  exit 1
fi
rm -f "$LOCK"
mv "$TMP/real-lock" "$LOCK"
[[ "$( "$BINARY" -v | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' )" == "v2.0.0" ]]
[[ -s "$PENDING" ]]

# Recovery markers must never be followed through symlinks, including links
# whose targets are valid marker files or do not exist.
write_version "$BINARY" v2.0.0
write_marker v1.2.3
cp "$PENDING" "$TMP/valid-marker-target"
rm -f "$PENDING"
ln -s "$TMP/valid-marker-target" "$PENDING"
if run_recovery; then
  echo "recovery unexpectedly followed a symlinked marker" >&2
  exit 1
fi
[[ -L "$PENDING" ]]
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\\.[0-9]+\\.[0-9]+')" == "v2.0.0" ]]
rm -f "$PENDING"
ln -s "$TMP/missing-marker-target" "$PENDING"
if run_recovery; then
  echo "recovery unexpectedly ignored a dangling symlinked marker" >&2
  exit 1
fi
[[ -L "$PENDING" ]]
[[ "$("$BINARY" -v | grep -oE 'v[0-9]+\\.[0-9]+\\.[0-9]+')" == "v2.0.0" ]]
rm -f "$PENDING"

# Cleanup also runs on normal starts when no recovery journal is present.
rm -f "$PENDING"
touch "$TMP/mihomo-dir/.mihomo-candidate-no-journal"
touch "$TMP/state/.mihomo-update-journal-no-journal"
run_recovery
[[ ! -e "$TMP/mihomo-dir/.mihomo-candidate-no-journal" ]]
[[ ! -e "$TMP/state/.mihomo-update-journal-no-journal" ]]

echo "Mihomo interrupted-update recovery tests passed."
