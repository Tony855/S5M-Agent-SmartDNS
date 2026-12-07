#!/usr/bin/env python3
"""Guard Agent's live Mihomo updater recovery contract independently of the retired installer."""

from pathlib import Path

handlers = Path("server/internal/app/handlers.go").read_text(encoding="utf-8")
recovery = Path("scripts/recover-mihomo-update.sh").read_text(encoding="utf-8")

required_handler_contract = (
    'const mihomoServerUpdateLockPath = "/run/lock/s5m-agent-smartdns-server/mihomo-update.lock"',
    'const mihomoUpdateJournalPath = "/var/lib/s5m-agent-smartdns-server/.mihomo-update.pending"',
    "func acquireMihomoServerUpdateLock",
    "syscall.Flock",
    "func writeMihomoUpdateJournal",
    "func clearMihomoUpdateJournal",
    "func verifyMihomoBackupMatchesJournal",
    "检测到未完成的 Mihomo 更新恢复标记",
)
for item in required_handler_contract:
    assert item in handlers, f"Agent API updater recovery contract missing: {item}"

required_recovery_contract = (
    'if [[ -L "$LOCK_FILE" || ! -f "$LOCK_FILE" ]]',
    'if ! flock -n 9;',
    'if [[ -L "$PENDING_FILE" ]]',
    'sha256sum "$BACKUP_FILE"',
    'sha256sum "$TMP_FILE"',
    "Mihomo recovery backup SHA-256 mismatch",
    ".mihomo-candidate-*",
    ".mihomo-copy-*",
    ".mihomo-recovery.*",
    ".mihomo-update-journal-*",
    "skipping crash recovery and temporary-file cleanup",
)
for item in required_recovery_contract:
    assert item in recovery, f"Agent Mihomo recovery script missing: {item}"

print("Agent live Mihomo update journal, lock, and crash-recovery contract passed.")
