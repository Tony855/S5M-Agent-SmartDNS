#!/usr/bin/env python3
"""Regression contract for isolated Certbot webroot and Nginx rollback."""
from pathlib import Path

transaction = Path("scripts/server-installer/20-transaction.sh").read_text(encoding="utf-8")
https = Path("scripts/server-installer/40-https.sh").read_text(encoding="utf-8")

snapshot = transaction[transaction.index("# 首次配置 HTTPS 前也备份 nginx 站点文件"):transaction.index("# 回滚函数")]
rollback = transaction[transaction.index("rollback_install() {"):transaction.index("on_install_error() {")]

# Certbot must use webroot mode, never its Nginx installer plugin: the latter
# can parse and rewrite server blocks outside the S5M site file.
assert "certbot certonly --webroot" in https
assert "--webroot-path \"$ACME_WEBROOT\"" in https
assert '--cert-name "$S5M_DOMAIN" --deploy-hook \'if systemctl is-active --quiet nginx; then nginx -t && systemctl reload nginx; fi\' -d "$S5M_DOMAIN"' in https
assert "--nginx" not in https
assert "nginx -t && systemctl reload nginx" in https
assert "if systemctl is-active --quiet nginx; then" in https
assert "ACME_WEBROOT=\"/var/www/s5m-server-acme\"" in transaction
assert 'if [[ -d "$ACME_WEBROOT" ]]; then : > "$BACKUP/acme-webroot-present"; else : > "$BACKUP/acme-webroot-absent"; fi' in snapshot
for marker in ("acme-webroot-absent", "acme-well-known-absent", "acme-challenge-absent"):
    assert f'if [[ -f "$BACKUP/{marker}" ]]; then' in rollback
assert 'rmdir "$ACME_WEBROOT/.well-known/acme-challenge"' in rollback
assert 'rmdir "$ACME_WEBROOT/.well-known"' in rollback
assert 'rmdir "$ACME_WEBROOT"' in rollback
assert 'acme-well-known-present' in snapshot
assert 'acme-challenge-present' in snapshot

# Keep domain-scoped Certbot lineage protection; preserve account data and
# never clean the global Let's Encrypt tree or unrelated domains.
for target in (
    'CERTBOT_LIVE_DIR="/etc/letsencrypt/live/$S5M_DOMAIN"',
    'CERTBOT_ARCHIVE_DIR="/etc/letsencrypt/archive/$S5M_DOMAIN"',
    'CERTBOT_RENEWAL_CONF="/etc/letsencrypt/renewal/$S5M_DOMAIN.conf"',
):
    assert target in snapshot, f"missing Certbot snapshot target: {target}"
assert "CERTBOT_SNAPSHOT_TARGETS=(" in snapshot
assert 'cp -a "$target" "$BACKUP/$name"' in snapshot
assert ': > "$BACKUP/$name-absent"' in snapshot
assert 'cp -a "$BACKUP/$name" "$target"' in rollback
assert 'elif [[ -f "$BACKUP/$name-absent" ]]; then' in rollback
assert "/etc/letsencrypt/accounts" not in rollback
assert "rm -rf /etc/letsencrypt" not in rollback
assert "rm -rf \"$CERTBOT_" not in rollback

# Nginx edits are confined to the dedicated S5M site file.
assert 'cat > "$NGINX_SITE"' in https
assert "ssl_certificate /etc/letsencrypt/live/$S5M_DOMAIN/fullchain.pem;" in https
assert "ssl_certificate_key /etc/letsencrypt/live/$S5M_DOMAIN/privkey.pem;" in https
print("Isolated ACME webroot and Certbot/Nginx rollback contract verified.")
