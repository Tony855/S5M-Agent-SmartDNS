# 注册页面 Telegram 客服入口配置

Agent 注册页面支持可选的 Telegram 客服入口。未配置或配置值无效时，页面不会显示该入口。

## 配置

在 Agent 容器环境中设置：

```env
S5M_TELEGRAM_SUPPORT_URL=https://t.me/your_support_username
```

仅接受 HTTPS 的官方 `t.me` 或 `telegram.me` 域名，并要求路径非空；不接受 HTTP、其他域名、用户信息、查询参数或 URL 片段。

修改容器环境变量后，需要按部署方式重建/重启 Agent 容器使配置生效。无需修改注册页面，也无需重新构建前端资源。

## API

`GET /api/telegram-support` 返回：

```json
{"url":""}
```

未配置时 `url` 为空。配置有效时返回经过校验的 Telegram HTTPS 链接。接口设置 `Cache-Control: no-store`，避免客服入口配置被缓存。
