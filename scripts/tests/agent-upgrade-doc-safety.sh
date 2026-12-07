#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
from pathlib import Path

entry = Path("docs/DEPLOYMENT_GUIDE_CN.md").read_text(encoding="utf-8")
runbook = Path("docs/INSTALL_DEPLOY_RUNBOOK_CN.md").read_text(encoding="utf-8")
installer = Path("scripts/deploy-agent.sh").read_text(encoding="utf-8")
legacy_entry = Path("scripts/install.sh").read_text(encoding="utf-8")
legacy_server_entry = Path("scripts/install-server.sh").read_text(encoding="utf-8")
readme = Path("README.md").read_text(encoding="utf-8")

assert "INSTALL_DEPLOY_RUNBOOK_CN.md" in entry, "deployment entry page must link to the canonical runbook"
assert "scripts/deploy-agent.sh" in runbook, "canonical runbook must identify the deployment script"
assert "Tony855/S5M-Master" in readme and "not the canonical source" in readme
for legacy in (legacy_entry, legacy_server_entry):
    assert "Tony855/S5M-Master" in legacy, "legacy controller installer entry must point to Master"
    assert "exit 2" in legacy, "legacy controller installer entry must refuse execution"
    assert "S5M-Agent-SmartDNS.git" not in legacy, "Agent repository must not clone itself as controller source"
assert "不在本仓库执行" in runbook and "Tony855/S5M-Master" in runbook
section = runbook.split("## 5. 升级、备份与回滚", 1)[1].split("## 6. 发布与镜像来源", 1)[0]
required_docs = [
    "/usr/local/sbin/s5m-agent-deploy",
    "不要先删除现有容器",
    "启动/健康检查失败",
    "/opt/s5m-agent/data",
    "默认升级保留现有 `DATA_DIR`",
    "WIPE_DATA=1",
    "容器回滚不等于回滚共享",
    "记录镜像 tag、Image ID 和数据备份",
]
for value in required_docs:
    assert value in section, f"missing safe-upgrade documentation: {value}"

required_impl = [
    "resolve_image_id()",
    "s5m_validate_image_identity",
    "BACKUP_NAME=",
    "restore_previous()",
    "rollback_on_exit()",
    'docker rename "$CONTAINER_NAME" "$BACKUP_NAME"',
    'docker rename "$BACKUP_NAME" "$CONTAINER_NAME"',
    'docker start "$CONTAINER_NAME"',
    "healthy",
    "docker rm",
]
for value in required_impl:
    assert value in installer, f"deployment script is missing documented rollback safeguard: {value}"

print("Canonical Agent upgrade/rollback documentation matches deployment script safeguards.")
PY
