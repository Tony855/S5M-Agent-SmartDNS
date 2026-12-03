# Mihomo 与 DNS 安全架构重构方案

状态：Draft / implementation contract  
目标仓库：`Tony855/S5M-Agent-SmartDNS`

## 1. 目标与安全边界

本重构不以“DNS 查询有响应”作为唯一成功条件。每条解析链必须同时证明：

- 查询路径唯一、明确，不能因某个组件失效而隐式切换到系统 resolver、运营商 DNS 或明文 UDP/53。
- SmartDNS 国际/国内上游均按策略经授权的代理出口；代理不可用时失败关闭。
- Mihomo 自身的 bootstrap、代理节点域名解析、GeoIP/MMDB 下载不能依赖尚未启动的 SmartDNS/代理形成循环。
- IPv4、IPv6、UDP、TCP 的解析行为一致且有可观测的健康状态。
- Agent 只在配置校验、运行态 DNS 探测和出口策略验证全部成功后才报告 DNS ready。
- Docker healthy、进程存在、端口监听都不能单独代表 DNS ready。

“零泄露”是网络策略属性，不能只靠 YAML 声明。部署层必须阻断 Agent 未授权的直接 DNS egress，并对允许的 bootstrap 例外进行固定目标、加密协议和审计约束。DoH 运行在 HTTPS/443，无法仅靠端口规则识别所有应用内置 DoH；对受管客户端需要通过 TUN/防火墙强制流量路径，并明确威胁模型。

## 2. 目标数据平面

### SmartDNS 启用时

```text
Managed clients
  -> Mihomo DNS listener (loopback:5353)
  -> Fake-IP / DNS policy
  -> SmartDNS local listener (loopback:6053 international, 6054 China)
  -> explicit SmartDNS egress policy
  -> selected Mihomo proxy group / isolated per-client egress
  -> encrypted DoT upstream
```

- 6053 只承载默认/国际解析策略；6054 只承载国内解析策略。
- 两个监听器均只绑定 loopback，不发布到宿主机公网或不可信 LAN。
- 6053/6054 的上游必须是经 TLS 主机名验证的 DoT/DoH，不允许明文 `server` / `server-tcp`。
- shared 模式使用独立的 `SMARTDNS-PROXY` 代理组；该组不得包含 `DIRECT`。
- per-client 模式必须使用客户端 CIDR 到独立 listener/代理出口的一对一映射；禁止退化为共享进程规则。
- 出口策略缺失、代理组为空、目标节点不存在、配置 ACK 不成功时，SmartDNS 上游保持 REJECT，不能放行 DIRECT。

### SmartDNS 未启用时

```text
Managed clients -> Mihomo DNS -> encrypted DoH/DoT -> explicitly authorized proxy route
```

- 不得保留 6053/6054 的失效 loopback 引用。
- 不得将普通公网 UDP/53 作为自动 fallback。
- fallback 只有在路由策略明确授权时才可使用，且其 DNS transport 必须加密。

## 3. 控制平面单一事实源

需要将以下信息合并为一份有版本号、机器码绑定和内容哈希的 DNS Runtime Plan：

- desired state：SmartDNS 是否启用；
- capability：镜像是否含 SmartDNS、Agent 是否支持所需 listener/ingress；
- routing mode：`shared` 或 `per-client`；
- strategy：`fallback`、`url-test` 或 `select`；
- enabled proxy members；
- DNS listener map、上游组和允许的 bootstrap endpoint；
- ingress proof generation / expiry；
- config revision、ACK 状态和最近一次验证结果。

配置必须按事务顺序执行：

1. 主控生成完整 plan；
2. Agent 校验 plan schema、机器码、版本、引用节点、DNS 上游与路由策略；
3. Agent 生成 Mihomo 与 SmartDNS 候选配置；
4. 两个配置均通过语法和策略校验；
5. 运行时应用 Mihomo 候选配置；
6. 验证实际 DNS 响应与代理出口；
7. 原子提交配置并回传带 revision/hash 的 ACK；
8. 主控只在 ACK 与健康遥测一致时标记 ready。

任何阶段失败都保留上一个已验证配置；新配置不得以“容器 healthy”或“端口存在”作为成功依据。

## 4. 出口隔离与防泄露

当前单纯依赖 `PROCESS-NAME,smartdns,...` 存在进程识别和规则顺序风险。重构必须验证真实连接的出口，而不是只检查 YAML 中是否出现规则。

实施顺序：

1. 保留 Mihomo 规则最终兜底 `MATCH,REJECT`。
2. 为 SmartDNS 上游建立独立、可观测的出口身份；优先评估基于 UID/cgroup/网络命名空间的隔离和防火墙约束，避免只依赖 TUN 进程名匹配。
3. 如果当前容器/内核组合无法可靠识别该身份，Agent 必须拒绝启用 SmartDNS 代理上游，不得降级 DIRECT。
4. 阻断未授权 UDP/TCP 53 和 TCP/UDP 853 直连；只允许策略明确列出的加密 bootstrap 例外。
5. 对固定 IP bootstrap 进行目标白名单、TLS SNI/证书验证、超时、重试、审计；bootstrap 不得指向 SmartDNS loopback，也不得形成代理自举环。
6. 对 IPv6 实施与 IPv4 等价的 TUN、路由和防火墙约束；IPv6 不可用时明确报告能力，不得静默绕过。
7. 对应用内置 DoH 的限制需要单独威胁模型：端口封锁不能区分普通 HTTPS 与 DoH；受管客户端必须通过全流量代理/出口 ACL 限制未经授权的直连 HTTPS。

## 5. Bootstrap 与 GeoIP/MMDB

- bootstrap resolver 与用户 DNS 上游是两条不同链路。
- bootstrap 使用字面 IP 的加密 resolver，不能使用域名 bootstrap，也不能指向 SmartDNS。
- Mihomo 节点域名解析不得依赖尚未建立的代理节点。
- GeoIP/MMDB 下载不得依赖正在等待 GeoIP 初始化的 DNS fallback，也不得通过关闭 GeoIP 校验绕过错误。
- MMDB 下载器需要：固定可信来源、HTTPS 证书校验、大小上限、SHA256/签名验证（若上游可提供）、临时文件、fsync、原子 rename、失败保留旧数据库。
- 缺少或损坏 MMDB 时，配置校验应明确返回可诊断状态；不能产生模糊的 EOF，也不能自动切换 DIRECT。

## 6. 生命周期与健康模型

SmartDNS 的 service run loop 必须区分：

- disabled：明确禁用；
- waiting-for-binding：Agent 尚未绑定；
- waiting-for-ingress：host proof 缺失/过期；
- waiting-for-egress-policy：代理出口策略未 ACK；
- starting / probing；
- ready；
- degraded：特定 family/transport/region 不可用；
- failed。

健康探测至少覆盖：
- 6053 与 6054（若启用）；
- UDP 与 TCP；
- A 与 AAAA；
- 国内与国际代表域名；
- Mihomo DNS listener；
- 上游代理出口与实际连接目标；
- 直接 DNS egress 负向测试。

探测结果必须带时间戳、配置 revision、错误分类和持续时间。短暂 probe 失败不应无原因地反复 SIGTERM；但一旦出口隔离证明失效，必须立即关闭相关 listener 并记录确切失败项。

## 7. 必须加入的 CI / 验收矩阵

| 场景 | 期望 |
|---|---|
| shared + 有可用代理 | SmartDNS 6053/6054 UDP/TCP A/AAAA 成功；出口属于授权代理 |
| shared + 无可用代理 | 上游失败关闭；无 DIRECT |
| per-client + 两个客户端 | 各自只使用映射出口；不存在共享 fallback |
| 主控未 ACK | 不报告 ready；不应用未经授权的出口 |
| Agent 配置缺少 SmartDNS 路由 | 策略校验拒绝提交 |
| SmartDNS 进程名无法识别 | 防火墙/隔离层仍阻止直连；测试必须失败而非泄露 |
| IPv4 可用、IPv6 不可用 | 明确 degraded；IPv6 不允许绕过 TUN |
| UDP DNS 被阻断 | TCP DNS 按相同策略工作；不得转明文 fallback |
| 6053 故障、6054 正常 | 分组健康状态准确，不得把整体 DNS 标为 healthy |
| MMDB 下载 EOF/损坏/超大文件 | 不覆盖旧数据库，不绕过配置校验 |
| Ingress proof 过期/抖动 | lifecycle 状态可解释，不产生无界重启风暴 |
| 无 SmartDNS 镜像 | 配置中无 6053/6054 引用，普通 DNS 仍加密且 fail-closed |

## 8. 分阶段实施

- Phase 0：冻结当前生产行为基线；补充配置/运行态采集，不改生产。
- Phase 1：引入统一 DNS Runtime Plan 和策略校验，修复主控 desired state / ACK / routing mode 不一致。
- Phase 2：重构 SmartDNS 上游出口隔离；证明实际 socket 出口，消除对未验证进程规则的单点依赖。
- Phase 3：重构 Mihomo DNS、bootstrap 与 MMDB 独立引导。
- Phase 4：重构 SmartDNS 生命周期和分层健康状态。
- Phase 5：加入集成/故障注入/IPv6/泄露验收，完成灰度部署文档。

每个阶段单独提交、CI 通过后再进入下一阶段。生产部署必须另行确认版本和维护窗口；不得自动触发破坏性数据重置。
