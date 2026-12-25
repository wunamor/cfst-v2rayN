# 工程约定

改代码、改配置、注册计划任务前必读。违反其中任何一条，历史上都出过事故（见 `bugs.md`）。

## 1. 禁止硬编码私密数据

VMess UUID、伪装域名、CIDR 源地址、HTTP 端口一律读环境变量：`CFST_VMESS_UUID` / `CFST_VMESS_HOST` / `CFST_CIDR_URL` / `CFST_HTTP_PORT`。

- 本地私密值放根目录 `.env`（已被 `.gitignore` 排除），`.env.example` 为入库模板。
- `Main.ps1` 启动时自动把 `.env` 注入进程环境变量；子脚本读 `$env:` 默认值。
- 缺关键变量时 `[FAIL] exit 1`，**禁止静默回退到假值**。

## 2. 参数约定

- 数量类参数（`$TargetCount` / `$TopN`，默认 30）放在各脚本 `param()` 块**第一位**。
- 由 `Main.ps1` 顶部 `$Count` 统一下发。

## 3. 退出码

- 子脚本成功路径显式 `exit 0`，失败路径 `exit 1`。
- `Main.ps1` 对 Fetch/Ping 失败做缓存降级；**Gen-Sub 失败直接中止**。

## 4. 第三方二进制

- `cfst.exe` 不入库（`.gitignore` 已排除）。
- 来源：[XIU2/CloudflareSpeedTest releases](https://github.com/XIU2/CloudflareSpeedTest/releases)，下载后放根目录。
- 调用方式见 `bugs.md` #2（必须管道喂空行）。

## 5. 凭据不落地

- 节点 UUID、Reality pbk、`CFST_RAW_LINKS` 链接、服务器 IP 等只存 `.env` 与 `data\`（均 gitignore）。
- 日志 / 控制台 / 文档只允许出现打码形式。
- HTTP 服务必须 `--bind 127.0.0.1`。

## 6. 源站双配置架构

**主力** = sing-box `10) VMess-WS-TLS`，与 Gen-Sub 生成的 `ws/443/tls/SNI=Host=CFST_VMESS_HOST/path=CFST_VMESS_PATH(默认/)` 逐一对齐，域名必须 CF 橙云。

**保底** = `18) VLESS-REALITY`（直连协议，完全不碰 CF，链接填入 `CFST_RAW_LINKS`）。

### 证书与云朵

- 脚本提示"关闭 CF 代理"仅发生在 Let's Encrypt 签证书瞬间，签完必须切回**橙云 + SSL 模式 Full(strict)**。
- 续期走 HTTP-01 可穿透橙云；嫌续期麻烦可用 CF Origin Certificate（15 年，免切云）。

### 端口铁律

CF 免费计划只回源固定端口（443/8443/2096/2083 等）。脚本警告 80/443 被占并改用非标准端口（如 1732）时**必须中止**。

占用者处理：

| 占用者 | 处置 |
|---|---|
| 脚本自己的 Reality | 挪端口重试 |
| 用户自有建站服务（本机实况：1Panel/OpenResty 占 443 不可动） | 用 `sing-box no-auto-tls` 添加 VMess-WS-TLS |

反代模式要点：sing-box 只听内部端口（无 TLS），由 OpenResty 建反代网站把该域名的 path 流量 `proxy_pass` 到 `127.0.0.1:内部端口`（**必须带 Upgrade/Connection 头**），TLS 由 CF + OpenResty 两端负责；内部端口/路径用 `sing-box info tls` 查。

### 排障对照

| 现象 | 含义 |
|---|---|
| CF 返回 502 | 源站应答非 VMess（反代没指对 / path 不匹配 / SSL 模式错） |
| 521 / 522 / 523 | 源站未监听或 A 记录指错 IP |
| 525 / 526 | 证书与 SSL 模式不匹配 |

详见 `README.md`「源站部署」。

## 7. UUID 防呆

`.env` 的 `CFST_VMESS_UUID` 留空 = **故意的**。源站重建换 UUID 期间让 `Main.ps1` 在 Gen-Sub 步骤 `[FAIL]` 中止，而不是拿旧 UUID 静默生成全灭订阅。**禁止为跑通填假值**。

## 8. 校园网 DPI 对抗（实测结论，勿凭感觉调参）

核心判据是**每个目的 IP 的 TLS 握手次数**，不是流量大小、不是 SNI、不是 zone、不是端口。

### 三组对照实验（2026-10-31 定案）

同一 IP 上 **20 次独立握手 → 7/20 成功**；而 **1 次握手 + 20 个 HTTP 请求（keep-alive）→ 20/20 成功**（中继在链路上只数到 1 条 TLS 连接）。

同一批 IP 挨够握手次数后 **TCP 仍通但 TLS 握手无响应（curl exit 35），且对所有 SNI 一视同仁**（`www.cloudflare.com`、`pages.dev`、本 zone 一起死）。

### 两种封禁形态

| 形态 | 表现 | 恢复 |
|---|---|---|
| 软封锁 | TLS 静默丢弃、概率性、延迟 1~2 分钟生效 | 几十分钟~数小时自愈 |
| 硬黑洞 | 整 `/32` 全端口静默 | 实测次晨全部恢复 |

**已排除 TLS 中间人**：校园内取到的是真证书（`Google Trust Services WE1`、TLS 1.3），依据是元数据不是内容。

### 由此推出的硬约束

1. **`$Count = 30` 是摊薄的分母**。改小等于把同样多的握手压到更少的 IP 上（2026-10-21 已踩过：`$Count` 8 + 策略组丢失 + 20 分钟轮换，三者叠加表现为"IP 被快速封禁"）。
2. `burned_ips.txt` 冷却 **6h**、订阅 **6 小时**换血一轮（30 个/轮 = 120 个/天）。**严禁**把轮换压到 20 分钟级（8 个/20 分钟 = 576 个/天，会烧穿冷却池）。
3. cfst 并发保持 `-n 32`。
4. v2rayN 策略组只能用 **`MultipleLoad=3`（RoundRobin 负载均衡）**，禁用 故障转移/最稳定/最低延迟/随机 作主力，关闭一切自动测速。
5. **禁止**在流水线里加"生成后用真实 SNI 逐个复核节点"——单次虽不触发，成批复核就是团灭特征。
6. 效果看 `data\mux_health.log` 的 `newconn`（= TLS 握手次数，稳态必须为 0）与 `ok=30/30`；`node_life.csv` 只测 TCP、看不见软封锁，只能用来判断整段黑洞。

### 已作废的三条老结论

- **ECH 隐藏 SNI**：校园看到 ECH 扩展就丢包，20 次只过 5~6 次，比明文更差。
- **换 zone / 换子域名**：IP 级封锁与 SNI 无关，`pages.dev`、`www.cloudflare.com` 同样挨打；`*.workers.dev` 在这条线路上直接握不上手。
- **CF 备用端口**（8443/2053/2083/2096）：实测全部超时，校园只放 443。

### mux + 心跳是唯一实测有效的客户端侧减握手手段

- Xray 客户端开 `mux.enabled` 连现有 sing-box 源站可用（sing-box 认 mux.cool，源站无需改动），20 个请求在链路上只产生 1 条 TLS 连接。
- 但 **mux 连接空闲约 9 秒即被回收**，所以只靠 mux 不开保活，收益会被"两次点击之间的空档"吃掉。
- **必须配 `scripts\Keep-Mux-Alive.ps1` 心跳保活**（仅 `proxy_mode=proxy` 时运行；背靠背并发 + 轮间 3 秒，并发按出口边数封顶为 `min($Concurrency, max(2, edge_count))`，单出口 `aliyun` 只跑 2 路），这才是"每个 IP 只握 1 次手"的完整方案。
- v2rayN 的 mux 是逐节点的 `_node.MuxEnabled ?? false`（源码 `V2rayOutboundService.cs` / `SingboxOutboundService.cs`），订阅链接带不了、30 个节点无法手工勾，因此 `Gen-Sub.ps1` 额外产出整包配置订阅 `data\v2rayN_mux.txt`。
- Reality 保底当前**没有可用 IP**，拿到干净 VPS IP 前不再讨论。

## 9. 订阅是快照，CF 边缘 IP 是易耗品

任意播 IP 被中间网络轮动封锁，"同域名同 path 但个别节点不通" = 单 IP 到期，处方是重跑 `Main.ps1` 换血（或 6 小时计划任务），不是封锁升级。

只有 cfst 存活率崩盘（约 200 个候选活不到 30 个）才考虑端口/IPv6/Reality 升级路径。

**排障三级法**：IP 层 `Test-NetConnection` → 链路层 curl WS 探测看 101/502/52x → 源站层 error.log 的 upstream 字段。详见 `README.md`「订阅保鲜与故障隔离」。

**换血节奏是硬约束**：30 个节点 / 6 小时 / 冷却 6h 这套账算的是"每天消耗 120 个 ≤ 候选池 200 个"，任何一项越界都会出现"换不来新 IP"的假象。

## 10. 额度桶是"写一行文本就切换"

opencode 免费额度**按源 IP 计**（`bugs.md` #15 已用受控 A/B 证实），四个桶：

| 桶 | 端口 | 配置来源 |
|---|---|---|
| `us` | 10808 | v2rayN mux（`binConfigs\config.json`） |
| `hk-a` | 10818 | 独立 xray（`data\xray_hk_config.json` 的 `HK-A-*`） |
| `hk-b` | 10828 | 独立 xray（`data\xray_hk_config.json` 的 `HK-B-*`） |
| `aliyun` | 10838 | 独立 xray（`data\xray_hk_config.json` 的 `ALIYUN-*`） |

由 `data\quota_active` 一行决定；`Proxy-Shim.py` 每条连接读它选端口，`Keep-Mux-Alive.ps1` 每轮读它选保活目标，`Watch-Quota.ps1` 写它完成轮换。热点 `proxy_mode=quota` 时还会按 `CFST_HOTSPOT_PREFER_BUCKET`（默认 `aliyun`）对齐偏好桶；回到校园 `proxy` 时让位给顺序更靠前的可用桶。手动锁 `data\proxy_manual` 支持 TTL（内容为到期 epoch 秒，`0`/空 = 永久），到期由 `Watch-OpencodeProxy.ps1` 自动删除并恢复 AutoDetect。

**新增桶 = 加一条 `BUCKET_PORTS` 映射 + 一个 tunnel inbound**，不改任何进程。杭州节点已备案，**跳过不用**。

探针判据必须是"stdout 有模型回复且无额度错误"，不能看退出码（PS 5.1 启 `.cmd` 时 `ExitCode` 常为 `$null`）。

## 11. 本机源站实况

- 1Panel(OpenResty, host 网络容器) 占 443 做 TLS 终结与反代。
- sing-box `no-auto-tls` 监听 `127.0.0.1:<内部端口>`（随机 path 即 `CFST_VMESS_PATH`）。
- 1Panel 的 `proxy_pass` 在 `sites/<域名>/proxy/*.conf` 而非主 conf。
- bridge 网络时 `127.0.0.1` 会失效，需改 listen。

## 12. 定时换血只允许一条静默任务

本机实况：`\my_task\本地cfst自动执行`（登录后延迟 1h 首跑，之后每 6 小时一轮；Principal 为 `LogonType=Password`，跑在无桌面会话里 → **从不弹窗**）。

**禁止**用 `InteractiveToken` + `powershell.exe -WindowStyle Hidden` 注册新任务：交互身份下控制台窗口先于 `-WindowStyle` 创建，必然闪黑窗；再叠加 `StartWhenAvailable=true` 就会在开机时补跑错过的那轮，表现为"一启动就跳出一个黑窗口执行"（2026-10-23 踩过：任务开机 17:22 → 17:29 弹窗补跑 → 手动关闭窗口留下结果码 `3221225786`=`0xC000013A`(Ctrl+C)）。

确需新建任务时用 `New-ScheduledTaskPrincipal -LogonType S4U`（后台会话，无窗口、不存密码）或 `wscript.exe` + VBS 包装（`Run "...", 0, False`）。

**同一套 `Main.ps1` 只允许挂一条定时任务**——两条并存等于每 6 小时烧 60 个 IP，冷却池会成倍消耗。

## 13. 临时与调试文件

一律放 `temp\opencode\`，不得散落在项目根目录。

## 14. 编码

| 文件 | 编码 |
|---|---|
| `*.ps1` 源码 | **带 BOM 的 UTF-8**（否则 PS 5.1 按 GBK 解码，中文乱码） |
| 供 cfst.exe / v2rayN / 脚本消费的 `data\*` | **无 BOM 的 UTF-8** |
| `.env` | 无 BOM 的 UTF-8（PS 5.1 用 `Get-Content` 读会显示乱码，属显示问题；**改它必须用 `[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8)` + `UTF8Encoding($false)` 写**，否则会被当成 GBK 读进来再写回，直接毁文件） |
| `*.md` 文档 | 无 BOM 的 UTF-8 |

排查编码问题的标准手段：`certutil -encodehex <file> <out>` 查看首字节。

## 15. 目录与归档

- 根目录只放启动器（`Main.ps1` / `Start-*.vbs` / `Reload-Core.vbs`）、`cfst.exe`、配置与文档入口。原因是启动目录的 6 个 `.lnk` 与计划任务 `CFST-Reload-Core`、`\my_task\本地cfst自动执行` 都写死了根目录绝对路径。
- 子脚本放 `scripts\`，**不再嵌套更深层级**（所有脚本靠 `Split-Path $PSScriptRoot -Parent` 推根目录）。
- 备份、历史报告放 `archive\`（`.gitignore` 已排除，含 `.env.bak-*` 之类带凭据的快照）。
