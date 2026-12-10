#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY="$ROOT/scripts/deploy-s5m-agent.sh"
BLOCK="$ROOT/.deploy-s5m-agent-do-recreate.$"
trap 'rm -f "$BLOCK"' EXIT

bash -n "$DEPLOY"
awk '/^do_recreate\(\)/ { copy=1 } copy { print } copy && /^}$/ { exit }' "$DEPLOY" > "$BLOCK"
[[ -s "$BLOCK" ]]

if grep -Eiq 'restore_previous_container|restore_wiped_data|rollback_recreate|validate_wipe_archive|BACKUP_NAME|docker rename|docker start|docker restart|docker rm -f' "$BLOCK"; then
  echo "Agent menu deploy still contains automatic rollback behavior" >&2
  grep -niE 'restore_previous_container|restore_wiped_data|rollback_recreate|validate_wipe_archive|BACKUP_NAME|docker rename|docker start|docker restart|docker rm -f' "$BLOCK" >&2 || true
  exit 1
fi

grep -Fq 'stop_container_checked "${CONTAINER_NAME}"' "$BLOCK"
grep -Fq 'docker rm "${CONTAINER_NAME}"' "$BLOCK"
grep -Fq 'docker run -d' "$BLOCK"
grep -Fq '候选容器启动命令失败；保留现场，不恢复旧容器' "$BLOCK"
grep -Fq '候选容器健康检查未通过；保留容器和日志，不恢复旧容器' "$BLOCK"
grep -Fq 'per-client ingress provisioning 未完成；保留候选容器和诊断现场，不恢复旧容器' "$BLOCK"
grep -Fq 'docker logs --tail=100 "${CONTAINER_NAME}"' "$BLOCK"

grep -Fq 'mktemp --suffix=.tar.gz "${DATA_DIR}.backup.' "$BLOCK"
grep -Fq 'chmod 0600 -- "${wipe_backup_path}"' "$BLOCK"
grep -Fq 'tar -tzf "${wipe_backup_path}"' "$BLOCK"
grep -Fq '数据备份已验证并永久保留' "$BLOCK"
if grep -Eiq 'tar .* -xzf|tar .*--extract|rm -f -- "${wipe_backup_path}"' "$BLOCK"; then
  echo "Agent menu deploy still extracts or deletes its full-reset archive" >&2
  exit 1
fi

grep -Fq 'confirm_data_wipe' "$DEPLOY"
grep -Fq 'provision_per_client_ingress "" "" ""' "$BLOCK"
if grep -Fq -- '--previous-container' "$BLOCK"; then
  echo "Agent menu deploy still uses a previous-container fallback" >&2
  exit 1
fi

echo "Agent menu deployment fail-stop contract passed"
