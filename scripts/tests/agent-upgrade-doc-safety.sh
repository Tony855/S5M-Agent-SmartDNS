#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
from pathlib import Path

entry = Path("docs/DEPLOYMENT_GUIDE_CN.md").read_text(encoding="utf-8")
runbook = Path("docs/INSTALL_DEPLOY_RUNBOOK_CN.md").read_text(encoding="utf-8")
installer = Path("scripts/deploy-agent.sh").read_text(encoding="utf-8")
menu_installer = Path("scripts/deploy-s5m-agent.sh").read_text(encoding="utf-8")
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
deploy_section = runbook.split("## 3. Agent 节点部署（Docker）", 1)[1].split("## 4. Agent 与主控绑定", 1)[0]
assert "/usr/local/sbin/s5m-agent-deploy" in deploy_section, "runbook must document the installed Agent deployment command"
section = runbook.split("## 5. 升级、备份与失败处理", 1)[1].split("## 6. 发布与镜像来源", 1)[0]
required_docs = [
    "scripts/deploy-agent.sh",
    "scripts/deploy-s5m-agent.sh",
    "候选容器启动、健康检查或 ingress provisioning 失败时",
    "/opt/s5m-agent/data",
    "默认升级保留现有",
    "WIPE_DATA=1",
    "完整重置会把旧数据目录移动到唯一备份路径并永久保留",
    "失败部署必须视为 not-ready",
    "不自动删除候选容器、不恢复旧容器或旧数据",
]
for value in required_docs:
    assert value in section, f"missing fail-stop deployment documentation: {value}"

required_impl = [
    "resolve_image_id()",
    "s5m_validate_image_identity",
    "stop_existing_container_checked()",
    "prepare_agent_data_dir()",
    "deployment_failed()",
    "部署失败即停止",
    "不自动删除候选容器、不恢复旧容器或旧数据",
    'docker rm "$CONTAINER_NAME"',
    'docker logs --tail 100 "$CONTAINER_NAME"',
    "完整重装：旧 Agent 数据永久保留于 $BACKUP_DATA_DIR",
    "healthy",
]
for value in required_impl:
    assert value in installer, f"online deployment script is missing fail-stop safeguard: {value}"

required_menu_impl = [
    "do_recreate()",
    "stop_container_checked",
    'docker rm "${CONTAINER_NAME}"',
    "候选容器启动命令失败；保留现场，不恢复旧容器",
    "候选容器健康检查未通过；保留容器和日志，不恢复旧容器",
    "per-client ingress provisioning 未完成；保留候选容器和诊断现场，不恢复旧容器",
    "数据备份已验证并永久保留",
]
for value in required_menu_impl:
    assert value in menu_installer, f"interactive deployment script is missing fail-stop safeguard: {value}"
for forbidden in ("restore_previous_container()", "restore_wiped_data()", "rollback_recreate()", "docker rename"):
    assert forbidden not in menu_installer, f"interactive deployment script retains automatic rollback: {forbidden}"

print("Canonical Agent upgrade fail-stop documentation matches deployment script safeguards.")
PY
