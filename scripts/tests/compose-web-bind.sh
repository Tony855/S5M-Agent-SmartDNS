#!/usr/bin/env bash
set -euo pipefail

compose_files=(
  "s5m-agent/docker-compose.yml"
  "s5m-agent/smartdns/docker-compose.example.yml"
)

for compose_file in "${compose_files[@]}"; do
  [[ -f "$compose_file" ]] || { echo "missing $compose_file" >&2; exit 1; }

  grep -Fq '      - "${WEB_BIND_IP:-127.0.0.1}:${WEB_PORT:-80}:80"' "$compose_file" || {
    echo "$compose_file management UI must bind to loopback by default" >&2
    exit 1
  }

  if grep -Eq '^[[:space:]]*-[[:space:]]*"([0-9.]+:)?80:80(/tcp)?"' "$compose_file"; then
    echo "$compose_file contains an unsafe wildcard/default management UI mapping" >&2
    exit 1
  fi
done

# Compose images can be pinned by operators without editing tracked examples.
grep -Fq 'image: ${S5M_AGENT_IMAGE:-ghcr.io/tony855/s5m-agent-smartdns:dev}' s5m-agent/docker-compose.yml
grep -Fq 'image: ${S5M_AGENT_IMAGE:-ghcr.io/tony855/s5m-agent-smartdns:dev}' s5m-agent/smartdns/docker-compose.example.yml
grep -Fq 'image: ${SMARTDNS_IMAGE:-ghcr.io/tony855/smartdns:latest}' docker/smartdns/compose.example.yaml

echo "Agent Compose management Web bindings and image overrides validated."
