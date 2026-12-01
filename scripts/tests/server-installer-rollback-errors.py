#!/usr/bin/env python3
"""Regression contract for installer rollback failure aggregation."""
from pathlib import Path

source = Path("scripts/server-installer/20-transaction.sh").read_text(encoding="utf-8")
rollback = source[source.index("rollback_install() {"):source.index("on_install_error() {")]

assert 'local -a ROLLBACK_ERRORS=()' in rollback
assert '_rollback_systemctl() {' in rollback
assert 'if ! systemctl "$@"; then' in rollback
assert '_record_rollback_error "$description"' in rollback
for operation in (
    '重新加载 systemd 单元（Nginx 恢复）',
    '恢复 Nginx 开机启用状态',
    '恢复 Nginx 运行状态',
    '恢复 Certbot timer 开机启用状态',
    '恢复 Certbot timer 运行状态',
    '重新加载 systemd 单元',
    '恢复 Mihomo 开机启用状态',
    '恢复 S5M-Server 开机启用状态',
    '恢复 Mihomo 运行状态',
    '恢复旧版 S5M-Server 运行状态',
    '删除本次创建的 s5m-server 用户',
    '删除本次创建的 s5m-server 用户组',
):
    assert operation in rollback, f"missing rollback error accounting: {operation}"
assert 'ROLLBACK_ERRORS+=("$1")' in rollback
assert '_record_rollback_error "恢复 S5M-Server 二进制文件"' in rollback
assert '_record_rollback_error "恢复 SQLite 数据库备份"' in rollback
assert '_record_rollback_error "恢复数据目录元数据/ACL：$DB_DIR"' in rollback
assert '_record_rollback_error "恢复运行时锁目录元数据/ACL：/run/lock/s5m-server"' in rollback
assert '_record_rollback_error "恢复 Certbot 资源：$target"' in rollback
assert '_record_rollback_error "恢复 S5M Nginx 站点配置"' in rollback
assert 'printf \'%s\\n\' "${ROLLBACK_ERRORS[@]}" > "$BACKUP/rollback-errors.txt"' in rollback
assert '共 ${#ROLLBACK_ERRORS[@]} 个关键步骤失败' in rollback
assert ': > "$BACKUP/rollback-complete"' in rollback
assert rollback.index('ROLLBACK_ERRORS+=("$1")') < rollback.index('rollback-errors.txt')
# Preserve best-effort rollback: error collection must not turn set -e back on.
assert 'set +e' in rollback
assert 'trap - ERR INT TERM HUP' in rollback
print("Installer rollback failure aggregation contract verified.")
