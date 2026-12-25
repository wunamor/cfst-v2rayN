# CFST - Cloudflare 优选 IP 自动化订阅系统

完全本地化、免干预的 Cloudflare 优选 IP 自动化流程，为 v2rayN 提供持续更新的本地订阅。

```
拉取远程 CIDR → 黑名单过滤 + TCP Ping 测速 → 组装明文 vmess 订阅 → 本地 HTTP 服务供 v2rayN 定时拉取
```

## 目录结构

```
CFST/
├── Main.ps1            # 主控脚本（唯一入口，串行调度三个子模块）
├── Start-Server.vbs    # 静默启动本地 HTTP 订阅服务
├── Start-KeepAlive.vbs # 静默启动 mux 心跳保活守护
├── Start-ProxyWatch.vbs # 静默启动 opencode 代理自动切换守护
├── Start-ShimProxy.vbs # 静默启动本地代理转发器（HTTPS_PROXY 永久指向它）
├── Start-TunnelHK.vbs  # 静默启动额度桶隧道（独立 xray 实例，mixed 10818/10828/10838）
├── Start-QuotaWatch.vbs # 静默启动额度守护（opencode 额度耗尽自动切源 IP）
├── Reload-Core.vbs     # 由计划任务 CFST-Reload-Core（提权）调用的内核重载入口
├── CFST-Menu.cmd       # 双击交互式快捷菜单（切出口 / 模式 / 状态 / 台账 / 日志）
├── cfst.exe            # CloudflareSpeedTest（第三方，需自行下载，不入库）
├── .env                # 私密配置（不入库，见下方"配置"）
├── .env.example        # 配置模板
├── AGENTS.md           # agent 入口：项目目标 + 模块索引 + 铁律
├── README.md           # 本文件
├── docs/
│   ├── modules.md      # 各模块职责、参数、实现坑
│   ├── bugs.md         # 20 条历史 Bug（现象/根因/修法/教训）
│   └── conventions.md  # 工程约定、校园网 DPI 对抗实测、编码与任务约束
├── scripts/
│   ├── Fetch-IP.ps1    # 拉取 CIDR 原始列表 → data\ip.txt
│   ├── Ping-IP.ps1     # 黑名单过滤 + TCP Ping 测速，按延迟取 Top N → data\surviving_ips.txt
│   ├── Gen-Sub.ps1     # 生成明文 vmess 订阅 → data\v2rayN_sub.txt（另出整包 mux 订阅 → data\v2rayN_mux.txt；香港双桶 + 阿里云桶 → data\xray_hk_config.json）
│   ├── Check-Node-Life.ps1  # 存活台账（纯 TCP，看不见软封锁）
│   ├── Keep-Mux-Alive.ps1   # mux 心跳保活（仅 proxy 模式）：只保活当前额度桶，并发按出口边数封顶
│   ├── Reload-Core.ps1      # 订阅更新后内核没换 IP 时，重启 v2rayN 让新配置真正生效
│   ├── Install-ReloadTask.ps1 # 一次性注册提权任务 CFST-Reload-Core（需管理员）
│   ├── Start-TunnelHK.ps1   # 启动/重启额度桶的独立 xray 实例（hk-a/hk-b/aliyun，含配置自检与端口校验）
│   ├── Watch-Quota.ps1      # 额度守护：读 opencode 日志，额度耗尽自动切下一个源 IP 并探针自证；热点偏好桶对齐
│   ├── Proxy-Shim.py        # 本地 HTTP 代理：按 data\proxy_mode 逐条决定 直连 / 转隧道 / 仅额度主机走隧道；按 data\quota_active 选桶
│   ├── Set-OpencodeProxy.ps1 # 切换 opencode 直连/隧道（只写 proxy_mode 一行，不改环境变量）；Lock/Unlock 支持 TTL
│   └── Watch-OpencodeProxy.ps1 # 常驻守护：网络一变就重新判断 + 每轮功能探针 shim + 锁到期自动解除
├── data/               # 运行产物（不入库）
├── archive/            # 备份与历史报告（不入库）
└── temp/               # 临时文件（不入库）
```

## 依赖

- Windows + PowerShell 5.1 及以上（`.ps1` 源文件必须保存为**带 BOM 的 UTF-8**，否则中文乱码）
- [Python 3](https://www.python.org/)（仅本地 HTTP 守护需要）
- [XIU2/CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest/releases)：下载 `cfst.exe` 放到项目根目录
- [v2rayN](https://github.com/2dust/v2rayN)

## 配置（环境变量）

所有私密信息一律通过环境变量注入，**禁止硬编码进脚本**。本地开发时复制模板：

```powershell
Copy-Item .env.example .env
# 编辑 .env 填入真实值；.env 已被 .gitignore 排除，不会入库
```

| 环境变量 | 说明 | 示例 |
| --- | --- | --- |
| `CFST_VMESS_UUID` | VMess 用户 ID（**私密**） | `xxxxxxxx-xxxx-...` |
| `CFST_VMESS_HOST` | 伪装域名（SNI / Host，**私密**） | `node.example.com` |
| `CFST_CIDR_URL` | CIDR 网段源地址 | `https://.../CF-CIDR.txt` |
| `CFST_HTTP_PORT` | 本地订阅服务端口（默认 22222） | `22222` |
| `CFST_VMESS_PATH` | VMess WebSocket 路径，须与源站一致（默认 `/`） | `/rs233` |
| `CFST_TOXIC_PREFIXES` | 毒瘤网段黑名单：逗号分隔 IP 前缀数组，**Ping 阶段**过滤（改完即时对缓存生效，无需重新拉取） | `162.159,162.158,108.162,172.66` |
| `CFST_SKIP_CLEAN` | `1` 跳过毒瘤网段过滤（试水用；TCP Ping 无法识别 WARP 死段，慎用） | `0` |
| `CFST_RAW_LINKS` | 手动维护的节点原始链接（`vmess://`、`vless://` 等，`;` 分隔多条），原样合入订阅；协议头校验，内容透传 | `vless://...` |
| `CFST_LOCAL_HTTP_PORT` | mux 配置里额外的 **HTTP 代理入口**端口（0=关闭）。注意：实测 v2rayN 对 `ConfigType=Custom` 会按自己的规则重写 `inbounds`，这个 10809 并不在监听——要 HTTP 代理口请用 10808（mixed，同端口同时说 SOCKS 和 HTTP） | `10809` |
| `CFST_PROXY_SHIM_PORT` | `Proxy-Shim.py` 的监听端口，也就是 `HTTPS_PROXY` **永久指向**的端口。别贴着 xray 的端口段（实测它占 10808/10810/10812 且会随 inbound 数量漂移） | `10815` |
| `CFST_TUNNEL_PORT` | shim 在 `proxy` 模式下转发到的隧道入口（v2rayN 的 mixed 口） | `10808` |
| `CFST_TUNNEL_HEALTH_MIN_RATE` | **新建连接门控**：隧道成功率低于此值时，shim 直接把连接送直连（这是**恢复**阈值） | `0.8` |
| `CFST_TUNNEL_HEALTH_BAD_RATE` / `CFST_TUNNEL_HEALTH_BAD_STREAK` | **降级侧迟滞**（2026-12-24）：成功率 <= 此值、且连续这么多份**不同**快照，才把桶判坏。单阈值会在噪声带里来回抖，每次抖动都可能让直连腿吃 429 并被记进台账（`docs/bugs.md` #22） | `0.6` / `2` |
| `CFST_TUNNEL_HEALTH_MAX_AGE` | 健康快照超过这么多秒没刷新就当作"没在测"（2026-12-11 起闸门 fail-closed，见下一行） | `60` |
| `CFST_HEALTH_MAX_AGE_MIN` | **闸门判"未知"的分钟数**：快照缺失 / 桶名与 `quota_active` 不符 / `paused` / 超过这么多分钟没更新 → 直接走直连，并在后台做一次真实探测。旧的 fail-open 让"心跳整天没测 hk-a"变成"每个新连接先等 8 秒" | `10` |
| `CFST_TUNNEL_FIRSTBYTE_TIMEOUT` | **首字节兜底**：CONNECT 通了但这么多秒内上游一个字节都不回，就断开改直连并重放首包（只对 443 的 CONNECT 生效）。2026-12-11 从 8 收紧到 2 | `2` |
| `CFST_TUNNEL_CONNECT_TIMEOUT` | **本地代理 CONNECT 预算**（秒）：xray 卡死时别让它吃掉 `DOWNSTREAM_TIMEOUT` 的 15 秒 | `3` |
| `CFST_TUNNEL_BREAK_AFTER` | **桶级熔断**：同一桶连续这么多次首字节超时就熔断它（只有首字节超时计数，成功清零） | `3` |
| `CFST_TUNNEL_BREAK_SECONDS` | 熔断冷却秒数；结束后只放 1 条连接做半开探测。**桶级、不全局**——校园网直连部分 Cloudflare 站点会黑洞（历史 Bug #9） | `300` |
| `CFST_ADDR_CONNECT_TIMEOUT` | **直连地址并发竞速**：每个解析出的地址单独超时（CF 域名常返回多个 A/AAAA，其中一个是黑洞；旧实现按 DNS 顺序试，第一个死地址就吃掉全部 15 秒） | `3.0` |
| `CFST_ADDR_RESOLVE_TIMEOUT` | 域名解析超时（秒），避免 DNS 卡住拖死整条连接 | `5.0` |
| `CFST_ADDR_COOLDOWN` | 坏地址记忆期（秒）：同一 `(域名, IP)` 连败 2 次后，这段时间内排到最后再试 | `600` |
| `CFST_PIPE_IDLE_TIMEOUT` | **整条连接**（两个方向合计）空闲多少秒才回收。**不要用单方向超时**：流式回答生成期"客户端→上游"零字节，按方向计时会在约 60 秒处掐断长回答（见历史 Bug #13）。只影响真正死掉的连接（会打 `[IDLE]`） | `300` |
| `CFST_SHIM_HEALTH_REAP` | **健康快照明确全失败时回收僵死连接**：连续 `CFST_SHIM_HEALTH_REAP_STREAK`（2）份新快照满足 `ok/total <= CFST_SHIM_HEALTH_REAP_MAX_RATE`（默认 0.0 = 仅 `ok=0/30`）时，只断开经该桶、`CFST_QUOTA_HOSTS`（opencode）、早于快照写入、且**双向静默 ≥ `CFST_SHIM_HEALTH_REAP_IDLE`（60s）**的隧道连接并记 `[HEALTH-CUT]`；活跃流式回答、直连/普通主机/good/unknown/paused 不动，300s 空闲语义不变 | `1` |
| `CFST_SHIM_HEALTH_REAP_POLL` | 健康快照巡检间隔（秒） | `5` |
| `CFST_SHIM_HEALTH_REAP_MAX_RATE` | 回收判坏阈值（成功率 ≤ 该值才算坏，默认 `0.0` = 仅 `ok=0/30` 全失败；新建连接门控仍是 0.8） | `0.0` |
| `CFST_SHIM_HEALTH_REAP_STREAK` | 连续多少份**新的**坏快照才触发回收（非坏/过期快照清零） | `2` |
| `CFST_SHIM_HEALTH_REAP_IDLE` | 连接双向静默多少秒才允许被回收（低于此值的活跃流永远不切） | `60` |
| `CFST_SHIM_HEALTH_REAP_GAP` | 同一桶两次回收的最小间隔秒数 | `120` |
| `CFST_OPENCODE_CAMPUS_SSID` | 校园网 SSID 名单（逗号分隔、忽略大小写）。**命中就写 `proxy`，其余写 `CFST_HOTSPOT_MODE` 指定的模式**——判据是网络身份，不是连通性。**同时决定心跳跑不跑**：只有 `proxy` 时 `Keep-Mux-Alive` 才跑；热点 `quota`/`direct` 都自动暂停（热点没必要保活整条隧道）。用别的 SSID 上校园网时记得加进来，否则心跳会误停 | `ZJPU-WLAN` |
| `CFST_HOTSPOT_MODE` | 非校园网（热点/有线等）默认写入的 `proxy_mode`：`quota` = 仅额度主机（opencode.ai 及子域）走隧道、其余直连；`direct` = 全直连（旧行为）；`proxy` = 全走隧道 | `quota` |
| `CFST_HOTSPOT_PREFER_BUCKET` | 仅在模式边沿触发：进入 `proxy_mode=quota` 时对齐到该额度桶（须身份 OK、未入台账、端口监听、出口可达）；`quota -> proxy` 且仍停在偏好桶上时让位给顺序更靠前且出口可达的桶。模式稳定时不重复触发，不会把人工切桶拉回。显式留空 = 禁用偏好 | `aliyun` |
| `CFST_PROXY_WATCH` | `1` 启用常驻守护（`Start-ProxyWatch.vbs`，已挂启动目录），`0` 关闭 | `1` |
| `CFST_PROXY_WATCH_INTERVAL` | 守护轮询间隔（秒）：网络名一变就重新判断；另外每轮体检 shim 端口，挂了自动捞回 | `10` |
| `CFST_PROXY_WATCH_RESTART` | `1` 允许在**首次把 `HTTPS_PROXY` 迁到 shim 端口**时自动 `opencode service restart`（会中断当时的会话）。之后正常切网不再需要重启，这个开关基本不会再触发 | `1` |
| `CFST_KEEPALIVE` | `1` 启用 mux 心跳保活（默认），`0` 关闭 | `1` |
| `CFST_KEEPALIVE_INTERVAL` | 轮间空档（秒）= 一轮跑完后再等多久。一轮实测 1.5~5 秒，所以这里不是周期；**必须小于 mux 会话空闲窗口（实测约 9 秒）** | `3` |
| `CFST_KEEPALIVE_CONCURRENCY` | 每轮并发请求数上限 = 要保活的 mux 会话数，**必须等于节点数**（少了热点集合会随轮次漂移，等于没保活）。2026-12-25 起按出口边数封顶：`min(此值, max(2, edge_count))`（`edge_count` 读 `egress_pool.json`，读不到退回节点 IP 数），单出口 `aliyun` 只跑 2 路，校园 `us`/`hk-a`/`hk-b` 仍 30 路 | `30` |
| `CFST_KEEPALIVE_MAXTIME` | 单请求超时（秒）。冷启动一轮要 15 秒上下，给小了会把好轮判成坏轮 | `25` |
| `CFST_KEEPALIVE_TARGET` | 心跳目标域名，必须走均衡器（catch-all），不能是自己的源站域名 | `cp.cloudflare.com` |
| `CFST_HK_HOST` | 香港额度桶的源站域名（须与源站 nginx `server_name`、sing-box 的 WS 入口一致） | `hk.example.com` |
| `CFST_HK_PATH_A` / `CFST_HK_PATH_B` | 同一域名下的两条 WS path（等价凭据，随机 16 位十六进制）；各自对应源站一个 IPv4 | `/ws/<随机值>` |
| `CFST_TUNNEL_PORT_HK_A` / `CFST_TUNNEL_PORT_HK_B` | 本地香港 xray 实例的两个 mixed 入口（hk-a / hk-b） | `10818` / `10828` |
| `CFST_TUNNEL_HK` | `1` 启用香港额度桶隧道（`Start-TunnelHK.vbs` 拉起），`0` 不启用 | `1` |
| `CFST_ALIYUN_UUID` | 阿里云额度桶的 VLESS UUID（须与源站 sing-box 一致；留空回退 `CFST_VMESS_UUID`） | `<uuid>` |
| `CFST_ALIYUN_HOST` | 阿里云额度桶的源站域名（须与源站 nginx `server_name` 一致） | `aliyun.example.com` |
| `CFST_ALIYUN_ADDR` | 阿里云主机公网 IP（本地 xray 直连地址） | `203.0.113.10` |
| `CFST_ALIYUN_PATH` | 阿里云额度桶的 WS path（等价凭据，随机值） | `/ws/<随机值>` |
| `CFST_TUNNEL_PORT_ALIYUN` | 本地 xray 的 aliyun mixed 入口 | `10838` |
| `CFST_TUNNEL_ALIYUN` | `1` 启用阿里云额度桶；`0` 不启用。与 `CFST_TUNNEL_HK` 相互独立 | `0` |
| `CFST_QUOTA_WATCH` | `1` 启用额度守护（`Start-QuotaWatch.vbs`），`0` 关闭自动切桶（仍可手动写 `data\quota_active`） | `1` |
| `CFST_QUOTA_WATCH_INTERVAL` | 额度守护轮询 opencode 日志的间隔（秒），只读尾部增量 | `30` |
| `CFST_QUOTA_PROBE_TIMEOUT` | 切桶后探针超时（秒）：探针 = 一条真实的最小模型请求，失败自动回滚 | `120` |
| `CFST_QUOTA_MODEL` | 探针使用的免费模型 | `opencode/deepseek-v4.1-flash-free` |
| `CFST_OPENCODE_EXE` | （可选）opencode 启动器路径；留空自动从 PATH 找 `opencode.cmd` | `D:\...\opencode.cmd` |
| `CFST_XRAY_PATH` / `CFST_XRAY_ASSET` | （可选）额度桶隧道用的 `xray.exe` 与 geo 资源目录；留空从 `CFST_V2RAYN_DB` 推导 | `D:\...\bin\xray\xray.exe` |

### 安全注意

- `CFST_RAW_LINKS`、`CFST_VMESS_UUID` 等链接/ID 即节点凭据：**只允许存在于 `.env`**（已被 gitignore），任何脚本、README、日志、截图都不得出现完整值；`Gen-Sub.ps1` 的控制台输出已做脱敏（仅显示协议/服务器/别名）。
- 订阅文件 `data\v2rayN_sub.txt` 是含凭据的明文，`data/` 整个目录不入库。
- `Start-Server.vbs` 的 HTTP 服务**强制 `--bind 127.0.0.1`**：订阅明文仅本机 v2rayN 可拉取，局域网其他设备/访客无法获取凭据。确有需要让手机等设备订阅时，自行评估风险再改绑定。

读取优先级：系统/用户环境变量 > `Main.ps1` 启动时自动载入的根目录 `.env`。缺关键变量时脚本会 `[FAIL]` 退出并提示，不会静默使用假值。

## 使用

### 1. 生成订阅

```powershell
powershell -ExecutionPolicy Bypass -File .\Main.ps1
```

全程无人值守（cfst.exe 结尾的"按回车"已通过 stdin 管道自动跳过），默认按延迟保留并导入前 30 个 IP，数量可在 `Main.ps1` 顶部 `$Count` 修改。

### 2. 启动本地订阅服务

双击 `Start-Server.vbs`（静默后台，无窗口）。HTTP 根即 `data\` 目录。

### 3. 启动 mux 心跳保活

双击根目录 `Start-KeepAlive.vbs` 即可（静默后台，无窗口）；也可以把它放进「启动」文件夹做到开机自启——本机已经放了一份 `Start-KeepAlive.vbs.lnk`。

它背靠背经本地 socks 打 30 个并发请求（一轮 1.5~5 秒，跑完睡 3 秒再来），把 `CFST-AUTO-mux` 那 30 条 mux 会话一直吊住——这样每个 CF IP 在整个周期里只握 1 次手。只在你使用 `CFST-AUTO-mux` 整包订阅时才有意义（用 `CFST-LB` 链接订阅时开着也无害，只是白耗流量）。健康数据写 `data\mux_health.log`，其中 **`newconn` 就是 TLS 握手次数**，稳态必须是 0（详见「校园网 DPI 对抗」）。

### 4. v2rayN 订阅

订阅地址：`http://127.0.0.1:22222/v2rayN_sub.txt`，在 v2rayN 中启用**定时更新订阅**即可获得持续优选。

订阅内容默认 = 30 个 `vmess://` 节点（别名形如 `CF-1021-1107-104.26.14.72`）+ 1 行 `v2rayn://policygroup/...`（策略组定义）。

另有一份**整包 mux 订阅** `http://127.0.0.1:22222/v2rayN_mux.txt`（`CFST_MUX_SUB=1` 时生成）：内容是**一份完整的 Xray 配置**，v2rayN 会整份导入成 `ConfigType=Custom` 的配置（名为 `CFST-AUTO-mux`），30 个 outbound 全部开 mux + `roundRobin` 均衡器。它在"减少每个 IP 的 TLS 握手次数"上比链接订阅更彻底，两条订阅可以随时切换，详见「校园网 DPI 对抗」。

v2rayN 更新订阅时会**自动**建出名为 `CFST-LB` 的策略组（已在本机 7.25.6 实测：会把 `SubChildItems=self` 解析成本订阅 id，按 `Filter=^CF-` 收入本轮 30 个节点，类型 `负载均衡`/RoundRobin）。你只需要在服务器列表里**选中这个 `CFST-LB` 组**当当前节点，之后每轮换血自动跟着走。

- 别选单个 CF 节点、也别把组改成"故障转移"——那等于所有浏览器流量压在一个 IP 上，几分钟必死（原因见「校园网 DPI 对抗」）
- 也别用右键"生成组服务器"：它默认 **LeastPing（最稳定）**，会每 3 分钟把组内全部节点探测一遍，正是最典型的批量握手特征
- 若某次 v2rayN 升级后这个组不再自动出现（上游 master 已删掉 `policygroup` 解析分支），手动建一次即可：右键 → 添加策略组 → 子项=本订阅 / 过滤 `^CF-` / 类型=负载均衡

### 5.（可选）定时自动重新测速

本机实况：由 `\my_task\本地cfst自动执行` 负责（登录后延迟 1 小时首跑，之后每 6 小时一轮；`LogonType=Password`，跑在无桌面会话里，**不会弹窗**）。注意它带 `DisallowStartIfOnBatteries`，电池供电时不跑。

如果要重新建任务，**不要**用下面这种写法（会弹黑窗，且开机补跑错过的轮次）：

```powershell
# ✗ 错误：交互身份下控制台窗口先于 -WindowStyle 创建 = 每次启动闪一个黑窗口
schtasks /Create /SC HOURLY /MO 6 /TN "CFST-Update" ^
  /TR "powershell -ExecutionPolicy Bypass -File \"<项目根目录>\Main.ps1\"" /F
```

正确做法是用 S4U 身份（后台会话，无桌面、无窗口、不存密码）：

```powershell
$root = '<项目根目录>'
$act  = New-ScheduledTaskAction -Execute 'powershell.exe' `
          -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$root\Main.ps1`"" -WorkingDirectory $root
$trg  = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddHours(12) `
          -RepetitionInterval (New-TimeSpan -Hours 6)
$set  = New-ScheduledTaskSettingsSet -StartWhenAvailable:$false `
          -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
$prin = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Limited
Register-ScheduledTask -TaskName 'CFST-Update' -Action $act -Trigger $trg -Settings $set -Principal $prin -Force
```

**同一套 `Main.ps1` 只许挂一条定时任务**：两条并存等于每 6 小时烧 60 个 IP，冷却池会成倍消耗（2026-10-23 清理过一次：当时 `InteractiveToken` 的任务在开机补跑时弹窗，与本机静默任务重复）。

### 6. 额度桶切换（opencode 免费额度）

opencode 的免费模型按**源 IP** 计量。一个源 IP 用完后，把出口换成另一个源 IP 可以继续免费用（不伪造客户端标识、不买 OpenCode Go）。本项目把出口分成四个"额度桶"：

| 桶 | 出口 | 本地入口 | 说明 |
| --- | --- | --- | --- |
| `us` | v2rayN 的 10808（**端口别名**，不是"美国源站"的同义词） | `127.0.0.1:10808`（v2rayN） | 默认桶。出口取决于 v2rayN **当前跑的那份配置**：只有内核 remarks 是 `CFST-AUTO-mux` 时它才是我们的美国源站，见下方"出口身份" |
| `hk-a` | 香港机器 IPv4 #1 | `127.0.0.1:10818`（独立 xray） | 同一域名、不同 WS path，源站 `inet4_bind_address` 绑不同源 IP |
| `hk-b` | 香港机器 IPv4 #2 | `127.0.0.1:10828`（独立 xray） | 同上 |
| `aliyun` | 阿里云主机公网 IP | `127.0.0.1:10838`（独立 xray） | 443 上 OpenResty 反代到本机 sing-box VLESS-WS，单一出口 IP |


**出口身份（2026-12-24 补，`docs/bugs.md` #22）**：额度按**出口 IP** 计，桶名只是别名，所以"能不能用这个桶"要先问"它的出口是谁"。

- `us` 尤其容易误会：10808 是 v2rayN 内核，你选哪个 profile 它就是哪个出口。守护（`Watch-Quota.ps1` 的 `Test-BucketIdentity`）要求内核 remarks 必须是 `CFST-AUTO-mux`，否则把 `us` 当"身份不明"——既不作为切换目标，也不把额度错误按 8h 阶梯记在它头上。
- **在需要 opencode 有额度的时候，别在 v2rayN GUI 里切 profile / 点"更新订阅"**：内核一重载，30 条 mux 会话全部作废，心跳下一轮就是几十次 TLS 握手（实测 `newconn=311`），校园网当场开始数你 —— 结果是 us/hk-a/hk-b 一起被软封锁，只有阿里云（一条到阿里云的直连 TLS）不受影响。
- 看每个桶的身份判定：`powershell -File scripts\Watch-Quota.ps1 -Status`；要人工切桶或清台账：`-SwitchBucket <桶>` / `-Clear <成员|all>`（不用重启守护）。

杭州节点已备案，跳过不用。

- **出口清单只有一个来源**：`data\egress_pool.json`（`Gen-Sub.ps1` 每轮刷新产出，带 `generation`、每个桶的端口/owner/边缘 IP 数/egress IP/机房码）。`Proxy-Shim.py`、`Watch-Quota.ps1`、心跳都读它；读不到或池太旧（`CFST_POOL_STALE_SEC`，默认 2 个刷新周期）才退回 `.env` 推导。
- **切换只写一行文本**：`data\quota_active`（`us` / `hk-a` / `hk-b` / `aliyun`）。`Proxy-Shim.py` 每条连接读它决定把 HTTP CONNECT 交给哪个端口，不重启任何进程、不改环境变量。**只有额度守护会改选出口**——shim 不自行挑桶，否则心跳保温的 mux 会话就和实际出口不一致，会退化成每请求一次新握手。
- **触发**：`scripts\Watch-Quota.ps1` 每 `CFST_QUOTA_WATCH_INTERVAL` 秒扫一次 opencode 日志尾部增量，匹配 `Free usage limit reached` / `AI.Error.QuotaExceeded`；启动时偏移置到文件末尾，历史错误不会误触发。只在 `data\proxy_mode` 非 `direct`（即 `proxy` 或热点 `quota`）时动作。
- **自证与回滚**：切到下一桶后发一条 `opencode run --standalone -m <CFST_QUOTA_MODEL>` 探针；stdout 有模型回复且无额度错误 = 成功；失败自动回滚到上一个桶并冷却。**归因是硬要求**：只有"探针确实经该桶隧道出去仍报额度错误"才算该桶耗尽；没走成隧道的失败不拉黑该桶。
- **失败知识落盘**：`data\egress_ledger` 记录哪个出口被判定 `quota`（额度耗尽）或 `route`（链路不可达），按 `8h → 4h → 2h → 1h → 45min` 退避复探；复探成功即自动删除（额度刷新后无需人工干预），并从恢复样本里学重置时刻。**不再人工写死跳过名单**。
- **"路断了"不会再说成"没额度"**：`Proxy-Shim.py` 在隧道失败后按 `CFST_QUOTA_DIRECT_FALLBACK`（默认 `auto`）决定是否能兜底直连——台账里所有直连腿有**任何未过期记录（`quota` 或 `route`）**时不再直连，而是快速失败并打 `[NO-EGRESS]`。链路侧失败同时写 `data\tunnel_fail`，让 `Watch-Quota` 先自愈（重载隧道）再判定，见 `docs\bugs.md` #17/#18/#23。
- **本地 xray 隧道**：`scripts\Start-TunnelHK.ps1` 跑一个独立 xray 实例（`data\xray_hk_config.json`，由 `Gen-Sub.ps1` 生成：香港 2 条 WS path × 30 个 CF 边缘 IP + 阿里云单出口直连，全部开 mux + roundRobin），与 v2rayN 完全隔离——v2rayN 每 30 分钟重载订阅都碰不到 10818/10828/10838。需要检查哪些端口由配置里的 `inbounds` 决定，支持只启用其中一个桶。
- **心跳跟随当前桶**：`Keep-Mux-Alive.ps1` 只在 `proxy_mode=proxy` 时运行（`quota`/`direct` 暂停），每轮读 `quota_active`，只保活当前桶（us 读 `binConfigs\config.json`；香港桶读 `data\xray_hk_config.json` 的 `HK-A-`/`HK-B-` 前缀；阿里云桶读 `ALIYUN-` 前缀，且心跳只统计 443 端口的连接）。每轮并发还按 `egress_pool.json` 的 `edge_count` 封顶为 `min($Concurrency, max(2, edge_count))`，单出口桶不再被 30 路打满。漂移维护统一走 `Start-TunnelHK.ps1 -Ensure`：**按配置内容哈希**判断（mtime 不算，因为 Gen-Sub 每轮都重写文件），一致就零成本跳过；实例真被重载过才重建指纹表。切换桶时另一个桶空闲，会一次性多付约 30 次握手，这是设计内成本。

- **快捷菜单（2026-12-25）**：双击根目录 **`CFST-Menu.cmd`** 打开交互菜单（脚本 `scripts\CFST-Menu.ps1`）；顶部实时显示 `proxy_mode`、`proxy_manual` 锁（永久/剩余分钟）和 `quota_active`，可快速切出口、查看完整状态与最近 15 条 `shim_proxy.log`、清台账、临时锁定/解锁模式。

三个启动项（`Start-KeepAlive.vbs` / `Start-TunnelHK.vbs` / `Start-QuotaWatch.vbs`）都已放本机启动目录。

## 源站部署（sing-box 双配置）

推荐源站同一台机器上**两份配置并存**（233boy sing-box 脚本里分别执行两次 `1) 添加配置`）：

| 配置 | 脚本选项 | 角色 | 走 Cloudflare | 需要域名 |
| --- | --- | --- | --- | --- |
| 主力 | `10) VMess-WS-TLS` | 供 CFST 优选出 30 个 CF IP 节点 | ✅ 必须橙云 | 需要 |
| 保底 | `18) VLESS-REALITY` | 直连单点，整条链接进 `CFST_RAW_LINKS` | ❌ 完全不碰 CF | 不需要 |

### 配置一：10) VMess-WS-TLS（CFST 主力）

CFST 订阅里的 vmess 节点固定 `net:ws / port:443 / path:/ / tls / SNI=Host=CFST_VMESS_HOST`，源站必须逐一对齐：

1. Cloudflare 后台：域名 A 记录 → 源站 IP，并开启**橙云**代理
2. 脚本 `1) 添加配置` → 选 `10) VMess-WS-TLS`，按提示填：
   - 域名 = `.env` 的 `CFST_VMESS_HOST`
   - UUID = `.env` 的 `CFST_VMESS_UUID`（若脚本自动生成了新的，把生成值填回 `.env`）
   - WebSocket path **必须改成 `/`**（脚本默认随机路径，漏改必连不上）
   - 端口 = `443`
3. **为什么脚本要你"关闭 Cloudflare 代理"**：只是签发 Let's Encrypt 证书时，ACME 校验需要域名直接解析到源站（橙云会拦截校验）。这是**瞬时步骤**——证书签完必须**立刻切回橙云**，否则 CFST 优选 IP 全部失效。CF SSL/TLS 模式设为 **Full (strict)**。证书后续自动续期走 HTTP-01（80 端口），可以穿透橙云，不必反复切灰。
4. 免切云替代方案：Cloudflare 后台 → SSL/TLS → Origin Server 签发 **Origin Certificate**（15 年有效），源站手动配置该证书，全程保持橙云、无续期烦恼。
5. ⚠️ **脚本警告"端口 (80 或 443) 已经被占用，Caddy 将使用非标准端口"时必须 Ctrl+C 中止**：Cloudflare 免费计划只回源固定端口（443/8443/2096/2083/2082/2052/2053/8080），非标准端口（如 1732）= 橙云链路必死，且 ACME 也签不到证书。两种处置：占用者是脚本自己的 Reality 配置 → `2) 更改配置` 把它挪去别的端口（如 39999）再重试；占用者是**你自己的建站服务（1Panel/OpenResty/nginx，不可动）** → 放弃 Caddy 自动 TLS，改用下面的 no-auto-tls 反代变体。
6. ⚠️ 订阅全灭时先看 CF 返回码：`502` = CF 已连上源站但应答不是 VMess-WS（端口被占/path 不对/SSL 模式错）；`521/522/523` = 源站没监听或 A 记录指错 IP；`525/526` = SSL 模式与源站证书不匹配。

验证：浏览器访问 `https://<域名>/` 返回源站的 4xx 页面，说明 CF → 源站链路已通。

### 配置一变体：443 被 1Panel/OpenResty 占用 → no-auto-tls 反代模式

sing-box 完全不碰 443，TLS 与转发交给已有建站层，链路为：

```
v2rayN → CF边缘(橙云:443) → OpenResty(443, TLS终结) → 127.0.0.1:<内部端口> → sing-box(VMess-WS, 无TLS)
```

1. VPS 执行 `sing-box no-auto-tls` → 协议选 **VMess-WS-TLS**
   - ⚠️ `no-auto-tls` 是**命令行参数**，不是主菜单里的选项——从主菜单选 10 会走 Caddy 抢 443 并让你切灰云（那是另一条路）
   - 此模式下脚本会**按 UUID 自动生成随机 path**（不问你要），端口也自动分配，都在结尾 INFO 里
2. 记下 `no-auto-tls INFO` 里的**端口 / 路径 / UUID**（忘了随时 `sing-box info tls` 复查）；`ss -tlnp | grep <端口>` 确认监听地址
3. **判定 1Panel OpenResty 容器的网络模式**（决定代理目标怎么填）：
   ```bash
   docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{println}}{{end}}' <openresty容器名>
   ```
   - 输出 `host` → 容器共享宿主机网络栈，目标直接填 `http://127.0.0.1:<端口>`（**三个数字别少**，`127.0.0.0` 这种笔误 = 502，实测踩过）
   - 输出 bridge 网络名 → 容器的 `127.0.0.1` 不是宿主机，需把 sing-box 的 `listen` 改为 `0.0.0.0` 后用 docker 网关 IP 作目标
4. 1Panel 创建**反向代理网站**：主域名 = `CFST_VMESS_HOST`，目标 `http://127.0.0.1:<端口>`，HTTP 版本 1.1，**开启 WebSocket**。配置落盘位置（宿主机路径，容器为挂载）：vhost 在 `/opt/1panel/www/conf.d/<域名>.conf`（主 conf 只有 `include`，**proxy_pass 实际在** `/opt/1panel/www/sites/<域名>/proxy/*.conf`），日志在 `.../log/error.log`。手工核对 location 应有：
   ```nginx
   proxy_http_version 1.1;
   proxy_set_header Upgrade $http_upgrade;
   proxy_set_header Connection "upgrade";
   proxy_set_header Host $host;
   proxy_read_timeout 300s;
   ```
5. path 若非 `/`：本地 `.env` 设 `CFST_VMESS_PATH=<INFO里的原值>`（逐字复制，别手敲），OpenResty 的 location 用同一路径
6. 给该网站签发 Let's Encrypt 证书（推荐 **DNS 验证 / CF API**，橙云全程不动），CF SSL/TLS 模式 = **Full (strict)**，A 记录保持**橙云**
7. 本地 `.env` 填入服务器 UUID → 跑 `Main.ps1`

此模式下订阅内容不变（wss/443/sni=域名）——TLS 由 CF 与 OpenResty 两端负责，sing-box 不碰证书。

### 配置二：18) VLESS-REALITY（保底单点）

- 脚本再 `1) 添加配置` → 选 `18) VLESS-REALITY`，SNI 伪装与端口随意（如 `aws.amazon.com` / `443`），**全程不需要也不应该开 CF 代理**——Reality 是直连 TLS 握手，挂橙云反而废掉
- 输出的 `vless://` 整条链接填入 `.env` 的 `CFST_RAW_LINKS`（多条用 `;` 分隔）。Gen-Sub 每次生成订阅都会原样合入尾部，控制台只打码显示协议/服务器/别名

### 配置三：香港双源 IP 额度桶（同一域名、两条 WS path）

opencode 的免费额度按源 IP 计，所以香港机器上**绑两个 IPv4**，各做一个额度桶（`hk-a` / `hk-b`），本地由独立 xray 实例（`data\xray_hk_config.json`）同时开 `10818` / `10828` 两个 mixed 入口。

1. **sing-box 侧**：两份 VLESS-WS inbound（如 `10101` / `10102`），各配一条随机 path；两个 outbound 分别 `inet4_bind_address` 绑 `103.112.184.233` / `223.254.129.216`（各自作为出站源 IP），再加两个只用于诊断的 socks inbound（`10111` / `10112`）。`systemctl enable --now` 常驻。
2. **OpenResty 侧**：在 `/opt/1panel/www/conf.d/` 加 vhost（`server_name hk.774821.xyz`），两条 `location ^~ <path>` 各自 `proxy_pass http://127.0.0.1:10101|10102`，必须带 `proxy_http_version 1.1` + `Upgrade`/`Connection "upgrade"` 头；`location /` 直接 `return 404`。
3. **⚠ 1Panel WAF 的隐形 403（2026-12-05 踩过）**：1Panel WAF 按 nginx `$server_name` 去 `1pwaf/data/conf/sites.json` 找站点，找不到就套 `unknownWebsite` 规则回 **403 + `data/html/unknown.html`（标题「网站不存在」）**，看起来像"源站坏了"。手工加的 vhost 必须同时：
   - 在 `sites.json` 追加 `{"key":"hk.774821.xyz","domains":["hk.774821.xyz"],"host":["hk.774821.xyz:80"]}`
   - 建 `1pwaf/data/sites/hk.774821.xyz/`（复制现有站点的 `config.json` + `rules/`）
   - 1Panel 重写站点列表时会把这些条目冲掉，所以用 `ensure-waf-site.py` + `cfst-hk-waf.timer`（每 60 秒、仅变更时 reload）自愈
4. **验证**：源站直连（`--resolve ...:443:<源站IP>`，绕开 CF）普通 GET 真实 path 应返回 `400`（sing-box 对非 WS 请求的正常应答），WS upgrade 返回 `101`；经 CF 访问同样 101。
5. 本地 `.env` 填 `CFST_HK_HOST` / `CFST_HK_PATH_A` / `CFST_HK_PATH_B`，重跑 `Gen-Sub.ps1` 生成 `data\xray_hk_config.json`，再 `Start-TunnelHK.vbs` 启动。

### 配置四：阿里云额度桶（单出口、独立 443 vhost）

阿里云主机只有一个公网出口，作为 `aliyun` 桶接入，与香港双桶互不影响：

1. **sing-box 侧**：一条 VLESS-WS 入站（仅监听 `127.0.0.1:10111`），出站 `direct`；UUID / path 与 `.env` 的 `CFST_ALIYUN_UUID` / `CFST_ALIYUN_PATH` 一致，用 systemd 常驻。
2. **OpenResty 侧**：新增 vhost（`server_name aliyun.example.com`），只对随机 WS path 做精确匹配并反代到 `http://127.0.0.1:10111`（带 `proxy_http_version 1.1` + `Upgrade`/`Connection "upgrade"` 头），其余路径 `return 404`。若装了 1Panel WAF，需在该精确 `location` 内加 `access_by_lua_block { }` 绕过对 WebSocket 的误杀 403。
3. **验证**：`curl --resolve aliyun.example.com:443:<阿里云IP> https://aliyun.example.com/` 返回 404（TLS 校验通过）；经本地临时 xray 走 VLESS-WS 访问 `https://challenges.cloudflare.com/cdn-cgi/trace` 出口 IP 应为阿里云公网 IP。
4. 本地 `.env` 填 `CFST_ALIYUN_UUID` / `CFST_ALIYUN_HOST` / `CFST_ALIYUN_ADDR` / `CFST_ALIYUN_PATH`，设 `CFST_TUNNEL_ALIYUN=1`（可选 `CFST_TUNNEL_PORT_ALIYUN=10838`），重跑 `Gen-Sub.ps1` 后执行 `Start-TunnelHK.ps1 -Ensure`。

### 部署完的本地同步

1. 两份配置的"权威值"回填 `.env`：配置一的 UUID → `CFST_VMESS_UUID`（留空时 `Main.ps1` 会在第 3 步 `[FAIL]` 中止，防止静默产出死订阅）；配置二的链接 → `CFST_RAW_LINKS`
2. 跑 `Main.ps1`，v2rayN 更新订阅后验证：预期 8 个走 CF 的 vmess 优选（由 `Main.ps1` 顶部 `$Count` 决定）+ 保底 reality 若干
3. 若优选节点全灭而 reality 正常：查源站链路三要素——域名是否橙云、证书是否过期、path 是否 `/`。reality 不受 CFST 测速和源站域名影响，作为兜底存在，这正是双配置的意义

## 订阅保鲜与故障隔离

**CF 边缘 IP 是易耗品**：任意播 IP 会被中间网络轮动黑洞/封锁，而订阅是 cfst 测速那一刻的快照。典型症状——同一域名、同一 path、同一 UUID 的节点里，**有的通有的不通**：这几乎总是个别 IP 到期，不是网络封了 CF 段，更不是源站坏了。

### 保鲜策略

- 换网络（家 ↔ 校园 ↔ 热点）后重跑一次 `Main.ps1`（约 1~3 分钟），不同出口的最优 IP 集不同
- 挂计划任务，刷新间隔 **6 小时**、每轮 **30 个**（`$Count = 30`）——这个节奏算的是"每天消耗 120 个 ≤ 候选池 200 个"。**不要压到 20 分钟级**：8 个/20 分钟 = 576 个/天，会把 `burned_ips.txt` 冷却池烧穿，表现为"换不来新 IP"（2026-10-20 就是这么踩的）
- **不要**在 v2rayN 里开"真连接延迟"批量测试/自动测速：实测 10 个并发握手能让整批 IP 在 30 秒内阵亡（见下节）
- **已用 IP 轮换**：每个进入订阅的 IP 都会记入 `data\burned_ips.txt`（格式 `IP|时间戳`），在 `CFST_BURNED_TTL_HOURS`（默认 6 小时）内不再选用，保证每次重跑都是换血。冷却池凑不满 30 个时会按"最久未用优先"回补本轮刚探测存活的 IP（本次测速已证明它们解封）
- **存活台账**：`Main.ps1` 每次跑完自动调用 `scripts\Check-Node-Life.ps1`，把本批 IP 记入 `data\node_life.csv`，并按 `IP,FirstSeen,LastAlive,FirstDead,Status,Misses` 逐次探测（纯 TCP，不触发拉黑）。连续 2 次探测失败才判死，避免误判。这是判断"某项优化到底有没有用"的唯一客观依据
- **降级容错**：`Main.ps1` 拉取 CIDR 失败时自动改用缓存的 `data\ip.txt`、测速失败时自动改用缓存的 `surviving_ips.txt`（`[WARN]` 会标注缓存时间），只要不是"失败且无缓存"就保证订阅照常产出——网络抖动不再导致整条流水线中断

### 校园网 DPI 对抗（实测结论，2026-10-31 定案）

**症状**：`Main.ps1` 刚跑完节点可用，过一会**整批**一起失效；换手机热点立刻恢复。

**判据已定案：校园网按"每个目的 IP 的 TLS 握手次数"记账**，与流量大小、SNI、zone、端口都无关。2026-10-31 的三组对照（同一校园出口、同一天）：

| 实验 | 变量 | 结果 |
|---|---|---|
| 同一 IP，20 次独立 TLS 握手 | 握手次数 | **7/20 成功**（13 次被丢，`000/28` 超时） |
| 同一 IP，**1 次握手 + 20 个 HTTP 请求**（keep-alive） | 握手次数 | **20/20 成功**，中继在链路上只数到 1 条 TLS 连接 |
| ECH（外层 SNI=`cloudflare-ech.com`，明文里搜不到本域名） | 藏 SNI | **5~6/20 成功，比明文更差** → 校园看到 ECH 扩展就丢包 |
| `pages.dev` / `www.cloudflare.com` / 本 zone，各挨 20 次握手 | 换 zone | 挨够次数后**整 IP:443 对所有 SNI 静默丢弃**（curl exit 35，TCP 仍通） |
| CF 备用端口 8443 / 2053 / 2083 / 2096 | 换端口 | 全部超时（校园只放 443） |
| `*.workers.dev` | 换共享 zone | 这条线路上直接握不上手（exit 35） |

更早的观测（2026-10-20/21）仍然有效，作为补充：

| 实验 | 结果 |
|---|---|
| 从未用于真实连接的 CF IP（抽样 40 个） | **40/40 存活** |
| 单次 WS 握手（真实 SNI + 真实 path） | 180 秒后仍存活 → **单次触碰不触发** |
| 1 个 IP 承载 Chrome 真实浏览 | **2~4 分钟内整 IP 黑洞** |
| 摊到 1/30（30 路） | **历史长期可用的配置**，能连续跑满 6 小时周期 |
| 源站证书（校园内取） | `Google Trust Services WE1`、TLS 1.3 → **没有 TLS 中间人**，判据是元数据 |

由此得到四条硬结论：

1. **判据是"每个目的 IP 的 TLS 握手次数"**（约 6~15 次/短窗口），不是字节量，不是"连接承载量"这种模糊说法，也不是域名。同一 IP 上握手 20 次必衰，握手 1 次打 20 个请求全绿。
2. **两种封锁形态**：软封锁 = TCP 通、TLS 静默丢弃、概率性、延迟 1~2 分钟生效、几十分钟到数小时自愈；硬黑洞 = 整 `/32` 全端口静默（10-20 判死的 9 个 IP 次晨全部恢复）。
3. **换 SNI / 换 zone / 换端口都无效**：封锁生效后是 IP 级、对所有 SNI 一视同仁；ECH 反而因为"这连接在藏东西"被优先丢弃。这三条老思路已作废。
4. 因此**解法只有两个方向**：**摊薄**（节点数当分母，把握手分到更多 IP 上）和 **mux**（把多条流压进一条 TLS 连接，直接减少握手次数）。两者可叠加。

| 层级 | 措施 | 位置 |
|---|---|---|
| **摊薄**（最关键） | `$Count = 30` + v2rayN **负载均衡**策略组，单 IP 只承担 1/30 的握手 | `Main.ps1` 顶部 / v2rayN |
| **mux**（减握手） | 整包 mux 订阅：30 个 outbound 各开 `mux` + `roundRobin`，同一 IP 的多条流共用 1 次握手 | `data\v2rayN_mux.txt` |
| 换血节奏 | 30 个/6 小时轮换；`burned_ips.txt` 冷却 6 小时 | 计划任务 / `Ping-IP.ps1` |
| 不批量握手 | 关闭一切自动测速、"真连接延迟"批量测试 | v2rayN GUI |
| 探测特征 | cfst 并发保持 `-n 32` | `Ping-IP.ps1` |
| 量化观测 | `data\node_life.csv` 记录 TCP 存活；`data\mux_health.log` 记录真实可用性（心跳成功率） | `Check-Node-Life.ps1` / `Keep-Mux-Alive.ps1` |

**mux 的真实边界（2026-11-07 实测修正）**：

- Xray 客户端开 `mux.enabled` 连**现有 sing-box 源站可用**（sing-box 认 mux.cool），源站**不需要任何改动**；实测 20 个请求在链路上只产生 1 条 TLS 连接。
- 但 mux 连接**空闲约 9 秒就被回收**（实测：发完 30 路并发后 +9 秒 29 条掉到 9 条、+24 秒只剩 1 条）。早先记的"15 秒复用、45 秒重连"偏乐观。
- 换句话说：mux 能把"一个页面几十条连接"压成"每个节点 1 次握手"，但**压不掉"两次点击之间的空档"**——点一下、看几秒、再点，中间那段空闲就足以让会话全部死掉，下一轮页面又是 30 次握手。
- 所以 **mux 必须配心跳保活才有意义**，见下节。

**心跳保活（`scripts\Keep-Mux-Alive.ps1` + `Start-KeepAlive.vbs`，2026-11-07 校园网实测成立）**：

思路是把 30 条 mux 会话**一直吊住**，让每个 CF IP 在整个 6 小时周期里只握 1 次手。

- **背靠背**用 `curl.exe --parallel --parallel-max 30` 经 `socks5h://127.0.0.1:<CFST_LOCAL_SOCKS_PORT>` 打 30 个并发请求，靠 roundRobin 一轮命中全部 30 个 outbound；一轮耗时 1.5~5 秒（冷启动约 15 秒），跑完睡 `CFST_KEEPALIVE_INTERVAL`（默认 3 秒，**必须 < 9 秒**的空闲窗口）再来下一轮
- **`newconn` = TLS 握手次数**（脚本按连接四元组 `节点IP|本端端口` 建指纹表统计，出现新指纹就是新建了一条 TCP 连接）。这是本项目真正要压到 0 的量
- **实测结果（校园网 ZJPU-WLAN）**：连续 27 轮 / 3.5 分钟全程 `ok=30/30`、`alive=30`，`newconn` 只在冷启动那一轮是 30，**之后 26 轮全是 0** —— 同一批 TCP 连接从头活到尾，一次握手都没多花
- **判据教训**：先前拿"两轮节点集合 100% 重合"当证据是**错的**。roundRobin 是确定性的轮转，就算会话被重建，也照样落回同一个 IP，重合率永远是 100%。必须看本端端口变没变

踩过的三个坑（都写进脚本注释了，别回退）：

1. **绝不能发 `Connection: close`**。早先记的"不发 close 则 curl 复用连接、只发出几个请求"完全反了：发 close 时流一结束 mux 会话就留不住，每轮都得重握手（实测退化成 `ok=9~17/30`、轮轮撞超时，**越保活越糟**）。不发 close 时 `--parallel` 一上来就为 30 个 URL 各开一条连接、整轮保持活跃，会话才留得住
2. **没有"打自己源站本地 400 来省出口带宽"的捷径**。目标是源站域名时命中路由里的直连规则（XShell），直连不进隧道 = 等于没心跳。试过用 `--connect-to` 把目标地址换成 CF IP 绕过——**无效**：把目标换成根本不可路由的 `192.0.2.1` 仍然 2.29 秒秒回 400，说明 curl 交给 SOCKS5 代理的目标仍是**域名**。所以目标必须走 catch-all 均衡器，默认 `cp.cloudflare.com/generate_204`（`CFST_KEEPALIVE_TARGET` 可改）。之前那套 "origin 模式" 数据（"29/30 成功""源站出口并发上限只有 2"）全是直连源站的假数据，已作废
3. **curl 参数写法**：`-o NUL` 只对**紧跟它的第一个** URL 生效，多 URL 时必须逐个配对，否则响应体吐进 stdout 和状态码拼成一行（`handshake error: ...400`），按行匹配状态码就会把 29/30 成功误判成 1/30 并错误退避——今天"心跳跑不起来"的元凶就是这个，不是被拦

另外 `Start-Process -ArgumentList` 在 PowerShell 5.1 下不会给含空格的元素加引号，`-H 'Connection: close'` 会被拆成 `-H Connection:` 加一个位置参数 `close`，curl 把 `close` 当成第 4 个 URL（表现为多出一行 `000`）。

- **自适应退避**：连续成功率低于 80% 时按 2/4/8 倍拉长轮间空档。实测热点上 30 路 × 6 秒猛打约 5 分钟后整条链路连 google 一起超时，退避是保命的
- **隧道容量**：校园网实测 30 路并发走隧道 `30/30` 成功、峰值 30 条会话命中 30 个不同节点——源站扛得住，之前"并发上限只有 2"是热点退化期 + origin 模式假数据的叠加误判
- **两个守卫：不该跑的时候就停**（2026-11-08 扩展）。守卫一：`binConfigs\config.json` 的 `remarks` 不是 `CFST-AUTO-mux`（你切到别的节点了）→ `[PAUSE]`，不白烧那个节点的流量。守卫二：`data\proxy_mode` 不是 `proxy`（热点 `quota`/`direct`，当前网络不需要整条隧道）→ `[PAUSE] proxy_mode=quota|direct`，省手机流量、省换血后那 30 次握手。两个守卫都是"读不到就放行"，且每 60 秒复查、条件满足自动 `[RESUME]` 并重建指纹表。**判据与"挂哪个节点"无关**，只看隧道到底有没有在用。附带效果：热点下也跳过配置漂移重载，不会在你正常上网时重启 v2rayN；回校园后 mode 变 `proxy`，下一轮复查就恢复心跳并补上重载
- **健康日志** `data\mux_health.log`（`round/ok/alive/newconn/backoff/elapsed_ms`，每 10 轮一行，>2MB 自动轮转）——这是现在**唯一能反映"隧道到底能不能用"的判据**（`node_life.csv` 只测 TCP，看不见软封锁）
- **启动**：已挂进用户启动目录（`Start-KeepAlive.vbs.lnk`，与 `Start-Server.vbs.lnk` 同套路：`wscript.exe` + VBS，静默无窗口）。也可双击根目录 `Start-KeepAlive.vbs`；`CFST_KEEPALIVE=0` 关闭
- **只保活当前额度桶（2026-12-05）**：每轮读 `data\quota_active`——`us` 读 `binConfigs\config.json` 走 10808；`hk-a` / `hk-b` / `aliyun` 读 `data\xray_hk_config.json` 的 `HK-A-`/`HK-B-`/`ALIYUN-` 前缀，端口跟随 10818/10828/10838（只统计 443 端口的连接，避免 SSH 等连接污染 `alive`/`newconn`）。配置漂移统一由 `Start-TunnelHK.ps1 -Ensure` 按配置内容哈希判断并按需重载
- 代价：约 5 req/s 的 204 探测流量走源站出口（百 MB/天量级）。嫌重可以调大 `CFST_KEEPALIVE_INTERVAL`，但一旦超过 9 秒会话就会开始重连，收益归零

**v2rayN 端两种接法（互不影响，可随时切）**：

1. **链接订阅**（原有）：`http://127.0.0.1:22222/v2rayN_sub.txt`，30 个 vmess 节点 + 自动策略组 `CFST-LB`。
   - 策略组类型必须是 **`负载均衡`**（RoundRobin，`EMultipleLoad = 3`）；默认由订阅尾部的 `v2rayn://policygroup/...` 自动创建
   - 自动建不出来时手动补：服务器列表右键 → 添加策略组 → 子项=本订阅 / 过滤 `^CF-` / 类型=负载均衡
   - **别用**右键"生成组服务器"：它默认 LeastPing，每 3 分钟探测全部节点 = 批量握手
2. **整包 mux 订阅**（新增，推荐试用）：`http://127.0.0.1:22222/v2rayN_mux.txt`
   - 文件是一份 Xray 完整配置（JSON 数组），v2rayN 会整份导入成 `ConfigType=Custom` 的配置，名为 `CFST-AUTO-mux`
   - 30 个 outbound 全部 `mux.enabled`，`roundRobin` 均衡器，无需逐节点勾选（v2rayN 的 mux 是逐节点 `_node.MuxEnabled ?? false`，订阅链接带不了）
   - **前提**：配置文件里的 socks inbound 端口必须等于 v2rayN 的本地监听端口（默认 10808）。改过本地端口的话，同步改 `.env` 的 `CFST_LOCAL_SOCKS_PORT` 后重跑 `Main.ps1`
   - **分流（2026-11-01 新增，默认开启）**：v2rayN 对 `ConfigType=Custom` 整包配置**不会注入任何路由**（实测 `binConfigs\config.json` 里只有脚本自己写的兜底规则），所以 GUI 里的「路由规则」对这条订阅完全无效——不加分流的话国内站点会全部绕道 CF 节点。现在由 `Gen-Sub.ps1` **只读**读取 v2rayN 的预设（`guiNDB.db` → `RoutingItem.RuleSet`，默认 `V4-绕过大陆(Whitelist)`）并转成 Xray 规则写进配置，**单一维护口径**：以后在 GUI 增删路由，下一轮生成自动带上（想立刻生效就手动跑一次 `Main.ps1`）。
     - 相关变量：`CFST_MUX_ROUTE`（0=关闭，退回全部走均衡器）、`CFST_V2RAYN_DB`（guiNDB.db 路径）、`CFST_V2RAYN_ROUTING`（预设名，支持子串匹配）
     - 读不到预设/python/DB 时降级为内置最小分流（`geoip:private` + `geoip:cn` + `geosite:cn` 直连），订阅照常生成，控制台打 `[WARN]`
     - 转换注意：v2rayN 的规则语义是「**(Domain 或 IP 或 进程名) 与 Port 与 Protocol**」，而 Xray 单条规则内 `domain` 与 `ip` 是**与**关系。所以同时写了域名和 IP 的规则会被**拆成两条**，否则永远匹配不上（实测：自建站域名解析到规则里的 IP 仍被丢给均衡器走了节点）
     - geo 规则依赖 `XRAY_LOCATION_ASSET`（v2rayN 会自动设成自己的 `bin` 目录），单独用 `xray -test` 验证时要手动设
   - 切换方式：在 v2rayN 里选中 `CFST-AUTO-mux` 即可；想退回原方案就选 `CFST-LB`

两个订阅都不影响 `CFST_RAW_LINKS` 的保底链接（仍在链接订阅里）。

**观测与验证**：

```powershell
# 台账：只做 TCP 探测（不会触发拉黑），但看不见"TCP 通、TLS 挂"的软封锁
.\scripts\Check-Node-Life.ps1 -NoRegister

# 真实可用性 + 握手次数：心跳日志，newconn 就是 TLS 握手次数
Get-Content data\mux_health.log -Tail 20
```

- **`node_life.csv` 会骗人（2026-11-07 定案）**：实测同一时刻 `30/30 节点 TCP 全通`，但经隧道发 30 个请求只有 `5/30` 成功——校园软封锁是"TCP 照常握手、TLS 静默丢弃"，纯 TCP 探测完全看不见。所以它现在只用来判断"有没有整段 IP 被黑洞"，**不能用来评价某项优化是否有效**
- **`mux_health.log` 的 `newconn` 才是主判据**（= 这一段时间里新建了几条到节点的 TCP 连接 = 几次 TLS 握手）：稳态必须是 0，只有换血后允许冒出一批（约 30）；同时 `ok` 应长期 `30/30`、`backoff` 恒为 1
- 若每批 30 个能撑满 6 小时周期、只有正在使用的少量 IP 死 → 摊薄生效，剩下只是损耗
- 若 `newconn` 持续为 0 但网页还是打不开 → 封锁判据不止握手次数，心跳这条路的收益就到头了
- 若 30 路摊薄 + mux + 心跳下仍然几分钟成批全灭 → 才是校园策略真的变了，走「升级触发条件」
- 想看某个 IP 到底撑了多久：台账里 `FirstDead - FirstSeen` 即下限（探测间隔内可能更早死亡）

**让 opencode 在校园网里可用（同一个根因）**：校园网拦 `api.opencode.ai` / `models.opencode.ai` 的理由和拦 CF 优选 IP 完全一样——它们解析到 `172.66.173.149`、`172.67.x`，正是毒瘤段名单里那些地址。症状是 opencode 每 5 分钟报一次 `Failed to fetch models.dev`（10 秒超时）、模型全挂。解法是让它复用本项目的隧道，**由 `Proxy-Shim` 逐条连接决定走法**：

```powershell
# 推荐：什么都不用管 —— 常驻守护（Start-ProxyWatch.vbs，已挂启动目录）每 10 秒看一眼
# 当前网络，校园网自动写 proxy、切到手机流量默认写 quota（仅额度主机走隧道）；shim 本身也挂在启动目录。
# 手动跑一次同样的判断：
.\scripts\Set-OpencodeProxy.ps1 -Action AutoDetect

# 看状态（网络名 + 判定 + proxy_mode + shim 端口 + 隧道口 + 后台服务在连谁 + 守护进程）
.\scripts\Set-OpencodeProxy.ps1 -Action Status -Probe

# 强制走隧道 / 强制直连（都只是改 data\proxy_mode 一行，立刻生效、不重启任何东西）
.\scripts\Set-OpencodeProxy.ps1 -Action On
.\scripts\Set-OpencodeProxy.ps1 -Action Off

# 手动锁定（AutoDetect 在锁定期内不改写；可带 TTL，到期守护自动删锁并恢复自动判定）
.\scripts\Set-OpencodeProxy.ps1 -Action Lock -Mode quota -TtlMinutes 60   # 0=永久
.\scripts\Set-OpencodeProxy.ps1 -Action Unlock

# 逃生口：彻底清掉代理变量，连 shim 都不经过（shim 自己有 bug 时用）
.\scripts\Set-OpencodeProxy.ps1 -Action Clear
```

机制：`HTTPS_PROXY` **永远**指向本地 shim（默认 `http://127.0.0.1:10815`），它按 `data\proxy_mode` 决定每条连接的去向——`proxy` 就把 HTTP CONNECT 转给当前额度桶的隧道口走隧道，`direct` 就自己直连目标站，`quota`（热点默认）只让额度主机（opencode.ai 及子域）走隧道并沿用健康门控/熔断/台账，其余主机直接 `[quota->direct]` 不做门控、不探针、不付首字节预算。**切换网络不再修改环境变量**，所以不存在"改了变量但要重启才生效"的问题。

- **判据是网络身份，不是连通性测试**（2026-11-08 实测推翻旧方案）：早先的 AutoDetect 用 curl 直连 `api.opencode.ai` / `models.opencode.ai`，任一超时就当校园网。实测这条判据不成立——**两种网络下这两个域名都能直连成功**（校园 0.8~2.0s、热点 8.0s；两者同时解析到 `104.20.32.17` 与 `172.66.173.149`，curl 撞上哪个纯看运气），甚至强制打 `172.66.173.149` 也是 `200/6.4s`。"通/不通"区分不了校园网和手机流量，反而会把校园网误判成「不需要代理」。现在改成读**默认路由网卡对应的连接名**（WLAN 的 `Name` 就是 SSID），命中 `CFST_OPENCODE_CAMPUS_SSID`（默认 `ZJPU-WLAN`）→ 走隧道，其余 → 直连，读不到就不猜。零流量、零 CF 握手、毫秒级。
- **为什么不靠"改环境变量 + 重启服务"（2026-11-08 实测踩坑后改掉）**：真正发请求的是常驻的 `opencode serve --service`，它的进程环境在**启动那一刻就定格**。守护改完注册表再去 `opencode service restart`，会和一个**切网前就存在的 opencode 客户端**抢着拉起服务——那个客户端进程环境里还带着旧值，它一拉起就把新值污染回去。实测守护日志写着 `[RESTART] ok（pid 26244 → 23712）`，可活着的其实是 15 秒前由旧客户端拉起的 pid 22804，`HTTPS_PROXY` 仍是校园时代的 10808：判据看着全绿，实际没切换。现在环境变量恒定不变，竞态从根上消失，**切网也不再需要重启任何进程**（实测两个方向的切换都不改变量、不动 pid）。只有首次把 `HTTPS_PROXY` 迁到 shim 端口时会重启一次服务。
- **隧道没起来不会把 opencode 打死**：`proxy` 模式下 shim 发现 `10808` 连不上就自动降级直连（`data\shim_proxy.log` 里 `[FALLBACK]`），实测把隧道口指向不存在的端口后 `cp.cloudflare.com` 依然 `204/2.7s`。老做法是"端口没监听就 `exit 2` 干等 30 秒"，现在这条路径已经不需要了。**2026-12-05 起两个方向都回退**：`direct` 连不上目标时改走隧道（`direct->proxy`），因为热点/校园网里经常出现"CF 边缘直连黑洞、隧道可达"。
- **直连会并发试所有解析地址**（2026-12-05）：`opencode.ai` 的两条 A 记录一活一死（`104.18.10.66` 通 / `104.18.11.66` 黑洞），而 `getaddrinfo` 把死地址排在前面，旧的 `asyncio.open_connection(host, port)` 会在第一个地址上耗尽 15 秒预算、第二个根本没机会试，表现就是"时时通时不通、`[ERR] ... TimeoutError` 刷屏"。现在每个地址独立超时（默认 3 秒）并发连，连败 2 次的 `(域名, IP)` 冷却 10 分钟。实测死地址恰好 3.0s 放弃、活地址 0.2s 连上。**已知边界**：首字节闸管不了吞吐——`models.opencode.ai` 的 2.5MB 目录直连 11.2s，走隧道 19.7~60s+ 且可能中途卡死（mux 一条连接钉在一个节点上，节点慢就整条慢）。
- **shim 挂了会自动被捞回来**：`HTTPS_PROXY` 永久指向它，所以它就是单点。守护每轮做一次**功能探针**（2026-12-05 起，不再只看端口）：连上 10815 发 `GET http://cfst-shim-health.local/`，shim 在内存里直接回 `200 OK`（不解析、不拨号、不出外网），2 秒内必须有回包；**连续 2 次失败**才判挂起，杀掉无响应的进程后借 `AutoDetect` 重新拉起。重启带节流（`CFST_SHIM_RESTART_GAP` 60 秒冷却、连续 `CFST_SHIM_MAX_RESTARTS` 3 次无效暂停 30 分钟），**不会无限重启**。实测：手动杀掉 shim 后 **25 秒**恢复（`reason=shim-down`）；模拟"端口在听但事件循环卡死"时，两轮探针后自动 `[PROBE]` → `[KILL]` → `[RESTART]` 恢复。另外 shim 自己也有事件循环看门狗：卡死 `CFST_SHIM_LAG_TIMEOUT`（15 秒）会落全线程栈到 `data\shim_proxy.log`（`[LAG]`）再退出(3)，下次再卡直接能看到卡在哪一行。
- **内存泄露取证**：守护每 `CFST_SHIM_SAMPLE_EVERY`（默认 3）轮把 `python / opencode / xray` 的 WS / Private / 句柄数追加到 `data\resource_sample.csv`（>2MB 轮转）。下次再出现"内存一路涨"，直接看是哪个进程、从哪一刻开始涨，不用事后猜。
- **长回答不会在 1 分钟左右被掐断（2026-12-10 修）**：症状是校园网下 opencode 的长回答总在约 58~60 秒处中断、`opencode.log` 报 `Connection lost while reading the response: ECONNRESET`，对话越长越明显。根因是 shim 的管道按**单方向**计时（`PIPE_TIMEOUT=60`），而流式回答在生成期"客户端→上游"整段为零字节，于是 60 秒到点自己把连接关了。现在改成按**整条连接**计时：两个方向都没有字节流动超过 `CFST_PIPE_IDLE_TIMEOUT`（默认 300 秒）才回收，一方结束时只做半关闭、另一方向继续跑。真正的死连接仍会被回收（会打 `[IDLE]`），长流不再被误杀。
- **健康快照明确全失败时不再干等 5 分钟（2026-12-20；同日收紧）**：12-19 两次约 304~307 秒的 `ECONNRESET` 恰好等于 `CFST_PIPE_IDLE_TIMEOUT=300`；当时 `tunnel_health` 已测出当前桶不行（如 `ok=0/30`），但已建立的 opencode 连接仍钉在旧 mux 会话上。现在 shim 每 `CFST_SHIM_HEALTH_REAP_POLL`（5 秒）巡检快照：只有**连续 2 份**新快照都是**全失败/极低成功率**（`CFST_SHIM_HEALTH_REAP_MAX_RATE`，默认 0.0 = 仅 `ok=0/30`；不再用新建连接的 0.8 门控阈值），且连接**经该桶、`CFST_QUOTA_HOSTS`（opencode）、早于快照写入时间、双向静默 ≥ `CFST_SHIM_HEALTH_REAP_IDLE`（60 秒）**时，才断开并记 `[HEALTH-CUT]`；每次回收后同桶冷却 `CFST_SHIM_HEALTH_REAP_GAP`（120 秒）。`pipe()` 每转发一块就刷新连接活跃时间，**仍在流式输出的长回答不会被切**（修复首版 A2 在 70% 快照误切 120 tok/s 长回答，见 Bug #20）。直连（热点）和普通主机不动；`CFST_SHIM_HEALTH_REAP=0` 可关闭。
- **程序启动不再莫名卡 8 秒（2026-12-11 修）**：症状是 Obsidian / Foxit / VS Code 等**首次启动卡 10~25 秒**，再次打开就正常；`data\shim_proxy.log` 里 `[FIRSTBYTE] … 隧道 8s 无响应 → 直连重试` 一天刷出上百条。根因是健康闸 **fail-open**：`quota_active=hk-a` 而 `tunnel_health` 一整天停在 `paused us`（心跳在等 10818 起来），闸门判"未知"后仍然放行隧道，于是每条新连接先等 8 秒首字节才回退直连。现在三处同时收紧：(1) 闸门改 **fail-closed**——未知/过期/桶不符/暂停一律先走直连，并在后台做一次真实 TLS 探测；(2) **桶级熔断**——同一桶连续 3 次首字节超时就冷却 300 秒、结束后半开探测一次，只由首字节超时计数，绝不全局一刀切；(3) 首字节预算 8→2 秒、本地 CONNECT 预算 3 秒。**手动锁定**：`data\proxy_manual` 有效时 AutoDetect 不再按 SSID 改写 `proxy_mode`（日志 `[MANUAL]`）；内容为到期 epoch 秒（`0`/空 = 永久），到期后 `Watch-OpencodeProxy.ps1` 每轮检查并自动删锁、触发 AutoDetect。用 `-Action Lock -Mode ... [-TtlMinutes N]` / `-Action Unlock` 管理。

- **为什么隧道口是 10808、为什么是 mixed**：opencode 是 Bun 编译的原生二进制，`fetch` 认 `HTTPS_PROXY`，但遇到 SOCKS 直接抛 `UnsupportedProxyProtocol`（实测）。而 v2rayN 生成的 inbound 全是 `mixed`（源码 `ServiceLib/Services/CoreConfig/V2ray/V2rayInboundService.cs`），同一端口既说 SOCKS 也说 HTTP，所以**不管当前挂的是 mux 整包配置还是某个普通节点，`127.0.0.1:10808` 都能当 HTTP 代理用**。注意：`Gen-Sub` 里那个 `CFST_LOCAL_HTTP_PORT=10809` 备用口实测**并没有在监听**（v2rayN 对 `ConfigType=Custom` 会按自己的规则重写 `inbounds`，实际只有 10808/10810），别拿它当依赖；另外 shim 的端口也**别贴着 10808 段**——xray 会占 10808/10810/10812 并随 inbound 数量往上漂移，所以默认用 10815。
- **`NO_PROXY` 一定要设**：opencode 的客户端要访问它自己起的 localhost API，被代理掉之后症状是「模型列表 0 条」，看着像代理把程序搞坏了，其实是内部调用被劫持（踩过）。脚本已带上 `127.0.0.1,localhost,::1` 与内网段。
- **手动 On/Off 立刻生效、不用重开终端**：它只改 `data\proxy_mode`，shim 下一条新连接就按新模式走。老的"改了环境变量要重开终端 / 重启服务"这一整套约束随环境变量方案一起作废。
- **换到别的节点/订阅时**：opencode 自动跟着走当前节点，不用做任何事；心跳保活脚本会自己 `[PAUSE]`（否则会白烧那个节点的流量），切回 `CFST-AUTO-mux` 后 `[RESUME]`。
- **实测**：校园网下 `api.opencode.ai` 经隧道 `404/1.4s`（= 到达，只是路径不存在）、`opencode run --standalone -m opencode/deepseek-v4.1-flash-free` 10.1 秒拿到回复。shim 上线后（2026-11-08 热点）：`direct` 模式 `api.opencode.ai 404/1.2s`、`bilibili 200/0.26s`；`proxy` 模式经隧道 `cp.cloudflare.com 204/0.88s`；隧道口指坏时 `[FALLBACK]` 后仍 `204/2.7s`；`Status` 里 `opencode 后台 … 连 shim=2 条 / 直连隧道=0 条` 直接证明服务确实在用 shim，而不是靠"环境变量看起来对了"。
- **副作用要知情**：`HTTPS_PROXY` 是**用户级**变量，会影响所有认代理的程序（curl / npm / python 等）——现在它们统一走 shim，直连/隧道跟着同一份 `proxy_mode` 切换，这通常是好事；而且 shim 在隧道不可用时自动降级直连，所以 v2rayN 没跑也不会把这些程序一起打死。真怀疑 shim 本身出问题时，`-Action Clear` 一键绕过它（顺带清掉全部代理变量）。

**已知不可行的路**（2026-10-31 全部实测排除，别再回头试）：

| 思路 | 为什么不行 |
|---|---|
| ECH 隐藏 SNI | 校园看到 ECH 扩展就丢包，20 次只过 5~6 次，**比明文更差** |
| 换 zone / 换子域名 / `*.workers.dev` | 封锁是 IP 级、对所有 SNI 一视同仁；`pages.dev`、`www.cloudflare.com` 挨够握手次数后一样死；`workers.dev` 在这条线路上直接握不上手 |
| CF 备用端口（8443/2053/2083/2096） | 全部超时，校园只放 443 |
| 心跳直接打自己的源站域名（省出口带宽） | 源站域名命中路由里的**直连**规则，请求根本不进隧道，等于没心跳。想用 `--connect-to` 把目标换成 CF IP 绕过也无效：换成不可路由的 `192.0.2.1` 仍秒回 400，说明 curl 交给 SOCKS5 代理的目标仍是域名（2026-11-07 实测） |
| 用"两轮节点集合 100% 重合"论证没有重连 | 假信号。roundRobin 是确定性的，会话被重建也照样落回同一个 IP，重合率永远 100%。判据必须是连接四元组里的**本端端口**（`mux_health.log` 的 `newconn`） |
| 公共 DoH（1.1.1.1 / 8.8.8.8:443） | 校园内不通（只有 `dns.alidns.com` 可用），任何依赖 DoH 的方案都不可行 |
| Reality 保底 | `38.64.60.x` 在校园内是整 IP 黑洞（境外可达），换端口/协议都无效；拿到干净 VPS IP 前不再讨论 |

TLS 分片、gRPC 在客户端侧同样改不了"握手次数"这个判据，暂不启用。

**A/B 验证**（怀疑又被封时按序做，每步只改一个变量）：

1. `Test-NetConnection <不通的节点IP> -Port 443` → 超时，而同订阅另一个节点通 = 单 IP 阵亡，属正常损耗
2. 从 `data\result.csv` 里抽 20~40 个**从未使用过**的 IP 做 443 连接 → 通 = 出口只拉黑特定 `/32`，不是封段
3. 若未使用的 IP 也大面积不通，才说明真的在封 CF 段，走下面「升级触发条件」

> ⚠️ 不要在流水线里加"生成后用真实 SNI 逐个复核节点"的步骤。那种校验本身就是一次真实握手，虽然单次不触发，但成批复核就是最典型的团灭特征——宁可让用户撞上第一个坏节点由负载均衡切走，也不要主动去碰它。

**2026-10-21 复盘：一次纯粹的配置漂移事故**。用户体感"国庆回来后 IP 被封得越来越快"，实测复盘发现三处改动叠加，全部可以回退：

| 漂移 | 原状（能连续用 6 小时） | 事故态 | 归位 |
|---|---|---|---|
| 节点数 | `$Count = 30`（所有 commit 都是 30） | 未提交改动改成 8 | 改回 30 |
| 客户端分摊 | 30 路负载均衡策略组 | v2rayN 10-11 升级后**策略组被删，无任何组** → 单节点扛全部 | 订阅自动带 `policygroup`（RoundRobin） |
| 换血频率 | 6 小时（或登录时一次） | 10-20 14:46 新建 20 分钟计划任务 | 改回 6 小时 |

教训：**"节点数""客户端是否真的在分摊""换血节奏"三者是乘性关系**，任何一项退化都会把单 IP 负载推到阈值以上；`node_life.csv` 里 10-20 15:06 起的第一波批量死亡，时间点正好是 20 分钟任务上线后的第一轮。



### 三级隔离诊断（节点半死/全死时按序排查）

| 级别 | 动作 | 判读 |
|---|---|---|
| ① IP 层 | `Test-NetConnection <不通节点IP> -Port 443`，再对照一个通的节点 | 不通=TCP 超时 且 同订阅有节点通 → 单 IP 阵亡，重跑 `Main.ps1` 即愈 |
| ② 链路层 | `curl.exe -sk -D - -o NUL -m 10 --resolve <域名>:443:<通的CF IP> -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" https://<域名><path>` | `101 Switching Protocols`=全链路健康；`502` 且 `Server: openresty`=源站段坏（CF 返回的 502 是 HTML，源站透传的 502 常为 text）；`52x`=回源断/证书不匹配 |
| ③ 源站层 | VPS 上 `tail -n 20 <站点error.log>` | `connect() failed (111) upstream:"http://..."`=反代目标地址/端口笔误；`SSL_do_handshake failed ... upstream https`=目标填成了 https；无日志=server_name 没命中该站点 |

### 订阅更新了但内核没换 IP（2026-11-08 定案，必看）

v2rayN 对 `ConfigType=Custom` 的整包配置订阅，**每 30 分钟会把新内容下载进 `guiConfigs\<uuid>.json`，但不会重新应用到运行中的内核**：`binConfigs\config.json` 一直停在旧内容，`xray.exe` 从早上开到晚上都是同一批 IP。

实测证据（2026-11-08）：

| 文件 | 修改时间 | 节点 IP |
|---|---|---|
| `data\surviving_ips.txt`（09:01 生成） | 09:01:36 | A 批 |
| `guiConfigs\<uuid>.json`（v2rayN 已下载） | 10:02:45 | A 批（与台账 30/30 一致） |
| `binConfigs\config.json`（内核在跑） | 08:32:45 | Z 批（与 A 批交集 **0/30**） |

后果有两个，都很隐蔽：

1. **换血形同虚设**：新 IP 进了订阅、也被写进 `burned_ips.txt` 进入冷却，却从没被使用过——冷却池被白白消耗。
2. **心跳判据失明**：`Keep-Mux-Alive.ps1` 早先按 `surviving_ips.txt` 过滤连接，而内核连的是旧 IP，交集 0 → `alive=0`、`newconn` 恒为 0。那**不是"零握手"，是"根本没在数"**。

现在由 `scripts\Reload-Core.ps1` + 提权任务 `CFST-Reload-Core` 兜住：

- `Keep-Mux-Alive.ps1` 每 10 轮（约 5 分钟）比较「`guiConfigs` 里最新 mux 配置」与「`binConfigs\config.json`」的节点 IP 集合，不一致就 `schtasks /run /tn CFST-Reload-Core`；
- 重载脚本**直接重启 v2rayN**（实测 v2rayN 没有内核看门狗：杀掉 `xray.exe` 后 20 秒内不会自己拉起，代理会一直死着），约 8 秒恢复；
- 心跳的判据来源也改成 `binConfigs\config.json`（内核真正在跑的），再也不会因配置漂移而失明。

任务只需注册一次（需要管理员，会弹一次 UAC）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install-ReloadTask.ps1
```

为什么必须提权：v2rayN 由计划任务 `v2rayNAutoRun_*` 以 `RunLevel=Highest` 拉起，普通权限 `Stop-Process` 会被拒绝（"拒绝访问"），杀不掉也拉不起。新任务用 `RunLevel=Highest + LogonType=Interactive`，配 `wscript.exe`（GUI 子系统，无控制台窗口）调 VBS，全程无窗口、无 UAC。

### 升级触发条件

只有当 cfst 在某网络下**存活率崩盘**（约 200 个候选活不到 30 个）才说明该网络真在封 CF 段，按序考虑：非 443 的 CF 支持端口（8443/2053/2087/2096，需同步改 Gen-Sub 端口与 cfst `-tp`）→ CF IPv6 段（`CFST_CIDR_URL` 换 v6 源）→ 纯靠 Reality 保底直连。

注意区分：**个别 IP 阵亡是正常损耗**（它就是被用过的那几个），不是崩盘；判定崩盘看"每轮 30 个能不能凑齐、能撑多久"，数据在 `data\node_life.csv`。

## 排查提示

- **开着代理会不会影响优选测速？**
  - `cfst.exe` 用 Go 裸 TCP 直连 IP:443，**不读取**系统代理 / PAC / `HTTP_PROXY`——v2rayN 的规则模式、全局模式（系统代理）均**不影响**测速结果。
  - 唯一会污染结果的是 **TUN 模式 / 透明代理虚拟网卡**（v2rayN TUN、Clash 虚拟网卡等）：它在路由层劫持所有流量，测速延迟会变成"到代理服务器的延迟"。`Ping-IP.ps1` 已内置代理守卫：检测到默认路由落在 TUN 类网卡时直接 `[ABORT]`，避免无人值守产出失真订阅；确知无碍可加 `-AllowTransparentProxy` 强制继续。日常挂机建议：让 v2rayN 保持**PAC/规则模式**而非 TUN 模式。
  - Fetch 步骤（下载 CIDR 文本列表）会走系统代理，属正常现象，不影响测速。
- `ParseCIDR err invalid CIDR address: <正常IP>`：文件被写入 UTF-8 **BOM**（`EF BB BF`），Go 把它当成了 IP 的一部分。所有 `data\` 下供 cfst.exe / v2rayN 消费的文件必须无 BOM；用 `certutil -encodehex data\ip.txt out.txt` 检查首三字节。
- 控制台中文乱码：`.ps1` 源文件缺少 BOM，PowerShell 5.1 按 GBK 解码所致，与上一条相反——**源码要带 BOM，数据不要**。
- 更多工程约定见 [docs/conventions.md](docs/conventions.md)；各模块细节见 [docs/modules.md](docs/modules.md)；历史故障见 [docs/bugs.md](docs/bugs.md)。

## License

本仓库脚本遵循原项目习惯自便用；`cfst.exe` 版权归 [XIU2](https://github.com/XIU2/CloudflareSpeedTest) 所有。
