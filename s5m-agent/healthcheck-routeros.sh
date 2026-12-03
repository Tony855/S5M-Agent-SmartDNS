#!/bin/sh
set -eu

fail() {
  printf 'RouterOS Agent healthcheck failed: %s\n' "$*" >&2
  exit 1
}

# RouterOS image intentionally excludes SmartDNS. Health is defined by the
# Agent HTTP API and the Mihomo process, not by SmartDNS availability.
wget -q -T 3 -O /dev/null http://127.0.0.1:80/api/config \
  || fail "Agent API is not ready"
pidof mihomo >/dev/null 2>&1 \
  || fail "Mihomo process is not running"

exit 0
