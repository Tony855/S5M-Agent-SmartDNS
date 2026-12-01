#!/usr/bin/env bash
set -euo pipefail

script="scripts/s5m-deploy.sh"
[[ -f "$script" ]] || { echo "missing $script" >&2; exit 1; }

grep -Fq 'PORT_WEB_BIND="${PORT_WEB_BIND:-127.0.0.1}"' "$script" || {
  echo "offline deploy must default management UI to loopback" >&2
  exit 1
}
grep -Fq '管理页面绑定地址：${PORT_WEB_BIND}:${PORT_WEB}' "$script" || {
  echo "offline deploy must report the actual management bind address" >&2
  exit 1
}
grep -Fq 'ssh -L ${PORT_WEB}:127.0.0.1:${PORT_WEB}' "$script" || {
  echo "loopback management UI must provide an SSH tunnel example" >&2
  exit 1
}
grep -Fq '本机浏览器访问：http://127.0.0.1:${PORT_WEB}/' "$script" || {
  echo "SSH tunnel instructions must use the local browser endpoint" >&2
  exit 1
}
if grep -Fq '浏览器访问：http://<服务器公网IP>' "$script"; then
  echo "offline deploy must not advertise public-IP access for a loopback-only listener" >&2
  exit 1
fi
bash -n "$script"

echo "Offline Agent deployment access instructions match the configured bind address."
