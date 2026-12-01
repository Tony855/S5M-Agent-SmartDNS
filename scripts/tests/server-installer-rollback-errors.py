#!/usr/bin/env python3
"""Regression contract for installer rollback failure aggregation."""
from pathlib import Path

source = Path("scripts/server-installer/20-transaction.sh").read_text(encoding="utf-8")
rollback = source[source.index("rollback_install() {"):source.index("on_install_error() {")]

assert 'local -a ROLLBACK_ERRORS=()' in rollback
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
