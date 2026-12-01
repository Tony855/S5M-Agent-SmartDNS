#!/usr/bin/env bash
set -euo pipefail

assert_image_override() {
  local file="$1" variable="$2" default_image="$3"
  [[ -f "$file" ]] || { echo "missing Compose file: $file" >&2; exit 1; }
  grep -Fq "image: ${${variable}:-${default_image}}" "$file" || {
    echo "$file must use ${variable} with the documented default" >&2
    exit 1
  }
  local count
  count="$(grep -Fc "image: ${${variable}:-${default_image}}" "$file")"
  [[ "$count" == 1 ]] || { echo "$file has unexpected image override count: $count" >&2; exit 1; }
}

assert_image_override "s5m-agent/docker-compose.yml" "S5M_AGENT_IMAGE" "ghcr.io/tony855/s5m-agent-smartdns:dev"
assert_image_override "s5m-agent/smartdns/docker-compose.example.yml" "S5M_AGENT_IMAGE" "ghcr.io/tony855/s5m-agent-smartdns:dev"
assert_image_override "docker/smartdns/compose.example.yaml" "SMARTDNS_IMAGE" "ghcr.io/tony855/smartdns:latest"
assert_image_override "server/docker-compose.yml" "MIHOMO_IMAGE" "metacubex/mihomo:v1.19.12"

grep -Fq 'S5M_AGENT_IMAGE' docs/AGENT-DEPLOYMENT.md
grep -Fq 'SMARTDNS_IMAGE' docs/AGENT-DEPLOYMENT.md
grep -Fq 'MIHOMO_IMAGE' docs/AGENT-DEPLOYMENT.md
grep -Fq 'manifest-list/index digest' docs/AGENT-DEPLOYMENT.md

echo "Compose image override references and production digest guidance verified."
