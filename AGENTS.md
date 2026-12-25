# CFST 项目上下文（Cloudflare 优选 IP 自动化订阅系统）

## 项目目标

完全本地化、免干预的 Cloudflare 优选 IP 自动化流程，为 v2rayN 提供持续更新的本地订阅：

```
拉取远程 CIDR → 剔除毒瘤网段 → TCP Ping 测速 → 组装明文 vmess 订阅 → 本地 HTTP 服务供 v2rayN 定时拉取
```

全程无人值守，**不允许任何需要"按下回车键"的人工交互点**。附带能力：mux 心跳保活（压住校园网 DPI 数握手）、opencode 直连/隧道自动切换、opencode 免费额度耗尽自动换源 IP。

## 目录结构

```
CFST/
├─ Main.ps1              主控（6h 计划任务入口）
├─ cfst.exe              第三方测速（不入库）
├─ Start-*.vbs  (6)      启动器：Server / KeepAlive / ProxyWatch / ShimProxy / TunnelHK / QuotaWatch
├─ Reload-Core.vbs       计划任务 CFST-Reload-Core 的内核重载入口
├─ .env / .env.example   私密配置 / 模板
├─ .gitignore
├─ AGENTS.md             本文件（agent 入口：目标 + 索引 + 铁律）
├─ README.md             人读手册（部署、排障、用法）
├─ docs/
│   ├─ modules.md        13 个模块的职责、参数、坑
│   ├─ bugs.md           20 条历史 Bug（现象/根因/修法/教训）
│   └─ conventions.md    工程约定、DPI 对抗实测数据、编码与任务约束
├─ scripts/              15 个脚本（扁平，不再嵌套）
├─ data/                 运行产物与订阅（不入库；v2rayN 从这里拉）
├─ archive/              备份与历史报告（不入库）
└─ temp/                 临时文件（不入库，用 temp/opencode/）
```

**路径铁律**：子脚本用 `$ProjectRoot = Split-Path $PSScriptRoot -Parent` 定位根目录，禁止用 `$PSScriptRoot` 直接拼 `data\` / `cfst.exe`；Python 同理（**别用 `os.path.dirname(__file__)` 当根目录**，那是 `scripts\`）。因此**不要在 `scripts\` 下再套子目录**。

## 模块索引

| 模块 | 位置 | 职责 | 细节 |
|---|---|---|---|
| Main | 根 `Main.ps1` | 串行调度 Fetch → Ping → Gen-Sub → 台账；`$Count = 30` 在此统一配置 | [→](docs/modules.md#mainps1根目录) |
| Fetch | `scripts\Fetch-IP.ps1` | 拉 CIDR 原始列表 → `data\ip.txt`；空结果不覆盖旧缓存 | [→](docs/modules.md#scriptsfetch-ipps1) |
| Ping | `scripts\Ping-IP.ps1` | TUN 守卫 + 毒瘤网段过滤 + cfst 测速 + burned 冷却池轮换 | [→](docs/modules.md#scriptsping-ipps1) |
| Gen-Sub | `scripts\Gen-Sub.ps1` | 生成 `v2rayN_sub.txt`、整包 mux `v2rayN_mux.txt`、香港双桶 + 阿里云桶配置 | [→](docs/modules.md#scriptsgen-subps1) |
| Check-Node-Life | `scripts\Check-Node-Life.ps1` | 存活台账（**纯 TCP，看不见软封锁**） | [→](docs/modules.md#scriptscheck-node-lifeps1) |
| Keep-Mux-Alive | `scripts\Keep-Mux-Alive.ps1` | 心跳保活（仅 `proxy` 模式；并发按出口边数封顶），让每个 CF IP 只握 1 次手 | [→](docs/modules.md#scriptskeep-mux-aliveps1) |
| Reload-Core | `scripts\Reload-Core.ps1` | 订阅更新后内核没换 IP 时提权重启 v2rayN | [→](docs/modules.md#scriptsreload-coreps1) |
| Set-OpencodeProxy | `scripts\Set-OpencodeProxy.ps1` | 判网络身份，写 `data\proxy_mode` 一行（含热点 `quota`）；Lock/Unlock（TTL） | [→](docs/modules.md#scriptsset-opencodeproxyps1) |
| Watch-OpencodeProxy | `scripts\Watch-OpencodeProxy.ps1` | 网络一变重新判断 + 每轮功能探针 shim + 锁到期自动恢复 | [→](docs/modules.md#scriptswatch-opencodeproxyps1) |
| Proxy-Shim | `scripts\Proxy-Shim.py` | 本地 HTTP 代理，逐连接决定直连/隧道/热点 `quota`/额度桶；三道闸 | [→](docs/modules.md#scriptsproxy-shimpy) |
| Start-TunnelHK | `scripts\Start-TunnelHK.ps1` | 香港双桶 + 阿里云桶独立 xray（10818/10828/10838） | [→](docs/modules.md#scriptsstart-tunnelhkps1) |
| Watch-Quota | `scripts\Watch-Quota.ps1` | 额度耗尽换源 IP（写 `data\quota_active`）并探针自证；热点偏好桶对齐 | [→](docs/modules.md#scriptswatch-quotaps1) |
| 本地 HTTP 守护 | 根 `Start-Server.vbs` | 只绑 127.0.0.1，供 v2rayN 拉订阅 | [→](docs/modules.md#本地-http-守护start-servervbs) |

## 铁律（违反一条就会静默产出坏结果）

1. **`$Count = 30` 是摊薄的分母，不是备胎数量**。校园出口按"每个目的 IP 的 TLS 握手次数"判定，改小等于把同样的握手压到更少的 IP 上。配合 v2rayN `MultipleLoad=3`（RoundRobin 负载均衡）+ 6 小时换血，这才是历史验证过的长期可用配置。
2. **换血节奏是硬约束**：30 个/轮 ÷ 6 小时 + burned 冷却 6h = 120 个/天 ≤ 候选池 200 个。改任何一项都会出现"换不来新 IP"的假象。
3. **编码方向相反**：`.ps1` 源码要**带 BOM** 的 UTF-8；供 cfst.exe / v2rayN / 脚本消费的 `data\*` 与 `.env` 要**无 BOM**。
4. **禁止人工交互点**：cfst.exe 结尾会 `Scanln` 等回车，必须 `'' | & $exe`（见 `bugs.md` #2）。
5. **只允许一条 6 小时计划任务**，且必须是 `LogonType=Password` 或 `S4U`（无桌面会话）；禁止 `InteractiveToken` + `-WindowStyle Hidden`（必闪黑窗）。
6. **凭据不落地**：UUID / pbk / 原始链接 / 服务器 IP 只存 `.env` 与 `data\`，日志与控制台只允许打码。
7. **mux 必须配心跳保活**：mux 会话空闲约 9 秒即被回收，不保活等于每轮页面烧 30 次握手。
8. **熔断/降级严格按桶、绝不全局一刀切**；回退目标必须是"有额度的那条"。额度主机首字节超时先在**同一个桶**重开隧道重试；全失败后**不再无条件兜底直连**——`CFST_QUOTA_DIRECT_FALLBACK=auto` 只在"有直连腿未被台账判定耗尽"时才试，否则快速失败打 `[NO-EGRESS]`。理由：直连腿能到达网关（实测 200/2.05s），它的 429 是真额度应答，会把"隧道坏了"伪装成"额度没了"（`bugs.md` #16/#18）。
9. **判据必须来自内核实际在跑的东西**，不是台账、不是 `guiConfigs`、不是进程新不新，也**不是文件 mtime**（Gen-Sub 每轮都重写配置文件，mtime 变不代表内容变 → 白重启）。可比对的凭据：`binConfigs\config.json` 的节点集合、`xray_hk_config.json` 的 **内容哈希**（`data\.xray_hk_config.applied`）、`egress_pool.json` 的 `generation`。判断"某项优化是否有效"前，先确认 `data\mux_health.log` 里 `alive > 0`（`newconn=0` 只有在 `alive>0` 时才有意义）。
10. **禁止在流水线里加"用真实 SNI 逐个复核节点"**——单次不触发，成批复核就是团灭特征。
11. **承担周期性维护的常驻进程必须有外部看护，且不能静默死亡**：隐藏启动（wscript）+ `$ErrorActionPreference='Stop'` + 无 stderr 落盘 = 死了毫无痕迹。心跳保活此前既无 `trap` 又无人监管，一死 8 小时，连带香港桶不再重载配置——隧道用的还是换血前那批烧掉的 IP，最终伪装成"额度用完"（见 `docs\bugs.md` #17）。现在：脚本级 `trap` 落 `keepalive_crash.log`，进程级看护在 `Watch-OpencodeProxy.ps1`。

12. **桶名不是出口身份**。额度按**出口 IP** 计，所以任何"按桶归因"的前提是该桶的出口可指认：`us` 只是 v2rayN 的 10808，内核不跑 `CFST-AUTO-mux` 时它就不是我们的美国源站。判据只写在 `Watch-Quota.ps1` 的 `Test-BucketIdentity` 一处，`egress_pool.json` 只留证据（`kernel_remarks` / `kernel_nodes`）不留结论。身份不明的桶：**不选它、不回滚到它、不把 8h quota 台账记在它头上**（只给 route 30min）。直连腿（CGNAT/热点，IP 会变）一律短冷却。
13. **会造成代价的判定必须双阈值**。shim 的健康门控原先单阈值 0.8，在软封锁边缘同一分钟内 22/30 判坏、24/30 判好，来回把连接送去直连 → 直连吃 429 → 被记进台账 → 凑成"隧道判坏 + 直连被锁"的 `[NO-EGRESS]` 死锁。现在：降级 `<= 0.6` 且连续 2 份不同快照，恢复 `>= 0.8`，中间带维持原判。同理"劣化越久值越大"的量（心跳退避）不允许原样进定宽转换（#21）。

## 判据速查

| 想知道 | 看哪里 |
|---|---|
| 隧道能不能用（真实可用性） | `data\mux_health.log` 的 `ok=30/30` + `newconn`；`data\tunnel_health` 快照 |
| 握手次数是否被摁住 | `newconn`（稳态必须为 0） |
| 整段是否被硬黑洞 | `data\node_life.csv`（只测 TCP） |
| opencode 请求走了哪条路 | `data\shim_proxy.log` 的 `[proxy]` / `[quota->direct]` / `[gate->direct]` / `[FIRSTBYTE-*]` / `bucket=` / `local=` |
| 当前额度桶 / 出口池 | `data\quota_active`（一行）+ `data\egress_pool.json`（成员、端口、egress IP、colo、generation） |
| 某个出口是否已被判定耗尽 | `data\egress_ledger`（`E|member|kind|until|step|…`，`kind=quota/route`），或 `Watch-Quota.ps1 -Status` |
| 链路故障 vs 额度故障的区分证据 | `data\tunnel_fail`（shim 写）+ `data\shim_proxy.log` 的 `[NO-EGRESS]` / `[HEAL]` / `[RECHECK]` / `member=` |
| 本地 xray 隧道（HK/阿里云）是否与配置一致 | `powershell -File scripts\Start-TunnelHK.ps1 -Check`；`-Ensure` 会报 `[SKIP]`（一致）或 `[ENSURE] …`（内容变了） |
| 额度守护状态 / 每桶出口身份 / 热点偏好桶 | `powershell -File scripts\Watch-Quota.ps1 -Status`（人工切桶 `-SwitchBucket`、清台账 `-Clear`） |
| opencode 代理状态 | `powershell -File scripts\Set-OpencodeProxy.ps1 -Action Status -Probe` |
| 心跳进程是否活着 | `Get-CimInstance Win32_Process -Filter "Name='powershell.exe'"` 找 `Keep-Mux-Alive`；崩溃原因看 `data\keepalive_crash.log`，看护重启记录看 `data\keepalive_restart.state` |
| 订阅有没有真正生效 | 对比 `guiConfigs\*.json` / `binConfigs\config.json` / `data\surviving_ips.txt` 的 IP 集合与 mtime |

## 文档索引

- **模块细节、参数、实现坑** → `docs\modules.md`
- **历史 Bug（20 条，含判据教训）** → `docs\bugs.md`
- **工程约定、DPI 对抗实测数据、源站部署、计划任务约束** → `docs\conventions.md`
- **部署与日常操作** → `README.md`
