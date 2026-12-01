#!/usr/bin/env bash
# 安装全部验证成功后，关闭自动回滚，保留当前新版本。
ROLLBACK_READY=0
trap - ERR INT TERM HUP

# 成功输出
echo "✅ S5M-Server 安装成功"
echo "   服务: $UNIT（端口 $PORT）"
echo "   健康: $(cat "$INSTALL_TMP_DIR/server-health.json")"
if [[ -n "$S5M_DOMAIN" ]]; then echo "   HTTPS: https://$S5M_DOMAIN"; else echo "   HTTPS: 未配置（设置 S5M_DOMAIN 与 S5M_EMAIL 可启用 Let's Encrypt）"; fi
