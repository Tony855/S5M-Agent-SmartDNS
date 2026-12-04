#!/usr/bin/env python3
"""Regression contract for installer rollback failure aggregation."""
from pathlib import Path
import os
import re
import subprocess

source = Path("scripts/server-installer/20-transaction.sh").read_text(encoding="utf-8")
rollback = source[source.index("rollback_install() {"):source.index("on_install_error() {")]

assert 'local -a ROLLBACK_ERRORS=()' in rollback
assert '_rollback_systemctl() {' in rollback
assert '_rollback_stop_service() {' in rollback
assert 'systemctl show --property=ActiveState --value "$unit"' in rollback
assert '停止后仍未确认服务已停止' in rollback
assert '_rollback_stop_service "停止 S5M-Server 以安全恢复程序和数据库" "$UNIT"' in rollback
assert '_rollback_stop_service "停止 Mihomo 以安全恢复程序文件" mihomo' in rollback
assert 'if (( SERVER_STOPPED )); then' in rollback
assert 'if (( MIHOMO_STOPPED )); then' in rollback
assert 'elif [[ -f "$BACKUP/s5m.dump" ]]; then' in rollback
assert 'systemctl stop "$UNIT" 2>/dev/null || true' not in rollback
assert 'systemctl stop mihomo 2>/dev/null || true' not in rollback
assert rollback.index('_rollback_stop_service "停止 S5M-Server') < rollback.index('恢复 S5M-Server 二进制文件')
assert rollback.index('_rollback_stop_service "停止 Mihomo') < rollback.index('恢复 Mihomo 二进制文件')
assert rollback.index('_rollback_stop_service "停止 S5M-Server') < rollback.index('将 PostgreSQL 备份恢复到隔离数据库')
assert '_rollback_fs() {' in rollback
assert 'if ! "$@"; then' in rollback
assert '_record_rollback_error "$description"' in rollback
for operation in (
    '清理本次新建的 S5M-Server 二进制文件',
    '清理本次新建的 S5M-Server systemd 单元',
    '清理本次新建的 Mihomo systemd 单元',
    '清理本次新建的 Mihomo 二进制文件',
    '恢复 Mihomo 配置校验文件',
    '清理本次新建的 Mihomo 配置校验文件',
    '清理本次新建的主控环境配置',
    '准备旧版环境配置目录',
    '恢复旧版环境配置',
    '清理迁移产生的旧版环境配置副本',
    '清理本次新建的主控凭据文件',
    '清理本次新建的 config.yaml',
    '移除待替换的 systemd-tmpfiles 配置',
    '清理本次新建的 systemd-tmpfiles 配置',
    '清理本次新建的 PostgreSQL 数据库',
    '创建 PostgreSQL 回滚隔离数据库',
    '移除待恢复的 Certbot 资源：$target',
    '准备 Certbot 资源父目录：$target',
    '恢复 Certbot 资源：$target',
    '清理本次新建的 Certbot 资源：$target',
    '移除待恢复的 Nginx 站点配置',
    '清理本次新建的 Nginx 站点配置',
    '移除待恢复的 Nginx 站点启用链接',
    '清理本次新建的 Nginx 站点启用链接',
):
    assert operation in rollback, f"missing filesystem error accounting: {operation}"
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
assert '_record_rollback_error "将 PostgreSQL 备份恢复到隔离数据库"' in rollback
assert '_record_rollback_error "恢复数据目录元数据/ACL：$DB_DIR"' in rollback
assert '_record_rollback_error "恢复运行时锁目录元数据/ACL：/run/lock/s5m-agent-smartdns-server"' in rollback
assert '_rollback_fs "恢复 Certbot 资源：$target" cp -a "$BACKUP/$name" "$target"' in rollback
assert 'cp -a "$BACKUP/nginx-s5m-server.conf" "$NGINX_SITE" || _record_rollback_error "恢复 S5M Nginx 站点配置"' in rollback
assert 'printf \'%s\\\\n\' "${ROLLBACK_ERRORS[@]}" > "$error_tmp"' in rollback
assert 'mv -f -- "$error_tmp" "$BACKUP/rollback-errors.txt"' in rollback
assert '错误报告写入失败' in rollback
assert ': > "$complete_tmp"' in rollback
assert 'mv -f -- "$complete_tmp" "$BACKUP/rollback-complete"' in rollback
assert 'rollback-complete 标记写入失败' in rollback
assert '文件与关键系统资源回滚步骤均已成功执行。' in rollback
assert '共 ${#ROLLBACK_ERRORS[@]} 个关键步骤失败' in rollback
assert rollback.index('ROLLBACK_ERRORS+=("$1")') < rollback.index('rollback-errors.txt')
# Preserve best-effort rollback: error collection must not turn set -e back on.
assert 'set +e' in rollback
assert 'trap - ERR INT TERM HUP' in rollback

# Exercise the fail-closed service-stop helper with a mocked systemctl.
match = re.search(r"  _rollback_stop_service\\(\\) \\{.*?\\n  \\}", rollback, re.S)
assert match, "missing rollback service-stop helper"
helper = match.group(0)
harness = """#!/usr/bin/env bash
set -euo pipefail
ACTIVE_STATE="${INITIAL_STATE}"
STOP_STATE="${STOP_STATE}"
STOP_FAIL="${STOP_FAIL:-0}"
STOP_CALLS=0
systemctl() {
  case "$1" in
    show) printf '%s\\n' "$ACTIVE_STATE" ;;
    stop)
      STOP_CALLS=$((STOP_CALLS + 1))
      [[ "$STOP_FAIL" == 0 ]] || return 1
      ACTIVE_STATE="$STOP_STATE"
      ;;
    *) return 90 ;;
  esac
}
_record_rollback_error() { printf 'ERROR:%s\\n' "$*" >&2; }
""" + helper + """
if _rollback_stop_service "test stop" test.service; then RESULT=success; else RESULT=failure; fi
printf 'RESULT=%s STOP_CALLS=%s FINAL_STATE=%s\\n' "$RESULT" "$STOP_CALLS" "$ACTIVE_STATE"
"""
for initial, after, fail, expected_result, expected_calls in (
    ("inactive", "inactive", "0", "success", "0"),
    ("active", "inactive", "0", "success", "1"),
    ("active", "active", "1", "failure", "1"),
    ("active", "active", "0", "failure", "1"),
    ("activating", "activating", "0", "failure", "0"),
):
    env = os.environ.copy()
    env.update(INITIAL_STATE=initial, STOP_STATE=after, STOP_FAIL=fail)
    result = subprocess.run(["bash", "-c", harness], env=env, text=True, capture_output=True)
    assert result.returncode == 0, result.stderr
    assert f"RESULT={expected_result}" in result.stdout, result.stdout + result.stderr
    assert f"STOP_CALLS={expected_calls}" in result.stdout, result.stdout + result.stderr

print("Installer rollback failure aggregation contract verified.")
