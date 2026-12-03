#!/usr/bin/env bash
set -Eeuo pipefail
command -v getfacl >/dev/null
command -v setfacl >/dev/null
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/data/nested"
printf 'fixture\n' > "$tmp/data/nested/file"
chmod 0750 "$tmp/data"
chmod 0640 "$tmp/data/nested/file"
setfacl -m u:65534:r-- "$tmp/data/nested/file"
setfacl -m d:u:65534:r-x "$tmp/data"
getfacl --recursive --physical --absolute-names --numeric "$tmp/data" > "$tmp/metadata.acl"
chown -R 65534:65534 "$tmp/data"
chmod -R go-rwx "$tmp/data"
setfacl --restore="$tmp/metadata.acl"
[[ "$(stat -c '%u:%g:%a' "$tmp/data")" == "0:0:750" ]]
[[ "$(stat -c '%u:%g:%a' "$tmp/data/nested/file")" == "0:0:640" ]]
getfacl -cpn "$tmp/data/nested/file" | grep -qx 'user:65534:r--'
getfacl -cpn "$tmp/data" | grep -qx 'default:user:65534:r-x'
echo "Server installer data-directory metadata/ACL restore verified."
