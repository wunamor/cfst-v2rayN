# 模块参考

各模块的职责、关键参数、依赖与坑。改动前先读对应条目。项目目标与硬性约束见根目录 `AGENTS.md`，历史故障见 `bugs.md`，通用约定见 `conventions.md`。

## 总览

| 模块 | 位置 | 一句话职责 |
|---|---|---|
| Main | 根 `Main.ps1` | 唯一入口，串行调度 Fetch → Ping → Gen-Sub → 台账 |
| Fetch | `scripts\Fetch-IP.ps1` | 拉远程 CIDR 原始列表 → `data\ip.txt` |
| Ping | `scripts\Ping-IP.ps1` | 毒瘤网段过滤 + cfst TCP 测速 + burned 冷却池轮换 → `data\surviving_ips.txt` |
| Gen-Sub | `scripts\Gen-Sub.ps1` | 生成明文 vmess 订阅、整包 mux 订阅、香港双桶 + 阿里云桶配置 |
| Check-Node-Life | `scripts\Check-Node-Life.ps1` | 存活台账（**纯 TCP，看不见软封锁**） |
| Keep-Mux-Alive | `scripts\Keep-Mux-Alive.ps1` | mux 心跳保活，每个 CF IP 只握 1 次手 |
| Reload-Core | `scripts\Reload-Core.ps1` | 订阅更新后内核没换 IP 时重启 v2rayN |
| Set-OpencodeProxy | `scripts\Set-OpencodeProxy.ps1` | 判断当前网络该走隧道/直连/热点 quota 模式，写 `data\proxy_mode`；支持 Lock/Unlock（TTL） |
| Watch-OpencodeProxy | `scripts\Watch-OpencodeProxy.ps1` | 常驻守护：网络变了重新判断 + 每轮功能探针 shim + 锁到期自动解除 |
| Proxy-Shim | `scripts\Proxy-Shim.py` | 本地 HTTP 代理，逐连接决定直连 / 隧道 / 热点 quota / 哪个额度桶 |
| Start-TunnelHK | `scripts\Start-TunnelHK.ps1` | 香港双桶 + 阿里云桶的独立 xray 实例（10818/10828/10838） |
| Watch-Quota | `scripts\Watch-Quota.ps1` | 额度耗尽自动换源 IP（写 `data\quota_active`）并探针自证；热点偏好桶对齐 |
| 本地 HTTP 守护 | 根 `Start-Server.vbs` | 只绑回环，供 v2rayN 定时拉取订阅 |
| 快捷菜单 | 根 `CFST-Menu.cmd` + `scripts\CFST-Menu.ps1` | 双击交互菜单：显示模式/锁/出口桶，切出口、看状态/日志、清台账、锁定/解锁模式 |

目录约定：根目录只放 `Main.ps1`、`CFST-Menu.cmd`、`cfst.exe`、`Start-*.vbs`、`Reload-Core.vbs`、`AGENTS.md`、`README.md`、`.env*`、`.gitignore`；子脚本统一放 `scripts\`；数据统一放 `data\`；文档放 `docs\`；归档备份放 `archive\`；临时文件放 `temp\opencode\`。

**路径铁律**：子脚本一律用 `$ProjectRoot = Split-Path $PSScriptRoot -Parent` 定位根目录，**不要**直接用 `$PSScriptRoot` 拼 `data\` 或 `cfst.exe`；Python 脚本同理（用自身路径的父目录推根目录，**别用 `os.path.dirname(__file__)` 当根目录**——那是 `scripts\`）。因此**不要在 `scripts\` 下再套子目录**，否则所有脚本的根目录推导同时失效。

---

## Main.ps1（根目录）

主控脚本，串行调度 `scripts\` 下三个子模块，末尾追加存活台账更新。`$Count = 30` 在文件顶部统一配置"ping 生成结果并导入 v2rayN 的 IP 个数"。

- **`$Count = 30` 是摊薄的分母，不是备胎数量**。校园出口按"每个目的 IP 的 TLS 握手次数"判定，摊到 1/30 时单 IP 的握手频次远低于阈值——历史上可长期连续使用的配置就是 30 路摊薄 + v2rayN 负载均衡 + 6 小时换血。改小等于把同样多的握手压到更少的 IP 上，**勿回退**（详见 `conventions.md` 的校园网 DPI 对抗）。
- **降级容错**：Fetch/Ping 失败时若缓存（`ip.txt` / `surviving_ips.txt`）非空，则 `[WARN]` 标注缓存时间后继续；仅"失败且无缓存"或 Gen-Sub 失败才中止。
- **`.env` 载入优先级**：已有的环境变量 > `.env`。
- 末尾调用 `Check-Node-Life.ps1` 更新台账，**该步骤失败不影响订阅生成**。

## scripts\Fetch-IP.ps1

- CIDR 源地址读环境变量 `CFST_CIDR_URL`，未配置则 `[FAIL] exit 1`。
- 带时间戳击穿 CDN 缓存，拉取 CM 的 `CF-CIDR.txt`。
- **只存原始列表**：保留前 N 条写入 `data\ip.txt`，不做网段过滤。
- **结果为空时不覆盖旧 `ip.txt`**（保护降级缓存）。

## scripts\Ping-IP.ps1

- 调用根目录 `cfst.exe -f data\ip.ping.txt -tp 443 -dd -tl 300 -n 32 -dn $TargetCount`。`-n 32` 把并发 SYN 从默认 200 压低，避免批量探测特征。
- **TUN 代理守卫**：开头检查默认路由所在网卡是否为 TUN 类（`InterfaceDescription`/`Name` 匹配 `wintun|utun|tap|tun`），命中即 `[ABORT] exit 1`；确知无碍可加 `-AllowTransparentProxy`。TUN 会在路由层劫持全部流量，使测得的"延迟"实为到代理服务器的延迟（见 `bugs.md` #4）。
- **毒瘤网段过滤在本阶段执行**：黑名单读 `CFST_TOXIC_PREFIXES`（逗号分隔前缀数组，内置默认 `162.159,162.158,108.162,172.66`，按 `StartsWith("前缀.")` 匹配），过滤 `ip.txt` 后写 `data\ip.ping.txt` 再喂 cfst。改 `.env` 即时对既有缓存生效，不依赖拉取源可用性。`-SkipClean` / `CFST_SKIP_CLEAN=1` 跳过过滤（打 `[WARN]` 列出放行条数）。
  - 注意：即使 CM 维护的优选列表也含死段（如 `162.159` / `172.67`），且 cfst 的 TCP Ping 无法识别"端口开放但跑不了业务"，**跳过过滤默认不推荐**。
- **冷却池轮换**：读 `result.csv` 后先剔除 `data\burned_ips.txt` 中冷却期内的已用 IP（`CFST_BURNED_TTL_HOURS`，默认 6 小时；格式 `IP|yyyy-MM-dd HH:mm:ss`，无 BOM），再按延迟升序取前 `TargetCount` 个写入 `data\surviving_ips.txt`，并把本轮入选 IP 立刻追加进 burned 列表（下次重跑必然换血）。
- **冷却池凑不满时回补**：按"最久未用优先"回补本轮刚探测存活的 IP（它们在本次测速里已证明解封自愈），日志会打回补计数。
- **禁止预删 `surviving_ips.txt`**：降级依赖它；成功时由 `WriteAllLines` 整体覆盖。

## scripts\Gen-Sub.ps1

- 读取存活 IP（`-TopN` 上限 30，即 `$Count`），VMess UUID、伪装域名与 WS 路径读 `CFST_VMESS_UUID` / `CFST_VMESS_HOST` / `CFST_VMESS_PATH`（默认 `/`），拼接 vmess JSON，内层 Base64，外层明文（每行一个 `vmess://...`）**无 BOM** 写入 `data\v2rayN_sub.txt`。
- **原始链接透传**：`CFST_RAW_LINKS`（`;` 分隔的 `vless://` / `vmess://` 等）。按 `;` 拆分（逗号留给 alpn 参数），仅校验 `scheme://` 前缀后原样透传合入订阅尾部。控制台输出必须脱敏（只打印 protocol/host/别名，绝不回显 UUID/pbk）。注意 PowerShell 里 `$scheme://` 会被误解析成 `${scheme}:` 作用域，要用 `${scheme}`。
- **策略组行**：订阅尾部输出一行 `v2rayn://policygroup/<base64url>`（`CFST_POLICY_GROUP=1` 开启，**默认开**）。JSON 为 `ConfigType=101 / CoreType=2 / SubChildItems=self / Filter=CFST_POLICY_FILTER(默认 ^CF-) / MultipleLoad=CFST_POLICY_LOAD(默认 3)`。已在 v2rayN 7.25.6 实测通过：订阅更新后自动生成 `CFST-LB` 组（导入时把 `SubChildItems=self` 解析成真实 subid），组内自动收 30 个节点，`MultipleLoad=3`，此后每轮新 IP 自动进组。
  - 上游 master 的 `FmtHandler.ResolveConfig` 已无 policygroup 分支，将来升级若不再识别，改在 GUI 手动建一次（右键 → 添加策略组 → 子项=本订阅 / 过滤 `^CF-` / 类型=负载均衡）。
  - `EMultipleLoad` 枚举（`ServiceLib/Enums/EMultipleLoad.cs`）：0 LeastPing / 1 Fallback / 2 Random / **3 RoundRobin（负载均衡，默认）** / 4 LeastLoad；`V2rayBalancerService.GenBalancer` 里 RoundRobin 生成 `strategy.type = "roundRobin"`。**这是唯一正确的"摊薄"入口，别再退化成故障转移**（尤其别用"生成组服务器"，它默认 LeastPing，会每 3 分钟探测全部节点 = 批量握手特征）。
- **整包 mux 订阅**：另产出 `data\v2rayN_mux.txt`（`CFST_MUX_SUB=1` 默认开）——JSON 数组一份 `ConfigType=Custom` 配置，30 个 outbound 每个带 `mux.enabled`（并发 `CFST_MUX_CONCURRENCY`，默认 8）+ `roundRobin` 均衡器 + 本地 socks inbound（端口 `CFST_LOCAL_SOCKS_PORT`，默认 10808，必须等于 v2rayN 的 `Inbound.LocalPort`）。它解决的是"v2rayN 的 mux 只能逐节点勾选、订阅链接带不了"的问题——整份配置由 v2rayN 原样执行（`V2rayFmt.ResolveFull`）。两个订阅互不影响，可随时切换。
- **mux 配置自带分流**（`CFST_MUX_ROUTE=1` 默认开）：v2rayN 对 `ConfigType=Custom` **不注入任何路由**（实测 `binConfigs\config.json` 只有脚本写的兜底规则），GUI 路由规则对它完全无效、国内站点会全绕节点。故 `Gen-Sub.ps1` 用 python **只读**打开 `CFST_V2RAYN_DB`（guiNDB.db）取 `RoutingItem.RuleSet`（预设名 `CFST_V2RAYN_ROUTING`，默认 `V4-绕过大陆(Whitelist)`，支持子串匹配），转成 Xray 规则（`direct→outboundTag:direct` / `block→outboundTag:block` / `proxy→balancerTag:lb`，`domainStrategy=IPIfNonMatch`，末尾兜底 `tcp,udp→lb`）——**单一维护口径：GUI 改路由，下一轮生成自动生效**。
  - 坑 1：v2rayN 规则语义是「(Domain **或** IP **或** 进程名) 与 Port 与 Protocol」，而 Xray 单条规则内 `domain` 与 `ip` 是**与**关系，所以同时含域名和 IP 的规则必须**拆成两条**（实测不拆则自建站域名解析到规则内 IP 仍走节点）。
  - 坑 2：局部变量禁止取名 `$ips`（PowerShell 不分大小写，会遮蔽主流程的存活 IP 列表，导致 mux 块静默跳过、只更新链接订阅）。
  - 读不到预设/python/DB 时降级内置最小分流（`geoip:private` + `geoip:cn` + `geosite:cn`）并打 `[WARN]`，订阅照常生成。geo 规则依赖 `XRAY_LOCATION_ASSET`（v2rayN 自动设，手动 `xray -test` 需自己设成其 `bin` 目录）。
- **HTTP 代理入口**：mux 配置另带一个 HTTP 入口（`CFST_LOCAL_HTTP_PORT`，默认 10809，=0 关闭），因为 opencode 这类 Bun 编译的原生二进制只认 HTTP 代理、SOCKS 直接 `UnsupportedProxyProtocol`。分流规则对 http 入口同样生效。
  - **但实测该端口并未由 v2rayN 真正监听**：v2rayN 对 `ConfigType=Custom` 会按自己的规则重写 `inbounds`（只有 10808 / 10810 两个 mixed）。opencode 的 HTTP 代理入口只能认 10808（mixed 同端口同时说 SOCKS 和 HTTP）。
  - **主入口 10808 必须写 `mixed` 而不是 `socks`**（2026-11-07 定案）：v2rayN 自己生成的 inbound 全是 mixed（源码 `ServiceLib/Services/CoreConfig/V2ray/V2rayInboundService.cs`：`inbound.protocol = nameof(EInboundProtocol.mixed)`，端口 = `LocalPort + (int)protocol`，socks=+0 / socks2=+1 / socks3=+2）。我们这份整包配置覆盖了它的 inbounds，若写 `socks` 就变成"只有 mux 配置不认 HTTP"，opencode 一换到普通节点就废；写 `mixed` 后选 mux 和选普通节点都用 `127.0.0.1:10808`，一个端口通吃。
- **额度桶 xray 配置**（`CFST_TUNNEL_HK` / `CFST_TUNNEL_ALIYUN` 控制，缺配置只 `[WARN]` 跳过）：`data\xray_hk_config.json` 同时生成 hk-a（`HK-A-` × 30 个 CF 边缘 IP）、hk-b（`HK-B-` × 30）与 aliyun（`ALIYUN-` 单出口直连 443），每个入口各有 mixed inbound、独立 balancer 和分流规则副本；aliyun 的 UUID 取 `CFST_ALIYUN_UUID`（留空回退 `CFST_VMESS_UUID`），地址取 `CFST_ALIYUN_ADDR`。`egress_pool.json` 同步注册 4 个成员（`us` 10 / `hk-a` 20 / `hk-b` 30 / `aliyun` 40）。
- **出口池快照 `data\egress_pool.json`（2026-12-17 新增）**：每次刷新产出，带单调递增的 `generation`（取刷新时刻 epoch 秒）。每个成员记 `id / priority / port / owner / config / edge_count / egress_ip / colo`，其中 egress 与机房码由"走那个隧道口问一次 cloudflare trace"白拿（实测 `us=LAX / hk-a=HKG / hk-b=HKG / aliyun=SJC`，零凭据、零额度成本）。另记 `direct.v6_present`（有无全局 IPv6 地址 + `::/0` 路由）——校园网实测常常**没有**，所以直连腿必须发现式注册，不能硬编两条。

  - **`us` 成员额外记事实**（2026-12-24，docs\bugs.md #22）：`kernel_remarks` / `kernel_nodes`（读 `binConfigs\config.json`）。10808 只是"v2rayN 当前内核"的别名，不留下这份证据，事后根本无法判断那段时间 `us` 究竟是谁在出口。**判定只写在 Watch-Quota 的 `Test-BucketIdentity` 一处**，池里放事实、不放结论。
  - **消费方按 mtime 重读**：Watch-Quota 的 `Load-EgressPool` 每轮比对 mtime。原先只在启动时读一次，而守护一跑就是几天 —— 换血后的新成员、新实测出口整天不生效。
  - 为什么要它：出口清单原先抄在三处（shim 的 `BUCKET_PORTS`、Watch-Quota 的 `$BucketOrder`、心跳的端口表），加一个出口改三处；且"消费者手里的东西是否跟上换血"没有统一判据。现在生产者唯一，比对 `gen` 就能发现过期。
  - 失败**不影响订阅**：整段包在 try 里，只打 `[WARN]`（订阅才是主产物）。
  - PS 5.1 注意：`ConvertTo-Json` 对单元素数组会塌成对象，消费方（Python）必须兼容 dict/list 两种形状。
- **体积守卫**：单个 outbound > 4000 字符、或整份 > 200000 字符、或含 `PSPath` 即 `[FAIL] exit 1`（防 `ConvertTo-Json` 递归序列化卡死，见 `bugs.md` #5）。池快照同样检查含 `PSPath` 即抛错。

## scripts\Check-Node-Life.ps1

存活台账。**⚠ 判据盲区**：台账只做 **TCP 连接**探测，而校园网的软封锁是"**TCP 通、TLS 握手无响应**"——实测同一时刻 `30/30 节点 TCP 全通`，但经隧道发 30 个请求只有 `5/30` 成功。所以台账报的"322 存活"不代表可用，**禁止再用它判断"某项优化是否有效"**；判断可用性只能看 `data\mux_health.log`（心跳成功率）或实际打开网页。

- 台账 `data\node_life.csv`（无 BOM，列 `IP,FirstSeen,LastAlive,FirstDead,Status,Misses`）记录每个 IP 的登记时间、最后存活时间、判死时间。
- **纯 TCP 探测**（实测不触发校园网拉黑），已改为 `.NET ConnectAsync` 并发批量探测：每批 32 路（与 `cfst.exe -n 32` 对齐），同批共享一个超时窗；最坏耗时从 `个数×2.5s` 降到 `ceil(个数/32)×2.5s`（约 40 秒），判死语义不变。
- 连续 2 次失败才判死（`Misses>=2`），避免单次超时误判；已登记且仍存活的 IP 不重置计时（保护降级沿用旧列表的场景）；超过 `-RetainDays`（默认 7 天）的记录自动清理。
- `Main.ps1` 每轮自动调用（登记本轮 `surviving_ips.txt` 并探测历史记录）；也可手动 `-NoRegister` 只探测。

## scripts\Keep-Mux-Alive.ps1

把 30 条 mux 会话**持续保持连接**，让每个 CF IP 一辈子只握 1 次手。

**为什么要做**：mux 会话空闲约 **9 秒**就被回收（+9s 时 29 条掉到 9 条、+24s 只剩 1 条），而浏览节奏正是"点一下、看几秒"——每次重连 = 1 次握手，一轮页面烧掉 30 次额度（这才是"开了 mux 还被封"的真因）。

**做法**：`curl.exe --parallel --parallel-max 30` 经 `socks5h://127.0.0.1:<CFST_LOCAL_SOCKS_PORT>` 背靠背发 30 路并发（一轮 1.5~5s，冷启动约 15s），轮间睡 `CFST_KEEPALIVE_INTERVAL`（默认 **3s**，必须 < 9s 窗口）；靠 roundRobin 一轮命中全部 30 个 outbound。

**实测结果（校园网 ZJPU-WLAN）**：连续 27 轮 / 3.5 分钟全程 `ok=30/30`、`alive=30`，`newconn` 只在冷启动出现 30、之后 **26 轮全 0** —— 连接四元组（`RemoteAddress|LocalPort`）从头到尾没变过，握手次数被彻底摁住。**`newconn` 就是 TLS 握手次数**（脚本用连接指纹表统计），这是本项目唯一真正要压到 0 的量；换血后必然冒出一批（约 30 个），其余时间必须为 0。

### 判据教训（三条，踩过）

1. **不能用"两轮节点集合重合率"论证"没有新握手"**——roundRobin 是确定性的，会话被重建也照样落回同一个 IP，重合率永远是 100%。必须看本端端口。
2. **判据来源必须是"内核在跑的配置"**：早先 `alive`/`newconn` 按 `data\surviving_ips.txt`（台账）过滤连接，而 v2rayN 更新订阅后**并不会重载内核**，台账与内核实际连的 IP 交集 0/30 → `alive` 恒 0、`newconn` 恒 0，日志看起来完全健康，实际**根本没在数**。现已改为读 `binConfigs\config.json` 的 outbound 地址。判定"某项优化是否有效"前，先确认日志里的 `alive` 不是 0。
3. **绝不能发 `Connection: close`**：发 close 时流一结束 mux 会话就留不住，每轮 `newconn≈ok`（每轮重新握手 30 次，**越保活越糟**，实测 `ok=9~17/30`、轮轮撞 25s 超时）；不发 close 时 `--parallel` 一开始就为 30 个 URL 各开一条连接、整轮保持活跃，会话才留得住。

### curl 参数两个坑

- `-o NUL` 只对**紧跟它的第一个** URL 生效，其余会把响应体吐进 stdout 和状态码拼行（`handshake error: ...400`），按行匹配就成"1/30 成功"并错误退避——必须每个 URL 各配一对 `-o NUL`。
- `Start-Process -ArgumentList` 在 PS 5.1 下不给含空格的元素加引号，`-H 'Connection: close'` 会被拆成 `-H Connection:` + 位置参数 `close`，curl 把 `close` 当成第 4 个 URL（表现是多一行 `000`）。

### 目标地址

**没有"打自己源站本地 400 省出口带宽"的捷径**：目标是**源站域名**时命中路由里的直连规则（XShell），直连不进隧道 = 等于没心跳。试过用 curl 的 `--connect-to` 把目标地址换成 CF IP 绕过——**无效**：判据实验把目标换成不可路由的 `192.0.2.1` 仍 2.29s 秒回 400，说明 curl 交给 SOCKS5 代理的目标仍是**域名**。因此目标必须走 catch-all 均衡器，默认 `cp.cloudflare.com/generate_204`（`CFST_KEEPALIVE_TARGET` 可改）。

### 隧道容量与退避

30 路并发走隧道 `30/30` 成功、峰值 30 条会话命中 30 个节点——源站扛得住。带**自适应退避**（成功率 < 80% 时按 2/4/8 倍拉长轮间空档，实测热点上 30 路 × 6 秒猛打 5 分钟会整条链路连同 google 一起超时）。

退避的指数**必须先夹再转 Int32**：`[int][Math]::Pow(2, 31)` = 2147483648 会抛 `PSInvalidCastException`，把整个心跳循环打死（`keepalive_crash.log` 里 12-20/12-23/12-24 各一次，见 docs\bugs.md #21）。

健康数据写 `data\mux_health.log`（`round/ok/alive/newconn/backoff/elapsed_ms`，每 10 轮一行、>2MB 轮转），这是**唯一能反映"隧道能不能用"的判据**。

每轮还带 `bucket=` 与 `conc=`（本轮并发数），否则多轮日志分不清是哪个桶、并发是多少。

**冷启动爬坡（2026-12-24）**：切桶 / 隧道重载 / 守卫恢复 / 换血之后，30 路同时新建就是几十次 TLS 握手（实测 hk-b `newconn=311`），等于主动给校园网 DPI 递刀。所以 `Start-Warmup` 把并发按 `8 → 16 → 30` 爬坡，并且**健康快照的分母跟着本轮并发走** —— 否则 8 路全成功会被 shim 读成 `8/30`，当场把好隧道判坏。

**出口边数封顶（2026-12-25）**：每轮并发还要按 `data\egress_pool.json` 的 `edge_count` 封顶为 `min($Concurrency, max(2, edge_count))`（池读不到退回节点 IP 数）。校园 `us`/`hk-a`/`hk-b` 是 30 个边，仍 30 路；单出口的 `aliyun`（`edge_count=1`）只跑 2 路，既保留最小健康样本，也不再把同一出口打满，分母 `$total` 仍随实际并发 `$roundConc` 走。`Get-BucketEdgeCount` 按池文件路径 + `LastWriteTimeUtc` 缓存 `bucket -> edge_count` 映射，仅 mtime 变化才重读解析，避免每 3 秒心跳重复读盘。

另**每轮**（不是每 10 轮）覆盖写一份 `data\tunnel_health`（`<epoch 秒> <ok> <total> <alive> <running|paused> <bucket>`，无 BOM），供 `Proxy-Shim.py` 逐连接判读——它是 opencode 的唯一出口，靠这份快照才能在"隧道活着但不干活"时几十秒内改走直连。心跳暂停/等待时写 `paused`，shim 把它当"未知"处理。

### 三个守卫

1. **配置守卫**（每 10 轮读一次 `binConfigs\config.json`，路径由 `CFST_V2RAYN_DB` 推导，可用 `CFST_V2RAYN_CONFIG` 覆盖）：`remarks` 不是 `CFST-AUTO-mux` 就打 `[PAUSE]` 并每 60s 复查——切到别的节点时不再白烧那个节点的流量，也不会把 `alive=0` 的假故障写进日志；换回来自动 `[RESUME]` 并重建指纹表。
2. **网络守卫**（只有 `data\proxy_mode=proxy` 才心跳；`direct` 或热点 `quota` 都打 `[PAUSE]`）：即使挂着 mux 配置，人在手机热点上也不心跳。心跳的唯一意义是骗过校园网的"每 IP 握手次数"计数，热点没有这种 DPI，跑起来只是约 5 req/s 的手机流量 + 换血后固定的 30 次握手；`quota` 模式下只有额度主机走隧道，普通主机直连，同样不需要 30 路心跳。这个判据与"挂哪个节点"无关，纯粹看校园 DPI 的 30 路 mux 心跳有没有必要；顺带让热点下跳过配置漂移重载。回校园后 mode 变 `proxy` 就在下一轮复查自动恢复心跳并补上重载。
3. **配置漂移检测**（每 10 轮）：比较 `guiConfigs` 里最新 mux 配置与 `binConfigs\config.json` 的 IP 集合，不一致就 `schtasks /run /tn CFST-Reload-Core` 触发提权重载。

两个"读"守卫都是**读不到就放行**（宁可多跑也不要静默停摆）。

**暂停期间仍维护 HK 隧道（2026-12-16 修复，2026-12-17 简化）**：`Update-HkTunnelIfDrifted` 在暂停分支 `continue` **之前**也会调用（每 300s 一次），它现在只做一件事——调 `Start-TunnelHK.ps1 -Ensure`（幂等，内容一致时零成本），若实例真的被重载了才重建指纹表。因为 hk-a/hk-b 走本机独立 xray，**与 v2rayN 挂哪个节点、是否在热点无关**——原结构下心跳一暂停（或一死），换血的新 IP 就永远进不了 HK 隧道，表现为"隧道全超时 → shim 兜底直连 → 看起来像额度用完"（见 `bugs.md` #17）。

- 是否真的重载了，靠**比较 xray 进程最早启动时间的前后值**判断，不去捕获子进程 stdout：`Start-Process -RedirectStandardOutput` 会让 PS 5.1 以继承句柄方式创建子进程，长驻 xray 会把管道一直吊住（`Start-TunnelHK.ps1` 里有同一条注释）。
- 漂移判据不再在本脚本里复制一份（原先的 `Test-HkDrift` 已删除）：两处判据迟早给出两个答案。
- 函数内改写主循环变量一律用 `$script:` 前缀（裸赋值只作用于函数局部作用域，会让 `newconn`/`alive` 判据当场失真）。
- 启动时回收 `%TEMP%` 里历史遗留的 `cfst_keepalive_codes_*.txt`（按 PID 是否存活判断），每轮读完状态码即删自己的那份。

**静默死亡守卫**：脚本级 `trap` 把异常（含脚本行号与 `ScriptStackTrace`）写进 `data\keepalive_crash.log`（>1MB 轮转）并在 `mux_health.log` 留一行，然后继续跑；连续 20 次才放弃。此前 `$ErrorActionPreference='Stop'` + wscript 隐藏启动 = 死得毫无痕迹。

**看护**：本进程由 `Watch-OpencodeProxy.ps1` 监管（见该模块"心跳看护"），不再依赖"它自己会一直活着"。

**已知边界**：若哪天用非 `ZJPU-WLAN` 的 SSID（或读不到网络身份的有线）上校园网，`proxy_mode` 会保持上一次的 `direct` → 心跳误停；此时把该 SSID 加进 `CFST_OPENCODE_CAMPUS_SSID` 即可。

由根目录 `Start-KeepAlive.vbs` 静默启动，并已挂进用户启动目录（`Start-KeepAlive.vbs.lnk` → `wscript.exe`，无窗口）；`CFST_KEEPALIVE=0` 可关闭。代价：约 5 req/s 的 204 探测流量（百 MB/天量级）。

### 额度桶跟随

每轮读 `data\quota_active` 决定保活哪个桶：

| 桶 | 配置来源 | 端口 | 漂移检测动作 |
|---|---|---|---|
| `us` | v2rayN 的 `binConfigs\config.json` | `CFST_LOCAL_SOCKS_PORT`（10808） | `schtasks /run /tn CFST-Reload-Core` |
| `hk-a` | `data\xray_hk_config.json` 里 `HK-A-` 前缀的 outbound | 10818 | 配置内容哈希变化或进程/端口异常 → `scripts\Start-TunnelHK.ps1 -Ensure` |
| `hk-b` | 同上，`HK-B-` 前缀 | 10828 | 同上 |
| `aliyun` | 同上，`ALIYUN-` 前缀 | 10838 | 同上 |

桶一变就重建连接指纹表并把 `$round` 归零（立即复查守卫，避免拿旧桶的 `alive` 判断新桶）。切桶时另一个桶空闲，会一次性多付约 30 次握手（设计内成本）。`alive`/`newconn` 只统计到节点 443 端口的已建立连接——阿里云主机同时开着 SSH(22)，不筛端口会把 SSH 连接误算成隧道存活。

## scripts\Reload-Core.ps1

解决"换血不生效"。v2rayN 对 `ConfigType=Custom` 的整包配置订阅，**每 30 分钟把新内容下载进 `guiConfigs\<uuid>.json`，但不会重新应用到运行中的内核**——实测三次更新后 `binConfigs\config.json` 一直是旧的那份，`xray.exe` 从早跑到晚都是同一批 IP。

后果：(1) 6 小时换血形同虚设（新 IP 进了订阅、进了 `burned_ips.txt` 冷却，却从没被使用，冷却池被白烧）；(2) 心跳判据失明。

**做法**：比较「`guiConfigs` 里最新 `remarks=CFST-AUTO-mux` 配置」与「`binConfigs\config.json`」的节点 IP 集合，不一致就重载。**实测 v2rayN 没有内核看门狗**：杀掉 `xray.exe` 后 20 秒内不会自己拉起，所以默认**直接重启 v2rayN**（实测约 8 秒恢复，`[DONE]` 校验内核 IP 与订阅一致且 10808 监听）。

**三个必须的守卫**：

1. 只在运行配置的 `remarks` 是 `CFST-AUTO-mux` 时动作——用户切到别的节点时两份配置永远"不一致"，不设这个守卫会一直杀内核。
2. **必须提权**——v2rayN 由计划任务 `v2rayNAutoRun_*` 以 `RunLevel=Highest` 拉起，普通权限 `Stop-Process` 直接"拒绝访问"。**注意 `-ErrorAction SilentlyContinue` 会把它吞成"看起来成功了"**，第一次实验就这么误判成"杀掉了但没自愈"。
3. 由计划任务 `CFST-Reload-Core`（`RunLevel=Highest` + `LogonType=Interactive` + `wscript.exe` 调根目录 `Reload-Core.vbs`，无窗口无 UAC）执行，`Keep-Mux-Alive.ps1` 用 `schtasks /run` 触发。

日志 `data\core_reload.log`。注册用 `scripts\Install-ReloadTask.ps1`（需管理员，一次性）。

## scripts\Set-OpencodeProxy.ps1

让 opencode 走本项目隧道的开关。`-Action On|Off|AutoDetect|Status [-Probe]|Clear|Lock|Unlock`；`Lock` 可带 `-Mode proxy|direct|quota` 与 `-TtlMinutes N`（0=永久）。

**根因与 CFST 节点被封是同一个**：`api.opencode.ai` 解析到 `172.66.173.149`、`models.opencode.ai` / `models.dev` 解析到 `172.67.x`，全在毒瘤段名单里，校园网内直连 100% 超时。

**现在只做一件事：往 `data\proxy_mode` 写 `proxy` / `direct` / `quota`**（无 BOM），真正的转发由 `scripts\Proxy-Shim.py` 逐条连接决定。`HTTPS_PROXY` 是**一次性**迁移到 `http://127.0.0.1:10815` 的，此后恒定不变——所以切网不改环境变量、不重启任何进程。

| Action | 行为 |
|---|---|
| `On` / `Off` | 手动强制 `proxy` / `direct` |
| `AutoDetect` | 按网络身份自动判断（见下） |
| `Lock -Mode proxy\|direct\|quota [-TtlMinutes N]` | 写 `data\proxy_manual`（内容为到期 epoch 秒，0=永久）并切到该模式；有效期内 AutoDetect 不改写 |
| `Unlock` | 删除 `data\proxy_manual` 并立即跑一次 AutoDetect |
| `Status [-Probe]` | 打印网络身份 / 热点模式 / 应为模式 / `proxy_mode` / 手动锁状态 / HKCU 变量 / shim 端口 / 隧道口 / 后台服务在连谁。**`连 shim=N 条 / 直连隧道=0 条` 是"服务真的在用 shim"的实况判据**，比看环境变量可靠 |
| `Clear` | 逃生口：清掉全部用户级代理变量、彻底绕开 shim |

**AutoDetect 的判据不是连通性测试，是网络身份**：读默认路由网卡对应的连接名（WLAN 的 `Name` 就是 SSID），命中 `CFST_OPENCODE_CAMPUS_SSID`（默认 `ZJPU-WLAN`，逗号分隔、忽略大小写）→ 写 `proxy`；其余（手机热点等）→ 写 `CFST_HOTSPOT_MODE` 指定的模式（默认 `quota`：仅额度主机走隧道、普通网站直连；`direct` 恢复旧的全直连行为）；读不到网络身份（有线/隐藏网络）时保持现状不猜。热点模式下 `data\proxy_manual` 到期（TTL 到期）会自动删除并继续自动判定。

**为什么废弃连通性探测**：实测两种网络下 `models.opencode.ai` / `api.opencode.ai` 都能直连成功（校园 0.8~2.0s、热点 8.0s；两域名同时解析到两个 CF 地址，curl 撞上哪个纯看运气），"通/不通"根本区分不了校园网与手机流量，反而会把校园网误判成"不需要代理"。

### 三个关键点

1. **`NO_PROXY` 必带**——opencode 的 CLI 要访问它自己起的 localhost API，被代理掉表现为"模型列表 0 条"（踩过，一度误判成"代理生效但模型挂了"）。
2. 老的"改环境变量 + 重启 serve"被**进程环境竞态**打败，已废弃；现在只有首次迁移那一次会重启 serve，日常切网不重启。`CFST_PROXY_WATCH_RESTART=0` 可关（那就得手动重开一次 opencode 才让迁移生效）。
3. shim 在 `proxy` 模式下连不上 `10808` 会**自动降级直连**（`[FALLBACK]`），所以"隧道没起来"不再需要返回码 2 干等。

**用户级环境变量必须绕开 `[Environment]::SetEnvironmentVariable`**：实测它每次广播 `WM_SETTINGCHANGE`，本机有挂起窗口时**单次调用 18.3 秒**，连写 7 个变量直接把脚本挂死。改成直接写 `HKCU\Environment` + 自己用 `SendMessageTimeout`（100ms 超时 + `SMTO_ABORTIFHUNG`）广播，实测注册表写入 13ms、整套 < 50ms。

**实测**：校园网经隧道 `api.opencode.ai` 404/1.4s（到达）、`opencode run --standalone` 10.1s 拿到回复。

**副作用要知情**：`HTTPS_PROXY` 是用户级变量，会影响所有认代理的程序（curl/npm/python 等），它们统一走 shim、跟着同一份 `proxy_mode` 切换；shim 会降级直连，所以 v2rayN 没跑也不会把它们一起打死。真怀疑 shim 本身有问题时用 `-Action Clear`。

**手动锁定**：`data\proxy_manual` 有效期内 AutoDetect 只打 `[MANUAL] skip auto-switch (proxy_manual present, <until|永久>) → keep <当前>` 并保持现状（仍会先补齐 `HKCU\Environment`、必要时重启一次服务），不再按 SSID 改写 `proxy_mode`。文件内容为到期 epoch 秒（`0` 或旧版 0 字节文件 = 永久）；到期后 AutoDetect 自动删文件继续判定，也可用 `-Action Unlock` 立即解除。

## scripts\Watch-OpencodeProxy.ps1

让 AutoDetect **全自动**跑起来的常驻守护。

- 每 `CFST_PROXY_WATCH_INTERVAL`（默认 10 秒）在进程内读一次当前网络名（几十毫秒、零流量），**网络名一变就调一次 `Set-OpencodeProxy.ps1 -Action AutoDetect`**。
- **每轮另做一次 shim 功能探针**：连上 10815 发一条 `GET http://cfst-shim-health.local/`，shim 在内存里直接回 `200 OK`（不解析、不拨号、不出外网），2 秒内必须有回包。端口在监听不等于能用（见 `bugs.md` #12：事件循环卡死、端口一直 LISTEN，客户端全是超时/`ECONNREFUSED`）。
- **连续 2 次探针失败**才判挂起：先杀掉无响应的 shim（按命令行含 `Proxy-Shim.py` 匹配），再借 AutoDetect 拉起。
- 重启带节流：`CFST_SHIM_RESTART_GAP`（默认 60s）内不重复杀，连续 `CFST_SHIM_MAX_RESTARTS`（默认 3）次仍无效就暂停 `CFST_SHIM_GIVEUP`（默认 1800s）。状态写 `data\shim_restart.state`（`last_restart/fail_streak/giveup_until`，无 BOM），守护自己重启也不会忘记"刚重启过"，**不会无限重启**。
- AutoDetect 返回 2（shim 起不来）就 30 秒后重试；状态没变什么都不做（幂等）。
- 每 `CFST_SHIM_SAMPLE_EVERY`（默认 3）轮把 `python/opencode/xray` 的内存与句柄写进 `data\resource_sample.csv`（`time,shim_*,oc_*,xray_*`，>2MB 轮转），供内存泄露定位。
- 单实例靠互斥量 `Local\CFST-OpencodeProxyWatch`，重复启动直接退出。
- 日志 `data\opencode_proxy.log`（`时间 | [RUN] net=... reason=net-change|retry code=... ms :: 摘要`，>2MB 轮转 `.1`）。

由根目录 `Start-ProxyWatch.vbs` 静默启动，已挂用户启动目录；`CFST_PROXY_WATCH=0` 关闭。

**已知假阳性**：`Status` 里检测守护进程是按命令行匹配 `Watch-OpencodeProxy`，从命令行里带这个字符串的 shell 里跑 `Status` 会把自己那条也算进去。

**手动锁定**：`data\proxy_manual` 存在且未过期时，`reason=net-change` 分支直接记 `[MANUAL] skip auto-switch` 并跳过 AutoDetect（`shim-hung` / `retry` 仍照常走 AutoDetect，自愈不受影响）。每轮轮询还会检查文件里的到期 epoch：到期即删除并记 `[MANUAL] lock expired`，随后以 `reason=lock-expired` 触发一次 AutoDetect（不等网络变化）；`0`/空内容按永久锁处理。

**网络身份去抖**：实测一次切网在 1 分钟内被读成 4 种身份（`ZJPU-WLAN → 未识别 → lyc-phone → ZJPU-WLAN`），每次都改写 `proxy_mode`，于是 `Keep-Mux-Alive` 反复 `[PAUSE]/[RESUME]`——**一次 RESUME 实测 `newconn=96`**。现在：新名字要连续读到 `CFST_NET_CONFIRM_SAMPLES`（默认 2）次、且距上次切换超过 `CFST_NET_CHANGE_HOLD`（默认 120s）才动手，否则只记 `[HOLD] net=... 样本 1/2 冷却剩余 Ns`；`未识别` / `Unidentified` 视为**不是网络身份**（以前会被当成"非校园"→ 写 direct 把隧道关掉）。`[START]` 行会打印这两个参数。

**心跳看护（2026-12-16 新增）**：每 `CFST_KEEPALIVE_CHECK_EVERY`（默认 6 轮 ≈ 60s）查一次 `Keep-Mux-Alive.ps1` 进程在不在，没了就 `wscript.exe Start-KeepAlive.vbs` 静默拉起。

- **判据是"进程在不在"，不是 `tunnel_health` 新不新**：心跳被守卫暂停时进程仍活着并每 60s 写 `paused`，那种情况下重启只会让它再暂停一次，白烧握手。
- `proxy_mode=direct` 时不动手（热点本来就不该跑心跳）；读不到 mode 按"需要心跳"处理。
- `CFST_KEEPALIVE=0` 或 `CFST_KEEPALIVE_WATCH=0` → 看护自动失效（不与用户对着干）。
- 节流与止损沿用 shim 那一套：`CFST_KEEPALIVE_RESTART_GAP`（300s）/ `CFST_KEEPALIVE_MAX_RESTARTS`（3）/ `CFST_KEEPALIVE_GIVEUP`（1800s），状态落盘 `data\keepalive_restart.state`（`last_restart/fail_streak/giveup_until`，无 BOM），心跳恢复后清零。
- **为什么必须有**：此前心跳是"自愈孤儿"——它一死不仅没了保活，HK 桶的配置漂移检测也一起停摆；实测死了 8 小时无人发现（见 `bugs.md` #17）。

## scripts\Proxy-Shim.py

本地 HTTP 代理转发器，**opencode 自动切直连/隧道的正解**。`HTTPS_PROXY` **永久**指向它（默认 `http://127.0.0.1:10815`，`CFST_PROXY_SHIM_PORT` 可改）。

**端口选择**：**不能用 10808 附近的端口**——实测 xray 会占 10808/10810/10812 且随 inbound 数量往上漂移。

**基本模型**：纯 `asyncio.start_server`，每个连接一个协程（读请求 → 连下游 → 双向 pipe）。逐条连接读 `data\proxy_mode`（`direct`/`proxy`/`quota`）决定去向：`proxy` → 给 `127.0.0.1:10808`（v2rayN 的 mixed 入口，`CFST_TUNNEL_PORT` 可改）发 HTTP CONNECT 走隧道；`direct` → 自己直连目标；`quota`（热点默认）→ 仅额度主机（`CFST_QUOTA_HOSTS`，默认 `opencode.ai` 及子域）走隧道并沿用原有健康门控/熔断/台账，其余主机直接直连（日志 `[quota->direct]`，不做门控、不探针、不付首字节预算）。

**回退是对称的**：`proxy` 连不上隧道 → 降级直连（`[FALLBACK]`）；`direct` 连不上目标 → 改走隧道（`direct->proxy`，热点/校园网里 CF 边缘地址经常"直连黑洞、隧道可达"）。

**这才是"切网自动切换"的正确形态**：切换只是写一个文本文件，不改环境变量、不重启任何进程。

### 三道闸兜住"隧道活着但不干活"

**闸一：健康门控（三态，`good` / `bad` / `unknown`）**

读 `data\tunnel_health` 快照判定。任一条件成立就算"没有好证据"：快照缺失 / 桶名与 `data\quota_active` 不符 / `paused` / 超过 `CFST_HEALTH_MAX_AGE_MIN`（默认 10 分钟，按 epoch 与文件 mtime 双判）未更新 / 无成功样本 / 成功率低于 `CFST_TUNNEL_HEALTH_MIN_RATE`（0.8）。

**迟滞（2026-12-24，docs\bugs.md #22）**：上面那句里的 0.8 现在是**恢复**阈值。降级必须同时满足 `rate <= CFST_TUNNEL_HEALTH_BAD_RATE`（默认 0.6）**且**连续 `CFST_TUNNEL_HEALTH_BAD_STREAK`（默认 2）份**不同**快照（身份键 `(epoch, ok, total, mtime)`，同一份快照被多条连接重复读到只算一次）；中间带维持上一次判定不动作。原因：单阈值在软封锁边缘必然来回切（同一分钟 22/30 判坏→送直连、24/30 判好→送回隧道），每次抖动都可能让直连腿吃 429 并被记进台账，最后凑成"隧道判坏 + 直连被锁"的 `[NO-EGRESS]` 死锁。回收已建立连接的判据仍是独立的一套（闸三，见 #20），**不要共用阈值**。

判为 `bad`/`unknown` 后的退路**按主机类型分流**：

| 目标 | 退路 | 理由 |
|---|---|---|
| `CFST_QUOTA_HOSTS`（默认 `opencode.ai`，后缀匹配） | **仍优先隧道** | 校园网直连出口的免费额度已耗尽，推直连 = 必 429 |
| 其它主机 | **fail-closed，先走直连**（记 `[GATE] health unknown/stale bucket=<快照桶> active=<活动桶> → direct (<原因>)`） | 治"程序启动卡 8~25 秒" |

唯一能压过"额度主机优先隧道"的是**桶级熔断**（记 `[break->direct]`）。

后台探测补证据：判为 `bad`/`unknown` 时节流 60 秒触发一次真实探测（CONNECT + TLS 握手，`[GATE] probe bucket=… ok|fail …ms`）；探测成功写 `_probe_ok_until[bucket]`（`CFST_GATE_PROBE_TRUST_TTL`，默认 60s）当作真实证据。

**闸二：首字节兜底**

CONNECT 成功、把客户端首包转给上游后，若 `CFST_TUNNEL_FIRSTBYTE_TIMEOUT`（**2 秒**）内上游一个字节都不回，**按主机类型分路**：

| 目标 | 动作 |
|---|---|
| 额度主机 | 先在**同一个桶**重开隧道连接、重放首包（`[FIRSTBYTE-RETRY]`，`CFST_QUOTA_TUNNEL_RETRIES` 默认 1 次 × `CFST_QUOTA_RETRY_TIMEOUT` 默认 3s）；全部失败才 `[FIRSTBYTE-DIRECT]` 兜底直连 |
| 普通主机 | 立刻直连重试（`[FIRSTBYTE]`） |

只对 443 的 CONNECT 生效。换连接 = 换 mux 会话/节点，成功率远高于直连；`5s+3s+3s≈11s` 仍压在客户端等待预算内。**这条是 2026-12-14 的关键修复**：额度按出口 IP 计，直连出口通常就是已经耗尽的那条腿，旧行为把"隧道慢了一拍"变成"必然 429"（见 `bugs.md` #16）。

**闸三：桶级熔断**

每桶独立计数，**只有"首字节重试全失败"+1、成功清零**。同一桶连续 `CFST_TUNNEL_BREAK_AFTER`（3）次超时就冷却 `CFST_TUNNEL_BREAK_SECONDS`（300s），记 `[BREAK] bucket=<x> 连续 N 次首字节超时 cool-down 300s`；冷却结束只放 **1 条**连接做半开探测（`[HALFOPEN]`，成功恢复、失败立即再熔断）。

- 冷却期内普通主机记 `[BREAK] bucket=<x> 熔断中 → direct`。
- **额度主机每 `CFST_BREAK_QUOTA_TRIAL_GAP`（30s）仍放 1 条真实隧道试验**（`[BREAK-TRIAL]`，失败不改冷却）——直连对它们等于 429，而硬等 300 秒会把已恢复的桶一起关在门外。
- 熔断严格**桶级、绝不全局一刀切**——校园网直连部分 Cloudflare 站点会黑洞。

**直连兜底不再是无条件的（2026-12-17）**。`CFST_QUOTA_DIRECT_FALLBACK` 决定额度主机在隧道失败后能做什么：

| 值 | 行为 |
|---|---|
| `auto`（默认） | 只有**至少一条直连腿没被台账（quota 或 route 未过期记录）挡住**时才兜底；否则直接断开并打 `[NO-EGRESS]` |
| `0` | 绝不兜底，快速失败 |
| `1` | 总是兜底（2026-12-16 之前的行为，逃生口） |

- 直连腿**发现式注册**（不硬编）：`direct-v4` 恒定；`direct-v6` 只在池快照 `direct.v6_present` 为真时才算存在。实测校园网常常没有全局 IPv6 地址也没有 `::/0` 路由 → 只有 v4 一条，而它是共享 CGNAT（今天 156 次 `local=` 全是它）。
- 兜底真发生时，日志带 `member=direct-v4/v6` + `peer=` + `local=`：**额度按出口 IP 计**，没有这三个字段就无法把某次 429 归因到具体出口。
- 反向信号：隧道侧失败写 `data\tunnel_fail`（`<epoch> <bucket> <host> <kind>`，kind = `firstbyte`/`break`/`connect`，按桶节流 `CFST_TUNNEL_FAIL_LOG_GAP=10s`），供 Watch-Quota 走"先自愈再判定"，绝不把链路问题记成额度问题。
- 非额度主机的行为**一字未改**：仍然立刻直连重试（那是 #14"程序启动不再卡 8~25 秒"的修复，不能回退）。
- 启动 banner 现在会打印 `pool_gen / ledger=<条数> / direct=<成员> / blocked=<被台账挡住的> / quota_fallback=<模式>`，切换后一眼可核对状态。

**健康快照明确全失败时回收僵死连接（2026-12-20；`bugs.md` #19/#20）**

- 背景：`tunnel_health` 测出当前桶不干活（如 `ok=0/30`）时，已经建立的 opencode 流式连接仍钉在旧 mux 会话上，不会自己迁移；它只能等 `CFST_PIPE_IDLE_TIMEOUT=300s` 才被回收（12-19 两次 304~307s 的 `ECONNRESET` 正是 `[IDLE]` 到点）。真长思考（reasoning 字节持续流动）不受 300s 影响，不能退回按单方向 60s 计时（`bugs.md` #13）。
- 触发：`Proxy-Shim.py` 的 `health_reaper()` 每 `CFST_SHIM_HEALTH_REAP_POLL`（默认 5s）巡检；`snapshot_reap_verdict()` 只在快照新鲜/桶匹配/`running`/有样本且 `ok/total <= CFST_SHIM_HEALTH_REAP_MAX_RATE`（默认 0.0，即仅 `ok=0/30` 全失败；**不复用新建连接门控的 0.8 阈值**）时判 `bad`。同一桶需连续 `CFST_SHIM_HEALTH_REAP_STREAK`（默认 2）份**不同**坏快照，期间任意非坏/过期快照或切桶都会清零；每桶回收后冷却 `CFST_SHIM_HEALTH_REAP_GAP`（默认 120s）。
- 选谁：只选 `via_tunnel`、桶匹配、命中 `CFST_QUOTA_HOSTS`、`created <= 快照 mtime`，且 `last_activity` 距现在 ≥ `CFST_SHIM_HEALTH_REAP_IDLE`（默认 60s）的连接。`pipe()` 每转发一个读写块都会刷新该连接的 `last_activity`（monotonic），所以仍在流式输出的长回答绝不会被切；只回收真正双向静默的僵死连接。
- 日志与边界：`[HEALTH-CUT] bucket=<x> 快照 ok=… (…%) 连续 N 轮；断开 M 条静默≥…s 的额度主机连接（客户端将重连）`。直连/普通主机/`good`/`unknown`/`paused`/桶不符一律不动；`CFST_PIPE_IDLE_TIMEOUT=300` 不变。`CFST_SHIM_HEALTH_REAP=0` 可整体关闭。热点直连黑洞没有隧道健康快照，不在覆盖范围。

### 其它关键行为

**额度桶选择**：`proxy` 模式不写死 10808，而是每条连接读 `data\quota_active`（按 mtime 缓存，读不到按 `us`）：

| 桶 | 端口 |
|---|---|
| `us` | `CFST_TUNNEL_PORT`（默认 10808） |
| `hk-a` | 10818 |
| `hk-b` | 10828 |
| `aliyun` | `CFST_TUNNEL_PORT_ALIYUN`（默认 10838） |

日志与 banner 都带 `bucket=`；`data\tunnel_health` 第 6 字段是 bucket，与当前桶不匹配时视为"未测量"。

**额度 429 自愈（`data\shim_recycle` 回收信号）**：`Watch-Quota` 检测到额度错误后把序号 +1；shim 每 `CFST_SHIM_RECYCLE_POLL`（5s）比对一次，序号变了就记 `[RECYCLE] 序号 N 变化，关闭 M 条已建立连接` 并断开**全部已建立连接**（`_active_pairs` 成对关客户端与上游；只关一侧时另一方向的 `read()` 会一直挂着、handler 退不出去），serve 自动重连、重连时才重新 `read_quota()/read_mode()`。

**为什么必须有它**：shim 逐连接决定出口，bucket 只在建连那一刻读一次，切桶/换网都不会让老连接迁移——探针是新进程（=新连接）所以"切换成功"，用户窗口的老连接还钉在旧出口上继续 429；且本机只有一个常驻 `opencode.exe serve --service`（监听 `127.0.0.1:28894`），所有 TUI 都是它的客户端、模型请求由它发出，**关窗口不等于换连接**。

**出口地址族 `CFST_EGRESS_FAMILY`**（`auto` 默认 / `ipv4` / `ipv6`，只作用于直连）：本机同时有两条真实出口——运营商 CGNAT 的 IPv4（整池人共用）与设备独享 IPv6，额度若按出口 IP 计，钉死一族等于主动砍掉一条腿。`auto` 下每次 `[RECYCLE]` 翻转优先族（`[RECYCLE] 优先出口族 ipv6 -> ipv4`），显式 `ipv4`/`ipv6` 则不翻转。

偏好做成**两轮分组竞速**（优先族全连不上再试另一族），**不是**在 `_resolve` 里过滤——过滤会让"IPv6 整段黑洞"的网络直接不可用。

**直连地址并发竞速**：`getaddrinfo` 常把死地址排在前面，旧实现 `asyncio.open_connection` 按序试、第一个地址吃掉全部 15 秒预算 → 必然超时（见 `bugs.md` #10）。现在所有解析出的地址**并发连**（`CFST_ADDR_CONNECT_TIMEOUT` 3s/地址、`CFST_ADDR_RESOLVE_TIMEOUT` 5s），先连上者胜；同一 `(域名,IP)` 连败 2 次记 `CFST_ADDR_COOLDOWN`（600s）冷却、排序挪到最后。

**日志**：`data\shim_proxy.log`、崩溃 `data\shim_crash.log`（均 >2MB 轮转）。

- 日志走**队列 + 后台线程**，事件循环不在热路径上 `open/append/close`；热路径的 `print` 收进 `CFST_SHIM_VERBOSE=1`。
- 直连日志带 `local=<本机源地址>`，配合 `CFST_LOG_PEER_HOSTS`（默认 `opencode.ai` / `api.opencode.ai` / `models.opencode.ai`）的 `peer=<对端地址>`：`peer=` 只说明连到哪台边缘机，`local=` 才说明这次用的是哪条出口（CGNAT IPv4 / 设备 IPv6），是把某次 429 归因到具体出口的唯一判据。

**健壮性**：

| 机制 | 说明 |
|---|---|
| 单实例 | 绑定端口本身即守卫（端口被占就 `[SKIP]` 静默退出，别抛 `OSError`） |
| 事件循环延迟看门狗 | 每秒心跳，`CFST_SHIM_LAG_TIMEOUT`（默认 15s）无进展就把**所有线程栈**写进日志（`[LAG] event loop stalled, dumping all thread stacks`）再 `os._exit(3)` 让看护重启 |
| 本地健康端点 | `GET http://<CFST_SHIM_HEALTH_HOST>/`（默认 `cfst-shim-health.local`）在内存里回 `200 OK`，是看护区分"在监听"与"还能干活"的唯一判据 |
| 并发上限 | `CFST_SHIM_MAX_CONN`（默认 256，超限回 503） |
| DNS 缓存 | `CFST_DNS_CACHE_TTL`（默认 30s） |
| 连接清理 | `writer.close()` 后统一 `await wait_closed()` |
| 空闲判定 | **整条连接**双向合计空闲 `CFST_PIPE_IDLE_TIMEOUT`（默认 300s）才回收；一方 EOF 用 `write_eof()` 半关闭、另一方向继续。**不要按单方向计时**（见 `bugs.md` #13） |
| 本地代理 CONNECT 预算 | `CFST_TUNNEL_CONNECT_TIMEOUT`（3 秒，仅 proxy 路径），避免 xray 卡死时吃掉 `DOWNSTREAM_TIMEOUT`（15 秒） |

**实现坑（勿踩）**：`open_connection` 返回的是 `(reader, writer)`，写成 `(tr, pr)` 再去 `writer.write()` 必炸（踩了两次）；Python 3.12 **`readuntil(sep=...)` 已废弃**，读 CONNECT 响应要改 `readline()` 循环。

**已知边界**：首字节闸只管"回不回应"，管不了吞吐——`models.opencode.ai` 的 2.5MB 目录直连 11.2s，走隧道 19.7~60s+ 且可能中途卡死（mux 一条连接钉在一个节点上，节点慢就整条慢，TLS 流交给客户端后无法中途改直连）。大批量下载慢是已知现象，不是新 bug。

由根目录 `Start-ShimProxy.vbs` 静默启动并已挂用户启动目录。

## scripts\Start-TunnelHK.ps1

用**独立 xray 实例**跑香港双桶 + 阿里云桶，与 v2rayN 完全隔离（v2rayN 每 30 分钟重载订阅都碰不到 10818/10828/10838）。

- 读 `.env`：`CFST_TUNNEL_HK=0` 且 `CFST_TUNNEL_ALIYUN!=1` 才跳过；xray 路径 `CFST_XRAY_PATH` 优先，否则由 `CFST_V2RAYN_DB` 推 `<root>\bin\xray\xray.exe`，`XRAY_LOCATION_ASSET` 自动推导。
- **必需端口由 `xray_hk_config.json` 的 `inbounds` 推导**（配置不存在时按开关回退到 10818/10828/10838），因此只启用 aliyun 时不会去等香港端口。
- 按命令行含 `xray_hk_config.json` 杀旧实例；先 `xray run -test` 预检配置，不过就 `[FAIL]` 不杀。
- 隐藏启动后轮询等全部必需端口监听；日志 `data\tunnel_hk.log`（>1MB 轮转）。
- **`-Ensure`（2026-12-17 新增，幂等自愈）**：语义是"让运行中的实例与配置一致"——端口没监听 / 进程没了 / **配置内容哈希变了** → 重启并写回标记；否则 `[SKIP]` 零成本退出。判据只写在这一处，心跳（`Invoke-HkEnsure`）和额度守护（`Ensure-HkTunnel`）都调它，不再各自复制一份。
  - **为什么用内容哈希而不是 mtime**：Gen-Sub 每轮都会重写 `xray_hk_config.json`，但边缘 IP 集合未必变化。用 mtime 就会每次刷新都重启一次 xray——2026-12-17 08:16:34 就因此白重启了一次，代价直接体现在 `mux_health.log round=70 newconn=36`。哈希记在 `data\.xray_hk_config.applied`，**只在 `[DONE]` 之后写**（启动失败绝不能把未生效的配置认领成已加载）；没有标记且实例比配置新时走 `[ADOPT]` 认领而非重启；算不出哈希时不重启（判据不明就不动进程）。
  - 开机宽限（2026-12-17）：发现端口没监听时先等 5 秒复查，并**重新取一次进程列表**。因为登录时 `Start-TunnelHK.vbs` 也在拉同一个实例，实测抢出两个 xray（pid 20780/20892），抢不到端口那个报 `[FAIL] 30s 内未就绪`、调用方收到退出码 1。
  - 一个真实坑：`BitConverter::ToString(...)` 少写类型括号会被 PowerShell 当命令名，抛 `CommandNotFoundException` 又被外层 `catch` 吞成"配置不可用"→ 每次都误重启。哈希函数的异常要分开验证，别用一个大 catch 兜住。
- **`-Restart` 仍是强制重启**（人工/脚本明确要求时用），`-Check` 只报告，`-Stop` 停实例。

**关键坑**：不要给 `Start-Process` 加 `-RedirectStandardOutput/-Error`——PS 5.1 会以"继承父进程 stdout 管道句柄"的方式启动子进程，长驻的 xray 会把调用方（心跳/Watch-Quota）的管道一直吊住，表现为脚本不返回。实测重启耗时约 5 秒。

由根目录 `Start-TunnelHK.vbs` 静默启动，已挂用户启动目录。

## scripts\Watch-Quota.ps1

opencode 免费额度耗尽时自动换源 IP。

- 单实例互斥量 `Local\CFST-QuotaWatch`。
- 启动时把读取偏移置到 opencode 日志末尾（历史错误不误触发），每 `CFST_QUOTA_WATCH_INTERVAL`（默认 30s）增量匹配 `Free usage limit reached` / `AI.Error.QuotaExceeded`。
- **只在 `data\proxy_mode` 非 `direct` 时切桶**：`proxy`（校园，全量隧道）与 `quota`（热点，仅额度主机走隧道）都要守住额度切换；只有明确 `direct`（全直连）才跳过。额度错误分支末尾统一调 `Invoke-ShimRecycle`（`data\shim_recycle` 序号 +1，10 分钟内最多 3 次，时间戳记 `data\shim_recycle.hist`）——即使当前是 `direct` 也会回收连接（直连出口是共享 CGNAT IPv4 / 设备 IPv6，shim 在回收时翻转优先族）。人工 `-SwitchBucket` 调 `Invoke-ShimRecycle -Force` 跳过该频控（仍递增序号并写历史），确保连续排障切桶时旧连接也会被回收。
- 轮换顺序按 `egress_pool.json` 的 priority：`us → hk-a → hk-b → aliyun → us`（池不可用时按 `.env` 开关回退推导）；切本地 xray 桶前调 `Ensure-HkTunnel $next`，内部走 `Start-TunnelHK.ps1 -Ensure`（幂等，只在端口/进程/配置内容哈希漂移时重载；原先每次 `-Restart` 会把会话推倒重来，3 秒后的探针撞上冷启动的 `[FIRSTBYTE]` 超时，把好桶误判成"仍然耗尽"）。

- **出口身份闸门 `Test-BucketIdentity`（2026-12-24）**：`us` 必须满足"内核 `binConfigs\config.json` 的 remarks=`CFST-AUTO-mux` 且节点是 IPv4"才算身份明确（xray 桶的配置由 Gen-Sub 自己生成，身份天然明确）。身份不明的桶**不作为切换目标、也不作为回滚目标**；只有所有候选都不明时才带 `[WARN]` 放行（绝不"无处可切"静默停摆）。为什么：10808 是"v2rayN 当前内核"的别名，那天它跑了 6.5 小时的别的配置，429 却按桶名把 `us` 锁了 16h。
- 切换 = 写 `data\quota_active` 一行，等约 3 秒让 shim/心跳跟上，然后发一条 `opencode run --standalone -m $CFST_QUOTA_MODEL OK` 探针自证。
- **探针成功判据 = stdout 有模型回复且无额度错误**（PS 5.1 用 `Start-Process` 启 `.cmd` shim 时 `ExitCode` 常为 `$null`，不能依赖退出码）。失败自动回滚上一个桶并冷却 600s（`[ABORT]`）。
- 启动器解析 `Resolve-OpenCodeLauncher`（PATH 里是 `opencode.cmd` / `opencode.ps1`，没有 `opencode.exe`；可用 `CFST_OPENCODE_EXE` 覆盖）。
- `CFST_QUOTA_MODEL` 必须是**模型 ID**，不是显示名：`opencode/deepseek-v4.1-flash-free`（显示名 `DeepSeek V4.1 Flash 1214 Free` 里的 "1214" 是一次性名称，ID 未变）。

### 归因（三样硬证据）

原先 `Test-HealthTracking` 有硬 `[SKIP]`，但心跳一因切网抖动停在 `paused` 它就拦住切桶，于是"额度错误 → 只回收不切桶 → 继续 429"死循环。现已降级成 `[WARN]`，改为看三样硬证据：

| 证据 | 作用 |
|---|---|
| `Test-PortListening` | 目标桶隧道口必须在监听。**唯一否决条件** |
| `Get-BucketEgress` | curl 走那个口问 cloudflare trace 拿出口 IP（重试 2 次），拿不到只 `[WARN]` 不否决 |
| `Get-ShimPathSince` | 探针期间 shim 日志里 `bucket=<目标桶>` 有几条 `[proxy]`、几条 direct |

**不可归因的失败不进 `$failedBuckets`**，只回滚 + 短冷却，避免把好桶永久拉黑。

**轮换的四条约束（2026-12-16 加，2026-12-17 补池与台账）**：

| 约束 | 做法 | 原因 |
|---|---|---|
| **成员来自池** | 优先读 `data\egress_pool.json`（按 `priority` 取 `id/port/owner`）；池缺失、或 `generation` 比 `CFST_POOL_STALE_SEC`（默认 21600s = 2 个刷新周期）还旧 → 退回 `.env` 推导 | 订阅流水线停了时绝不能拿作废的成员清单当真；但也不能因为池缺失就罢工 |
| **永不切到自己** | `Get-NextBucket` 遇到 `$cand -eq $Current` 直接跳过 | 实测日志 `[TRIGGER] 额度耗尽：hk-a -> hk-a`：出口没变却照样回收连接 + 做探针，白烧约 30 次握手，还把 `lastSwitchAt` 刷掉 |
| **失败知识持久化** | `data\egress_ledger`（见下）取代只存内存的 `$failedBuckets`；`CFST_QUOTA_SKIP_BUCKETS` 降级为临时人工 override（默认留空） | 2026-12-16 守护一重启就忘掉 `us` 已耗尽，又白试一轮 |
| **无候选就不回收** | `if (-not $next)` 分支不再调 `Invoke-ShimRecycle`，只清失败记录 + 长冷却 | 回收的意义是"让老连接离开旧出口"；出口没变时重连纯属浪费（且会立刻撞下一次 `[FIRSTBYTE]`） |

**防死锁（三阶段）**：`Get-NextBucket` pass 1 跳过台账未过期 + 身份不明的候选；若候选只是被台账挡住，pass 2 **忽略台账**但仍守身份闸门重试并打 `[WARN] 候选桶都在台账里，忽略台账重试`（2026-12-25 前 pass 2 与 pass 1 条件相同，导致直接落到 pass 3 放行未知身份 `us`）；只有 pass 3 才允许身份不明的桶并打 `[WARN]`。台账的 `until` 只是估计值（没有官方重置时刻可读），估错时绝不能让守护静默停摆。`Get-AbortCooldown` 只把真正可当候选的桶算作"未试过"（排除跳过名单、本轮失败、台账未过期、身份不明），否则会一直按 30s 短冷却空转。

### 出口台账 data\egress_ledger（2026-12-17 新增，本脚本拥有写入权）

```
E|member|kind|until_epoch|step|marked_at|reason     kind = quota（额度耗尽）| route（链路不可达）
R|member|epoch                                      复探恢复样本（每成员最多留 5 条）
```

- **为什么必须分两类**：2026-12-16 的误判根因就是把"隧道断了"记成"该桶没额度"。实测校园网直连腿**能到达网关**（`curl -4 https://opencode.ai/` = 200/2.05s），所以额度文案只证明"那个出口没额度"，与隧道无关（见 `bugs.md` #18）。
- **写入门槛**：`quota` 只在探针**确实经该桶隧道出去仍报额度错误**（`Get-ShimPathSince` 里该桶有 `[proxy]` 记录）时才记。不可归因的失败**既不记 quota 也不记 route**——隧道口在听、只是没走成隧道，多是 shim 侧瞬时判定，记了等于把好桶锁住。
- **成功切换也要记旧桶**（`Set-PrevBucketQuotaLedger`，2026-12-17 补）：`$probe.Ok` 时除了清掉目标桶的旧记录，还要把刚报 429 的 `$prev` 记成 `quota`（同样 8h→4h→2h→1h→45m）。此前成功分支只清不记，旧桶在台账里是"健康"的，换桶还会再轮到它（实测 20:07 hk-a 切 hk-b 后 ledger 为空）。门槛：窗口内 `tunnel > 0` 才记；纯直连已被预检拦去记直连腿，`tunnel=0 且 direct=0` 属不可归因、不记。已有记录时保留 `step`（阶梯不退回 0）。
- **成员可以不是桶**：`direct-v4` / `direct-v6`（直连腿）也用同一张台账。额度错误分支先做**归因预检**：`Get-ShimPathSince` 窗口内若"经隧道 0 条 / 走直连 N 条"，说明这条 429 来自直连出口（实测校园网直连腿能到网关，`curl -4 https://opencode.ai/` = 200/2.05s），于是把日志里的 `member=direct-vX` 记成 `quota` 台账、**不动隧道桶**，并回收连接让 shim 重读台账（之后 shim 会 `[NO-EGRESS]` 而不是继续伪装成额度错误）。

- **记额度台账只有一个入口 `Set-QuotaLedger`**（2026-12-24）：① 先过身份闸门，不明就只记 `route`（30min）而不是 8h 阶梯；② `-DirectLeg` 一律 `route` 短冷却 —— 直连是 CGNAT/热点出口，重连就换 IP，锁 8h 只会把兜底路锁死（当天 19:20 那条 `direct-v4` 就是热点期的错误在 `proxy_mode` 还没跟上时记的）；③ 能拿到出口 IP 就写进 `reason`，并把**共用同一出口 IP 的其它桶**一并标记（额度按 IP 计，桶名只是别名，省一次白跑的切换）。
- **归因按最终出口分类**（2026-12-17 修，别改回去）：`[FIRSTBYTE-DIRECT]` / `[FIRSTBYTE]…直连重试` 是"隧道改道直连"，要从 `[proxy]` 计数里扣；`[gate->direct]` / `[break->direct]` / `[direct]` 是"本来就没走隧道"，**不能重复扣**；`[NO-EGRESS]` 单独记 `refused`。返回值含 `tunnel / direct / refused / members`。
- **直连腿的复探只验可达性**：`proxy_mode=proxy` 时 shim 不会把请求交给直连，发模型请求根本测不到那条腿，所以 `curl -4/-6 --noproxy '*'` 通了就撤销记录，额度状态由下一次真实错误重新学习（最多多误伤一次请求）。`quota` 与 `route` 两类 `direct-v*` 记录共用 `Invoke-DirectLegRecheck`；`Invoke-DueRouteRecheck` 对 `direct-v*` 先走可达性检查，不会拿 0 端口去 `Ensure-HkTunnel`。
- **反向信号**：读 `data\tunnel_fail`（shim 写；`CFST_TUNNEL_FAIL_WINDOW_SEC=180` 内达 `CFST_TUNNEL_FAIL_TRIGGER=3` 次）→ **先自愈再判定**：`Start-TunnelHK -Ensure` 重载后复测，通了打 `[HEAL]` 不记台账，仍不通才记 `route`（`CFST_ROUTE_RETRY_MIN=30` 分钟）。`us` 不在这里重载 v2rayN（归提权任务 `CFST-Reload-Core`，两边同时重启只会互相打断 mux 会话）。

- **隧道判死会直接换桶**（2026-12-24，`Invoke-SwitchAfterDeadTunnel`）：`[HEAL]` 重载后仍不可达 → 立刻换到下一个"身份明确 + 端口在监听 + 出口 IP 问得出来"的桶（`[SWITCH-ROUTE]`，两次之间至少隔 300s）。**不发额度探针** —— 这是链路问题，不该烧模型请求。为什么：原先只写 `route` 台账不换桶，`us` 从 12:51 起三次被判隧道不可达，6 小时没有任何自救动作。2026-12-25 起：当前桶已有未过期 route 记录时跳过重复 Ensure，但仍按节流调用 `Invoke-SwitchAfterDeadTunnel`（否则只能干等复探）。
- **热点偏好桶（2026-12-25，仅模式边沿触发）**：`CFST_HOTSPOT_PREFER_BUCKET` 默认 `aliyun`（显式留空禁用）。守护启动时记录 `data\proxy_mode`，主循环只在真实边沿动作：进入 `quota` 时对齐到偏好桶（须不在跳过名单、台账未挡、身份 OK、端口监听、出口可达）；`quota -> proxy` 且当前仍停在偏好桶上时，让位给顺序更靠前且 `Get-BucketEgress` 非空的可用桶。模式稳定时不重复触发，因此校园手动切到 `aliyun` 或热点手动切到 `hk-b` 不会被守护拉回；读不到/非法模式不推进基线，避免制造假边沿。`-Status` 会打印热点偏好。
- **共用出口只查缓存**：`Set-QuotaLedger` 连带标记共用出口的 peer 时只读池快照/本进程已探缓存，不再同步 curl，避免一次记账拖死主循环。
- **退避阶梯**：`CFST_QUOTA_LADDER_HOURS`（默认 `8,4,2,1`）→ 走完落到 `CFST_QUOTA_PROBE_FLOOR_MIN`（默认 45 分钟）。形状照着"每天重置一次 + 约 08:00 开始用、20:30 后不用"设计：20:00 判耗尽 → 探测点落在 04:00（在睡，顺延）→ 08:00 → 10:00 → 11:00 → 之后每 45 分钟。
- **学重置时刻**：日志里没有可用字段（30MB 日志中 `retryAfterMs` / `reset at` 全 0 命中，端点也没有 `x-ratelimit-*` 头），所以每次 quota 复探成功存一个 `R` 样本；攒够 2 个即用中位数小时做锚点，下次直接睡到"锚点前 20 分钟"（最少等 45 分钟）；阶梯走得够久仍未恢复说明锚点过期，自动弃用回阶梯。
- **两类复探两种成本**：`quota` 花 1 次真实模型请求（并临时把 `quota_active` 切到该成员，否则探针根本不走它、测不出额度）；`route` 只查端口 + cloudflare trace，**零额度成本**。每 tick 最多处理一个到期成员，唤醒后不连环探测。
- 隧道口没监听时**先 `Ensure` 再判死**（`[HEAL]`），避免"一分钟能修好的事被锁 30 分钟"。
- `-Status` 与 `[START]` 都会打印：池来源与 `generation`、成员端口/owner、阶梯、台账条目与剩余时间、重置锚点、`tunnel_fail` 阈值。

- 人工开关（都不抢守护的单实例）：`-Status` 逐桶打印**身份判定**与池内实测出口；`-SwitchBucket <桶>` 人工切桶（先 Ensure、验端口、问出口 IP，再发回收序号）；`-Clear <成员|all>` 清台账，**只有真清掉记录才发回收**（否则等于白打断用户正在跑的回答）。台账文件按 mtime 每轮 `Sync-Ledger` 重读，所以人工改文件不会被下次整文件写回吞掉。

**`CFST_QUOTA_MODEL` 必须是模型 ID，不是显示名**：`opencode/deepseek-v4.1-flash-free`。模型列表页上的名字带日期后缀（如 `DeepSeek V4.1 Flash 1214 Free`），填显示名会让探针永远失败、把**好桶**误判成"仍然耗尽"。改这一项后必须重启额度守护（它只在启动时读一次）。

典型日志链：

```
[TRIGGER] us -> hk-a
[EGRESS] 桶 hk-a 出口 = <masked>（隧道口 10818）
[INFO] ... 已在监听，不重启
[SWITCH]
[PATH] 探针期间 bucket=hk-a 经隧道 3 条 / 走直连 0 条
[ABORT]    （额度确实耗尽时）
[RECYCLE] 序号 -> N
```

`-Status` 打印当前桶的出口 IP 与隧道口。日志 `data\quota_watch.log`。由根目录 `Start-QuotaWatch.vbs` 静默启动并已挂启动目录；`CFST_QUOTA_WATCH=0` 关闭。

## 本地 HTTP 守护（Start-Server.vbs）

`Start-Server.vbs` 静默运行 `cmd /c cd /d <根目录>\data && python -m http.server $CFST_HTTP_PORT --bind 127.0.0.1`（端口默认 22222，**只绑回环**避免订阅明文凭据泄露到局域网），v2rayN 订阅 `http://127.0.0.1:22222/v2rayN_sub.txt`。VBS 用自身所在目录推导根目录，禁止写死绝对路径。



