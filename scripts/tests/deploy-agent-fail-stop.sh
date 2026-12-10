#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
DEPLOY="$ROOT/scripts/deploy-agent.sh"

bash -n "$DEPLOY"

if grep -Eq 'restore_previous|restore_data_dir|rollback_on_exit|ROLLBACK_ARMED|BACKUP_NAME|NEW_STARTED|DEPLOY_OK|docker start|docker rename|docker rm -f' "$DEPLOY"; then
  echo "Agent deployment automatic rollback path remains" >&2
  grep -nE 'restore_previous|restore_data_dir|rollback_on_exit|ROLLBACK_ARMED|BACKUP_NAME|NEW_STARTED|DEPLOY_OK|docker start|docker rename|docker rm -f' "$DEPLOY" >&2 || true
  exit 1
fi

grep -Fq 'stop_existing_container_checked "$CONTAINER_NAME"' "$DEPLOY"
grep -Fq 'docker rm "$CONTAINER_NAME"' "$DEPLOY"
grep -Fq 'docker "${args[@]}"' "$DEPLOY"
grep -Fq '部署失败即停止' "$DEPLOY"
grep -Fq '不自动删除候选容器、不恢复旧容器或旧数据' "$DEPLOY"
grep -Fq 'docker logs --tail 100 "$CONTAINER_NAME"' "$DEPLOY"
grep -Fq '完整重装：旧 Agent 数据永久保留于 $BACKUP_DATA_DIR' "$DEPLOY"
grep -Fq '完整重装数据备份永久保留供人工检查' "$DEPLOY"

# The old container must be stopped and removed before data mutation/candidate start.
stop_line="$(grep -nF 'stop_existing_container_checked "$CONTAINER_NAME"' "$DEPLOY" | tail -n1 | cut -d: -f1)"
remove_line="$(grep -nF 'docker rm "$CONTAINER_NAME"' "$DEPLOY" | tail -n1 | cut -d: -f1)"
data_line="$(grep -nF 'prepare_agent_data_dir || deployment_failed' "$DEPLOY" | cut -d: -f1)"
run_line="$(grep -nF 'if ! docker "${args[@]}"; then' "$DEPLOY" | cut -d: -f1)"
ingress_line="$(grep -nF 'if ! provision_per_client_ingress "" "" ""; then' "$DEPLOY" | cut -d: -f1)"
[[ -n "$stop_line" && -n "$remove_line" && -n "$data_line" && -n "$run_line" && -n "$ingress_line" ]]
(( stop_line < remove_line && remove_line < data_line && data_line < run_line && run_line < ingress_line ))

# The previous data directory is preserved, never moved back or deleted automatically.
if grep -Eq 'mv -- "\$BACKUP_DATA_DIR" "\$DATA_DIR"|rm -rf -- "\$BACKUP_DATA_DIR"|restore_data_dir' "$DEPLOY"; then
  echo "Agent data backup is still automatically restored or deleted" >&2
  exit 1
fi

# Ingress provisioning no longer depends on an old container being retained.
grep -Fq 'provision_per_client_ingress "" "" ""' "$DEPLOY"
if grep -Fq -- '--previous-container' "$DEPLOY"; then
  echo "Agent deployer still passes a previous-container fallback" >&2
  exit 1
fi

# First-install/intentional-reset registration-pending behavior remains supported.
grep -Fq 'REGISTRATION_PENDING=1' "$DEPLOY"
grep -Fq 'DNS 保持 fail-closed' "$DEPLOY"

echo "Agent online deployment fail-stop contract passed"
