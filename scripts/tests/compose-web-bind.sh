#!/usr/bin/env bash
set -euo pipefail

compose_file="s5m-agent/docker-compose.yml"
[[ -f "$compose_file" ]] || { echo "missing $compose_file" >&2; exit 1; }

grep -Fq '      - "${WEB_BIND_IP:-127.0.0.1}:${WEB_PORT:-80}:80"' "$compose_file" || {
  echo "Compose management UI must bind to loopback by default" >&2
  exit 1
}

if grep -Eq '^[[:space:]]*-[[:space:]]*"([0-9.]+:)?80:80(/tcp)?"' "$compose_file"; then
  echo "unsafe wildcard/default management UI port mapping found" >&2
  exit 1
fi

echo "Compose management Web binding defaults to loopback."
