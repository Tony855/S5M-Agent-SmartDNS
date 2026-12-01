#!/usr/bin/env python3
"""Regression contract for Certbot lineage and shared TLS asset rollback."""
from pathlib import Path

transaction = Path("scripts/server-installer/20-transaction.sh").read_text(encoding="utf-8")
https = Path("scripts/server-installer/40-https.sh").read_text(encoding="utf-8")

snapshot = transaction[transaction.index("# 首次配置 HTTPS 前也备份 nginx 站点文件"):transaction.index("# 回滚函数")]
rollback = transaction[transaction.index("rollback_install() {"):transaction.index("on_install_error() {")]

required_targets = (
    'CERTBOT_LIVE_DIR="/etc/letsencrypt/live/$S5M_DOMAIN"',
    'CERTBOT_ARCHIVE_DIR="/etc/letsencrypt/archive/$S5M_DOMAIN"',
    'CERTBOT_RENEWAL_CONF="/etc/letsencrypt/renewal/$S5M_DOMAIN.conf"',
    'CERTBOT_OPTIONS_FILE="/etc/letsencrypt/options-ssl-nginx.conf"',
    'CERTBOT_DHPARAMS_FILE="/etc/letsencrypt/ssl-dhparams.pem"',
)
for target in required_targets:
    assert target in snapshot, f"missing Certbot snapshot target: {target}"

assert "CERTBOT_SNAPSHOT_TARGETS=(" in snapshot
assert "CERTBOT_SNAPSHOT_NAMES=(" in snapshot
assert 'cp -a "$target" "$BACKUP/$name"' in snapshot
assert ': > "$BACKUP/$name-absent"' in snapshot
assert 'for i in "${!CERTBOT_SNAPSHOT_TARGETS[@]}"; do' in rollback
assert 'rm -rf -- "$target"' in rollback
assert 'cp -a "$BACKUP/$name" "$target"' in rollback
assert 'elif [[ -f "$BACKUP/$name-absent" ]]; then' in rollback
assert "Never remove shared account registration data or certificates belonging to another domain." in rollback
assert "/etc/letsencrypt/accounts" not in rollback
assert ' --cert-name "$S5M_DOMAIN" -d "$S5M_DOMAIN"' in https

# The domain-scoped cleanup must not use a wildcard or remove the whole
# /etc/letsencrypt tree, which may contain unrelated customer certificates.
assert 'rm -rf /etc/letsencrypt' not in rollback
assert 'rm -rf "$CERTBOT_' not in rollback
print("Certbot lineage and shared TLS asset rollback contract verified.")
