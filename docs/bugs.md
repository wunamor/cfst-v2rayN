# 历史 Bug（勿回退）

按发现顺序排列。每条记「现象 / 根因 / 修法 / 教训」。改动相关代码前先扫一遍本文件，很多"优化"都是把已经踩过的坑重新踩一遍。

---

## 1. `ParseCIDR err invalid CIDR address: 8.35.211.0/24`

**根因**：PowerShell 的 `Out-File -Encoding utf8`、`[System.IO.File]::WriteAllText($p,$s,[Text.Encoding]::UTF8)` 以及 `New-Item` 默认都会写入 **UTF-8 BOM (EF BB BF)**。Go 的 `net.ParseCIDR` 把 BOM 当作 IP 的一部分，报错的其实是"隐形 BOM + 正常 IP"。

**修法**：**所有供 `cfst.exe` / v2rayN 消费的 data 文件，一律用无 BOM 编码器写入**：

```powershell
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($path, ($lines -join "`n"), $utf8NoBom)
```

**验证**：`certutil -encodehex data\ip.txt` 首三字节不得是 `ef bb bf`。

**教训**：**脚本源码要 BOM，输出数据不要 BOM**，两者方向相反，别记反。

## 2. `cfst.exe` 执行完要求"按下回车键"，阻塞 Main 后续步骤

**根因**：cfst.exe v2.3.5 结尾固定调用 `fmt.Scanln` 等待回车；`Start-Process -NoNewWindow` 会继承控制台 stdin，照样卡住。

**修法**：`'' | & $exePath ...` —— 用管道向子进程 stdin 喂一个空行，`Scanln` 立即返回，进程退出；`&` 本身同步等待，保证串行（cfst 完成后才走后续逻辑）。**不要用 `Start-Process -Wait`，也不要用 `ReadToEnd()`**（输出重定向会死锁）。

## 3. 控制台中文乱码

**根因**：`.ps1` 源文件被保存为"无 BOM 的 UTF-8"，Windows PowerShell 5.1 会按 ANSI(GBK) 解码源码导致乱码。

**修法**：**所有 `.ps1` 源文件必须保存为"带 BOM 的 UTF-8"**（与 data 数据文件相反）。脚本内的输出信息避免使用 emoji（GBK 码页下必花屏），统一改用 `[OK]` / `[FAIL]` / `[RUN]` / `[DONE]` / `[ABORT]` 标记。

## 4. 代理（TUN 模式）污染优选测速

**分析**：`cfst.exe` 用 Go 裸 TCP 直连 `IP:443`，**不读取**系统代理 / PAC / `HTTP_PROXY` 环境变量，因此 v2rayN 的规则模式、全局模式（系统代理）都不影响测速。唯一例外是 **TUN/透明代理虚拟网卡**（v2rayN TUN、Clash TUN 等），它在路由层劫持全部流量，使测得的"延迟"实为到代理服务器的延迟，无人值守时会静默产出失真订阅。

**修法**：`Ping-IP.ps1` 开头有"代理守卫"——检查默认路由 `0.0.0.0/0` 所在网卡是否为 TUN 类（`InterfaceDescription`/`Name` 匹配 `wintun|utun|tap|tun`），命中即 `[ABORT] exit 1`；确知无碍可加 `-AllowTransparentProxy` 强制继续。系统代理仅打 `[INFO]` 提示不拦截。

日常挂机建议 v2rayN 用 PAC/规则模式而非 TUN 模式。Fetch 步骤走系统代理下载 CIDR 文本属正常，不影响测速。

## 5. `ConvertTo-Json` 把 `Get-Content` 的附加属性一起序列化，计划任务内存涨到 10 GB 且永不结束

**现象**：计划任务跑到 Gen-Sub 后不退出，`powershell.exe` 单核 100%、内存一路涨到 10 GB，订阅与台账都停止更新，且**没有任何报错**（无人值守时完全静默）。

**根因**：`Get-Content` 返回的字符串带 `PSPath` / `PSDrive` / `Provider` 等 **PSNoteProperty**。把它塞进 `ConvertTo-Json` 时，PowerShell 5.1 会把这些属性**连 PowerShell 自身的程序集元数据一起递归序列化**——实测单个 outbound 从约 700 字节膨胀到 **2.25 MB**（JSON 里能看到 `System.Management.Automation.dll`、`ModuleVersionId` 等），30 个 outbound 的整份配置序列化 CPU 打满、内存 GB 级增长且长时间不返回。

**修法**：拼 JSON 的数据一律用**干净字符串**——`Get-Content ... | ForEach-Object { $_.Trim() }`（`.Trim()` 返回新实例、不带附加属性），关键字段再 `[string]` 强转兜底；并在 `Gen-Sub.ps1` 里加体积守卫（单个 outbound > 4000 字符、或整份 > 200000 字符、或含 `PSPath` 即 `[FAIL] exit 1`），把"静默卡死"变成"立刻失败"。

**排查手段**：`ConvertTo-Json -InputObject <单个对象> -Compress` 打印长度，正常 < 1000；异常时把前 700 字符打出来就能看到 `PSPath`/`PSDrive`。

**注意**：pwsh 7 不复现（序列化规则不同），**必须用 `powershell.exe` 5.1 验证**——计划任务跑的就是 5.1。

## 6. 心跳日志报 `ok=1/30`，其实 29/30 成功——两处输出污染把"成功"读成"失败"

**现象**：`Keep-Mux-Alive.ps1` 在校园网里每轮 `ok=1/30`、轮轮撞 `--max-time`，`backoff` 一路涨到 8，看起来像"心跳方案根本跑不通"。差点据此否掉整个方案。

**根因 A**：curl 的 `-o` **只对它后面紧跟的那一个 URL 生效**。`-o NUL` 只写一次 + 30 个 URL 时，后 29 个的响应体（源站那句 `handshake error: bad "Upgrade" header`）全吐进 stdout，和 `-w` 的状态码粘成一行，于是"整行等于 400"的匹配只有第一行命中。

**根因 B**：`Start-Process -ArgumentList` 在 PowerShell 5.1 下**不会给含空格的元素加引号**，`-H 'Connection: close'` 被拆成 `-H Connection:` 加一个位置参数 `close`，curl 把 `close` 当成第 4 个 URL（症状是结果里凭空多一行 `000`）。

**修法**：每个 URL 前面各配一对 `-o NUL`；参数里有空格就用显式双引号包起来，或改用 `& $exe $args`（调用操作符会正确引用）。

**连带教训**：`newconn` 这类"判据型计数"必须能自证真伪。修完后同一批连接连续 26 轮 `newconn=0`，才确认之前是统计错、不是链路坏。另外指纹表**只能在节点集合真的变化（换血）时清空**，无条件按轮次清会重新计入同一批连接，造出 `newconn=30` 的假重连。

## 7. v2rayN 更新了订阅，内核却一直在跑旧 IP —— 6 小时换血形同虚设

**现象**：`data\surviving_ips.txt` 09:01 换血、`guiConfigs\<uuid>.json`（v2rayN 下载的配置）10:02 已经是新 IP 且与台账 30/30 一致，但 `binConfigs\config.json`（内核实际在跑）停在 08:32、与台账交集 **0/30**；`xray.exe` 从 08:32 起就没换过进程。

**根因**：v2rayN 对 `ConfigType=Custom` 的整包配置订阅，**只把新内容写进 `guiConfigs`，不会重新应用到运行中的内核**。日志里三次 `Execute update subscription` → `Update subscription end`，但只有第一次顺带重载了内核。

**后果**：新 IP 进了订阅、也被记进 `burned_ips.txt` 冷却，却一次都没被使用 → 冷却池每天白烧 3/4。

**修法**：`scripts\Reload-Core.ps1` 做漂移检测并**重启 v2rayN**（提权任务 `CFST-Reload-Core`），由 `Keep-Mux-Alive.ps1` 每 10 轮触发。详见 `modules.md`。

**教训**：**判据必须来自"内核实际在跑的东西"**。同一处 bug 还让心跳的 `alive`/`newconn` 恒为 0（按台账过滤连接），看起来像"零握手"其实是"根本没在数"——`newconn=0` 只有在 `alive>0` 时才有意义。

**排查手段**：`guiConfigs\*.json`、`binConfigs\config.json`、`data\surviving_ips.txt` 三者的节点 IP 集合与修改时间对齐一遍，一眼看出断点在哪一环。

## 8. 用"改环境变量 + 重启服务"做网络自动切换，赢不了进程环境的竞态

**现象**：守护日志 14:00:19 明明写了 `[RESTART] opencode 后台服务：ok（pid 26244 → 23712）`，但 14:12 实测活着的 `serve` 是 pid 22804（**ppid=6324**，即那个 13:59:24 就启动的 opencode 客户端），它的 `HTTPS_PROXY` 还是校园时代的 `127.0.0.1:10808`，且真有 2 条连接到 10808 —— 切到热点后照样绕隧道。

**根因**：进程环境在**启动那一刻定格**。守护改完 `HKCU\Environment` 去重启服务，但一个切网前就存在的客户端会按自己的旧环境把服务重新拉起来，谁赢看时序。重启只是缓解，不是消除。

**修法**：**环境变量不再随网络变化**。`HTTPS_PROXY` 永久指向本地 `Proxy-Shim`，切换只写 `data\proxy_mode` 一行文本；shim 逐条连接决定直连还是转隧道。竞态从根上消失，也不再需要重启 opencode。

**附带收获**：v2rayN 没起来时 shim 自动降级直连（`[FALLBACK]`），比原来"判定走隧道但端口没监听就 `exit 2` 干等 30 秒"更稳。

**遗留教训**：`-Action Clear` 保留为逃生口；另外**别在会话里跑会重启 opencode 后台服务的命令**——它会连带打断当前 shell，实测迁移时就是这样中断的（改动其实已经落盘，先查 `HKCU\Environment` 和 shim 端口再决定要不要重跑）。

## 9. 隧道"端口活着、CONNECT 也回 200"，但一个字节都不回 —— 开 v2rayN 就访问不了

**现象**（2026-11-12）：校园网下开着 v2rayN（mux 配置）时 opencode 完全不可用，关掉 v2rayN 立刻正常。心跳日志给了硬证据：`[RESUME]` 之后 4 分钟内**一条 `[OK]` 都没有**（脚本每 10 轮写一行，连 10 轮都没跑完 = 每个请求都在撞 25s 超时），而同一时段 shim 正把 `opencode.ai` 的连接一条条交给隧道。

**已排除的嫌疑**：30 个节点 IP 的 TCP 全通、TLS 也握得上（只是慢：握手 2.6~3.7s、吞吐 23KB/s，直连同一服务 55KB/s；TCP 只要 0.8ms —— 校园网有 SYN 代理在本地代答）；经 CF 边缘访问源站 WS 升级返回 101（源站活着）；台账与内核配置 30/30 一致；`TunModeItem.EnableTun=False`。

**缺口在 shim**：它只在**隧道端口连不上**时降级直连，而"端口活着但不干活"时照样把连接交出去，然后 `pipe` 的 60 秒超时才收尸 —— opencode 自己 10s 就超时了。**`proxy` 模式的原语义是"无条件塞进隧道"，而校园网隧道是"时好时坏"，不是"要么通要么断"。**

**修法**：两道闸（`CFST_TUNNEL_HEALTH_MIN_RATE` / `CFST_TUNNEL_HEALTH_MAX_AGE` / `CFST_TUNNEL_FIRSTBYTE_TIMEOUT`），后来演化成 `modules.md` 里的三闸体系。两道闸都是"读不到/过期/心跳暂停就放行"，只在有实测证据时降级。

**教训**：**"端口在监听"不等于"链路能用"**。隧道可用性只能看心跳成功率或实际打开网页；而 shim 这种"唯一出口"组件必须在**单连接级别**也有超时兜底，不能只依赖统计口径。

## 10. `opencode.ai` 两条 A 记录一活一死，Python 恰好把死地址排在第一位 —— 直连请求全变 502

**现象**（2026-12-05，热点和校园网都复现）：`data\proxy_mode=direct` 时 `opencode.ai` / `models.opencode.ai` 一律超时或 502，`shim_proxy.log` 里连续出现 `[ERR] opencode.ai:443 [direct] TimeoutError`。但同一台机器手动 `curl` 同一域名有时又通，看起来像"时好时坏"。

**根因**：`opencode.ai` 的 A 记录一条通（0.2s）、一条本网整段黑洞（TCP 直接超时），而 `getaddrinfo` 返回的顺序**死地址在前**。旧 `connect_direct` 就是 `asyncio.open_connection(host, port)`：按序试，第一个地址吃掉全部 15 秒预算，第二个根本没机会试 → 必然 `TimeoutError`。

**修法**：`connect_direct` 改成**把所有解析出的地址并发连**（`CFST_ADDR_CONNECT_TIMEOUT` 3s/地址，先连上者胜），并把连败 2 次的 `(域名,IP)` 记 10 分钟冷却、排序时挪到最后。实测：死地址恰好 3.0s 放弃、活地址 0.2s 连上，`opencode.ai` 直连从"必超时"变成 200/2.0s；`direct` 模式下黑洞边缘还会触发 `[FALLBACK] 直连不可用 → 隧道`，说明对称回退也生效。

**判据教训**：**"域名解析出多个地址"不等于"其中任一可用"**，遇到"连不上"先分辨是"目标被封"还是"挑错了地址"。验证手段：逐地址 `_connect_one()` 计时（死的应恰好等于 3.0s）、再打印 `getaddrinfo` 的原始顺序。

## 11. 香港源站被 1Panel WAF 拦成 403「网站不存在」，看着像源站挂了

**现象**（2026-12-05）：源站 nginx 手工加的 vhost 正常，`curl` 直连 443 却回 **403**，body 是 `1pwaf` 的 `unknown.html`（标题「网站不存在」）；一度怀疑 sing-box / `proxy_pass` 配错。

**根因**：1Panel WAF 按 nginx `$server_name` 去 `1pwaf/data/conf/sites.json` 查站点，查不到就套 `unknownWebsite` 规则直接 403。手工写进 `conf.d` 的 vhost 不会自动登记到 WAF 的站点表。

**修法**：`sites.json` 追加站点条目（`key`/`domains`/`host`），并建 `1pwaf/data/sites/<域名>/`（从现有站点复制 `config.json` + `rules/`）。1Panel 重写站点列表会冲掉这些条目，故用 `ensure-waf-site.py` + `cfst-hk-waf.timer`（60s，仅变更时 reload）自愈。

**判据教训**：**源站 4xx 先分清是"应用回的"还是"WAF 回的"**——看响应体是不是 `1pwaf` 的 HTML、看 `1pwaf` 日志，比盯着 sing-box 配置猜快得多。另：`return 404` 在 rewrite 阶段短路、不触发 WAF，所以"某 path 正常、某 path 403"不是 path 写错。

**环境备忘**：1Panel 容器 `1Panel-openresty-vo9N`（host 网络），reload 用 `docker exec 1Panel-openresty-vo9N nginx -s reload`；reload 对新增条目生效，删除需 restart 容器。

## 12. shim 端口在监听、日志一行不写、客户端 ECONNREFUSED —— 事件循环卡死 3 分钟

**现象**（2026-12-05 17:03）：VSCode 一次打进来 13 条 CONNECT 之后，`data\shim_proxy.log` 到 17:03:12 就再无新行；17:03:45 opencode 报 `Failed to fetch models.dev ... ECONNREFUSED`；10815 全程处于 LISTEN，`Watch-OpencodeProxy` 每 10 秒的端口检查一直判"健康"，直到用户手动杀掉 python 才恢复。

**根因（现象已定位，当时的调用栈没抓到）**：**`ECONNREFUSED` 而不是 timeout，是 accept 队列被打满、事件循环不再 accept 的典型表现**；只有同步阻塞能让整个循环连一行日志都写不出来。旧实现热路径上有三处可疑同步调用：每条连接 `write_log` 都 `os.path.getsize` + `open/append/close`（且 `_rotate_log` 在锁外）、`print(flush=True)` 写隐藏控制台、每连接 `stat/open` 三个状态文件。

**修法**：日志改队列 + 后台线程；热路径 `print` 收进 `CFST_SHIM_VERBOSE`；加事件循环延迟看门狗（`[LAG]` 落全线程栈后 `os._exit(3)`）；看护改**功能探针**并带重启节流；并发上限 + DNS 缓存 + `await wait_closed()`。详见 `modules.md`。

**判据教训**：**"端口在监听"不等于"能干活"**。端口级检查对"accept 队列打满"完全失明；能证明链路活着的只有"发一个请求、限时等回包"。

**取证**：`data\shim_restart.state` 记重启预算，`data\resource_sample.csv` 每 30 秒记一次 python/opencode/xray 的内存与句柄，`[LAG]` 段落里带卡死瞬间的完整线程栈。

## 13. 流式回答每隔约 1 分钟被"断开"——其实是 shim 按单方向空闲把长连接掐了

**现象**（2026-12-10）：校园网下 opencode 的长回答总是在约 58~60 秒处中断，`opencode.log` 报 `Failed to drain Session / AI.Error: Connection lost while reading the response: ECONNRESET`；对话越长越明显。

**根因**：`pipe()` 里 `forward()` 每次 `src.read()` 都套了 `PIPE_TIMEOUT=60`，且 `asyncio.wait([t1,t2], FIRST_COMPLETED)` 让**任一方向结束就拆掉两边**。流式响应的真实形态是"客户端只在传请求体时说话，之后整段生成期客户端→上游零字节"，于是 60 秒到点，t1 超时返回 → 正在吐 token 的 t2 被 cancel → 两条 socket 一起 close。

**判据**：本地起一个"回响应头后每 2 秒吐 1 字节、共 90 秒"的端点，经 shim：**旧代码 59.99s 断、只收到 29/45 字节（exit 18）**；同一测试绕过 shim 直连则满 90s。

**修法**：空闲判定改成**整条连接**——每读到一块更新 `last_activity`，`monitor()` 每 15 秒检查，双向合计空闲超过 `CFST_PIPE_IDLE_TIMEOUT`（300s）才回收并记 `[IDLE]`；一方 EOF 用 `write_eof()` 做**半关闭**。实测新代码同一 90 秒流满 90.03s/45 字节 exit 0。

**教训**：**"一个方向安静"不等于"连接死了"**。流式/长轮询/WebSocket 天生是单向长静默；任何按方向计时的心跳或超时，都会系统性地砍掉长回答，而且表现为"对端重置"，最容易误判成网络封锁。

## 14. 程序首次启动莫名卡 8~25 秒 —— 健康闸 fail-open，让每条新连接先等满首字节预算

**现象**（2026-12-11）：校园网下 Obsidian / Foxit / VS Code 等**首次启动卡 10~25 秒**，再开就正常；`data\shim_proxy.log` 当天已有 **163 条** `[FIRSTBYTE] … 隧道 8s 无响应 → 直连重试`。当时 `proxy_mode=proxy`、`quota_active=hk-a`，而 `data\tunnel_health` 从早上起一直是 `0 0 0 paused`（心跳在等 10818 起来，整天没测过 hk-a）。实测首字节：hk-a 9.0s、hk-b 8.3s、us 超时，而**直连 0.32~0.76s**。

**根因**：健康闸 **fail-open**——快照桶不符 / `paused` / 过期都返回"可用"，于是每条新连接先把客户端首包交给隧道、等 8 秒首字节超时才回退直连。程序启动要开多条连接，叠加起来就是 10~25 秒。

**修法**：闸门改 **fail-closed**（快照缺失 / 桶名不符 / `paused` / 超 10 分钟未更新 / 无成功样本 / 成功率低 → 先走直连并记 `[GATE]`，同时节流 60 秒触发后台真实探测）；桶级熔断；首字节预算 8→2 秒；新增 `CFST_TUNNEL_CONNECT_TIMEOUT`（3 秒）；`data\proxy_manual` 手动锁定。实测 `[FIRSTBYTE]` 计数 163→163（0 新增），隔离实例造死桶：3 次超时后熔断，第 4 条 **0.31s** 直连。

**教训**：**"没测过"不等于"可以用"**。健康快照的价值在"有证据"；没有证据时最便宜的动作是走那条已知能用的路。同理，**快照桶不符就不能套用**——它写的是 us，对通往 hk-a 的链路一无所知。

**附带更正**：`.env` 里的 `CFST_*` 对 shim **是生效的**（文件头 `_load_dotenv` 会加载），早前"shim 不读 .env"的判断作废。

**后来的回退**：这条 fail-closed 在"额度主机"上被推翻（见 #15 / #16）——对 `CFST_QUOTA_HOSTS` 命中的目标，证据缺失时仍应优先隧道，因为直连那条腿的额度已经耗尽。非额度主机保持 fail-closed。

## 15. 「免费额度用完」后关窗口没用：老连接不会自己换出口，而 bucket 只在建连那一刻读一次

**现象**（2026-12-13）：热点下 opencode 反复报 `Free usage limit reached`（429，`retryAfterMs`≈12h44m，对应次日 08:26 重置）；关掉窗口新开一个，8s / 5s 后照样 429。但同一会话里紧接着的请求又能成功，把 `data\quota_active` 改成 `hk-a`/`hk-b` 也毫无变化。

**根因（三件叠在一起）**：

1. 本机只有一个常驻 `opencode.exe serve --service`（监听 `127.0.0.1:28894`），所有 TUI 只是它的客户端，**模型请求由那个 serve 发出**，关窗口不产生新连接。
2. shim 逐连接决定出口，`read_quota()` / `read_mode()` 只在建连那一刻读一次，**已建立的连接永远不会迁移**——切桶的探针是新进程（=新连接）所以"切换成功"，用户窗口的老连接照旧 429。
3. `proxy_mode=direct` 时 bucket 根本不参与决策，这就是"切了 `quota_active` 不生效"。直连出口在**运营商 CGNAT 的 IPv4**（整池共用）与**设备独享 IPv6** 之间随机跳；最自洽的解释是"额度按出口 IP 计 + 双栈随机出口"。

**修法**：`data\shim_recycle` 回收信号（`Watch-Quota` +1，shim 每 5s 比对，变了就断开全部已建立连接）；`CFST_EGRESS_FAMILY`（auto/ipv4/ipv6）+ 回收时翻转优先族；`CFST_LOG_PEER_HOSTS` 打 `peer=`。

**实测**：注入假额度错误 → `[RECYCLE] 序号 -> 5` → shim 5 秒内 `关闭 10 条已建立连接` + `优先出口族 ipv6 -> ipv4`；再回收一次翻回 ipv6。防抖连打 4 次，第 4 次记"10 分钟内已回收 3 次，跳过"。

**假设已证实（受控 A/B）**：额度**按出口 IP 计**。同一时刻、同一条 `opencode run` 请求形状：`us` 3/3 ok → `hk-a` 3/3 429 → 回 `us` 2/2 ok → `hk-b` 3/3 429。且**修好闸门后重测，`hk-a` 经隧道 3/3 ok**——上一轮那两个 429 是被闸门推去直连造成的假数据。三个桶各自独立计数，校园网**直连出口的额度已耗尽**。

**由此暴露的两个真凶**：

1. **健康闸把"没测过"当成"坏了"，而"退路"直连恰恰是没额度的那条**。三次"切桶无效"全是这个分支，而**同一秒**的 `[GATE] probe` 对同一个桶返回 `TLS ok`。→ 闸门改三态 + 按主机类型分退路。
2. **`Test-HealthTracking` 守卫把唯一的自救路径关掉**。心跳一因切网抖动停在 `paused`，它就 `[SKIP]` 不切桶，于是"额度错误 → 只回收不切桶 → 继续 429"死循环。→ 降级成 `[WARN]`，归因改看三样硬证据，不可归因的失败不进黑名单。
3. 附带修掉一个自己造的坑：`Ensure-HkTunnel` 原来每次切 HK 桶都 `-Restart`，冷启动 3 秒后的探针撞上 `[FIRSTBYTE]` 超时 → 把好桶判成"仍然耗尽"。现在**端口在监听就不重启**。

**别把 `ipv4` 当"更安全"**：热点直连下它恰恰钉在共享 CGNAT 上，而设备独享的 IPv6 反而干净。

**教训**：**"进程重启 / 窗口重开"不等于"连接重建"**。判断某次改动是否生效，要看"实际在用的那条连接"（本端端口 / `peer=`），不是看进程新不新。另外，**任何"逐连接读配置"的组件都缺一个"主动作废已建立连接"的动作**——配置改了、老连接不动，就是"改了没效果"。

## 16. 明明还有额度却报 429 —— 首字节超时把额度主机静默改道到"额度已耗尽"的直连出口

**现象**（2026-12-14）：额度是有的（08:26:58 起直连刚恢复、hk-a/hk-b 经各自隧道也都通），opencode 仍在 **08:19:48** 和 **08:22:32** 报 `Free usage limit reached`。两条的 `retryAfterMs` 分别指向 ~09:24 / ~09:23，而 12-13 那批全部指向 12-14 08:26 —— 两组窗口不同 ⇒ 两次 429 来自**不同的出口 IP**，不是"额度真的用完了"。

**根因**：闸二 `[FIRSTBYTE] opencode.ai:443 隧道 5s 无响应 → 直连重试` **无条件**把请求改道直连。而免费额度按**出口 IP** 计（`[GATE] probe` 同一秒对同一个桶返回 TLS ok，说明隧道是好的），校园网直连出口那一刻额度已耗尽 ⇒ 本来有额度的请求拿到 429 ⇒ `Watch-Quota` 以为"这个桶耗尽了"再换一轮桶，白烧一次。

**证据**：当天 2/2 条 429 都出现在该日志之后 2~3 秒（08:19:45→08:19:48、08:22:30→08:22:32）；近 25 条可归因 429 里 **9 条出自 `[FIRSTBYTE]`**、16 条出自 `[gate->direct]`/`[break->direct]`。PDF 时段 21 条 CONNECT 里 3 次 FIRSTBYTE（14%），另一个会话时段 17 条 0 次 —— 与会话目录/模型/订阅无关。

**修法（S1+S2+S0）**：

1. **闸二按主机分路**——额度主机首字节超时先在**同一个桶**重开一条隧道连接、重放首包（`[FIRSTBYTE-RETRY]`，默认 1 次 × 3s；换连接 = 换 mux 会话/节点，成功率远高于直连，且 5s+3s+3s≈11s 仍压在客户端等待预算内）；全部失败才 `[FIRSTBYTE-DIRECT]` 兜底直连。普通主机维持"立刻直连重试"。
2. **熔断计数只算"重试全失败"**，且 `CFST_BREAK_QUOTA_TRIAL_GAP`（30s）内额度主机在冷却期仍放 1 条**真实**隧道试验（`[BREAK-TRIAL]`，失败不改冷却）——避免遥测域名的偶发超时把桶打成熔断，也避免已恢复的桶被 300 秒硬冷却关在门外。
3. **可观测性**：`_active_pairs` 从 `set[tuple]` 改成 `dict{client_writer: upstream_writer}`（首字节闸换 socket 后 `[RECYCLE]` 关的必须是活连接）；直连日志补 `local=<本机源地址>`。

**教训**：**"隧道慢了一拍"不等于"该走直连"**。两条路的额度状态不同时，回退目标必须是"有额度的那条"；同理，**熔断的判据要排除非额度主机的偶发噪声**，否则一个遥测域名就能把整个桶打成"不可用"，反而把额度主机推向必然 429 的出口。
## 17. "HK 明明还有额度却报限额" —— 心跳静默死亡后，HK 隧道 9 小时没换血

**现象**（2026-12-16）：opencode 每隔一阵报一次 `Free usage limit reached`，但同一时间手动请求又正常；用户在 HK 源站上实测**额度还在**。本地时间 13:47 / 16:22 / 16:23 / 18:51 / 19:03 ×2 / 19:10 / 19:13 共 7+ 次额度错误。

**逐条对账**（每条 429 前面都是"被改道直连"，每次成功前面都是"同桶重试成功"）：

| 时刻 | shim 记录 | 结果 |
|---|---|---|
| 19:02:18 / 19:06:42 / 19:11:11 | `[FIRSTBYTE-RETRY] … 隧道重试成功` | 正常 |
| 19:03:13 | `[FIRSTBYTE-DIRECT] bucket=hk-a … 直连重试` | 19:03:51 429 |
| 19:10:16 | `[FIRSTBYTE-DIRECT]` | 19:10:19 429 |
| 19:12:28 / 19:13:29 | `[CONNECT] … [direct]` | 19:13:31 429 |

实测（每桶 3 次 `cp.cloudflare.com/generate_204`）：

```
hk-a (10818) : 超时 9.0s | 超时 9.0s | 超时 9.0s
hk-b (10828) : 超时 9.0s | 超时 9.0s | 204 2.0s
us   (10808) : 204 1.6s  | 204 1.2s  | 204 1.2s      ← 但 us 额度已用完
```

**根因（三层叠加）**：

1. **`Keep-Mux-Alive.ps1` 在 11:20 左右静默死亡**，且**没有任何看护**。`data\tunnel_health` 停在 11:20:00、`mux_health.log` 最后一行 `11:12:17 round=520`，此后 8 小时无输出、无报错、无窗口——因为脚本 `$ErrorActionPreference='Stop'` 却没有 `trap`，而它是被 `wscript.exe` 隐藏拉起的（无控制台、stderr 不落盘），任何一次异常都会让它整体消失且不留痕迹。
2. **HK 桶的配置漂移检测就在这个死掉的循环里**。`data\xray_hk_config.json` 15:05:28 已被换血重写，而 HK 的 xray 进程 10:13:34 起再没重载过——实测它当时只维持 3 条到边缘的连接，**0 条**在 15:05 的新列表里（全是 10:13 那批已烧掉的 IP）。于是 HK 通道事实上不通，**跟 HK 有没有额度无关**。
3. 隧道每条连接首字节超时 → 闸二同桶重试也失败 → **兜底直连**。而校园网直连出口（以及 us 桶）的免费额度已耗尽 ⇒ 有额度的请求拿到 429，`Watch-Quota` 再据此换桶（19:01 hk-b → 19:03 us → 19:03 回滚 hk-a），每一次切桶 + 回收又多制造约 30 次握手，雪上加霜。

**次生缺陷（同一次排查里挖出的三条）**：

- `Get-NextBucket` 在其余桶都进了失败表时会**回绕返回当前桶自己**，日志表现为 `[TRIGGER] 额度耗尽：hk-a -> hk-a`——出口没变，却照样"回收连接 + 做探针"，白烧握手还刷掉冷却。
- 没有可用候选时仍执行连接回收（`[ABORT] 所有桶本轮都探针失败` 分支），同样是"出口没变却重连"。
- `us` 已确认耗尽，但轮换每次都拿它做一轮探针（19:03:52），拖慢自救。

**修法**：

1. `Keep-Mux-Alive.ps1` 加脚本级 `trap`：异常写 `data\keepalive_crash.log`（含脚本行号 + `ScriptStackTrace`）+ `mux_health.log` 一行，>1MB 轮转；连续 20 次才放弃并留下原因。**不再静默死亡**。
2. HK 漂移检测抽成 `Update-HkTunnelIfDrifted`，在**暂停分支的 `continue` 之前**也调用（每 300s 一次）。理由：hk-a/hk-b 走本机独立 xray，**与 v2rayN 挂哪个节点、是否在热点无关**；原结构下心跳一暂停 HK 隧道就永远不重载。注意函数内改写主循环变量必须用 `$script:nodeIps` 等前缀——裸赋值只作用于函数局部作用域，会让判据悄悄失真。
3. `Watch-OpencodeProxy.ps1` 增加心跳看护（每 `CFST_KEEPALIVE_CHECK_EVERY` 轮）：判据是**心跳进程在不在**（不是快照新不新——心跳被守卫暂停时进程仍活着并每 60s 写 `paused`），`proxy_mode` 明确为 `direct` 时不动手，拉起走 `Start-KeepAlive.vbs`；带 `CFST_KEEPALIVE_RESTART_GAP`（300s）/ `MAX_RESTARTS`（3）/ `GIVEUP`（1800s），状态落盘 `data\keepalive_restart.state`。`CFST_KEEPALIVE=0` 时看护自动失效。
4. `Get-NextBucket` 永不返回 `$Current`、并跳过 `CFST_QUOTA_SKIP_BUCKETS`；无候选时不做连接回收；`-Status` 与 `[START]` 都打印跳过名单。

**验证**：重启 HK 隧道后 `hk-a` 3/3 通（2.0~2.8s）、`hk-b` 恢复，`opencode.ai/zen/v1/models` 经 10818 = **200/3.0s**，且 HK xray 在连的 4 条边缘**全部**属于 15:05 的新列表。

**教训**：

- **"没有报错"不等于"还活着"**。隐藏启动 + 无 stderr 落盘的常驻脚本，死了就是无声无息；任何承担"周期性维护"职责的常驻进程都必须有**外部**看护，不能指望它自己报告死亡。
- **一个进程兼两职就是单点**：心跳既管保活又管 HK 重载，于是它一死，"HK 不换血"这个故障会伪装成完全不相关的"额度问题"。判据链条上每一环都要能独立验证（本次是靠"xray 实际在连的 IP ∩ 新 surviving = 0"定案的，不是看日志）。
- **额度类故障先问"这条连接到底从哪个 IP 出去"**，再谈额度。`local=` / 出口 IP 比对是唯一可靠归因。

## 18. 链路故障被翻译成"额度用完" —— 兜底直连 + 不落盘的失败知识 + mtime 假阳性

**现象**（2026-12-16 → 12-17 复盘）：HK 源站上实测**还有额度**，但 opencode 一会儿正常、一会儿报 `Free usage limit reached`。面板文案完全是"额度没了"的样子，没有任何网络错误提示。

**这不是显示问题，是三层缺陷叠加**：

1. **兜底直连会把链路故障"翻译"成额度应答。** 实测校园网那条直连腿**能到达网关**：

   ```
   curl -4 --noproxy '*' https://opencode.ai/      -> 200 / 2.05s
   curl -4 --noproxy '*' https://api.opencode.ai/  -> 200 / 0.92s
   ```

   所以 429 是网关**真的**回了一个额度错误——但回话的是直连出口（共享 CGNAT，`local=172.53.46.122`，156 次），不是我们想用的隧道出口。"能拿到额度文案"从此不能当成"隧道桶没额度"的证据。

2. **失败知识只存在内存里。** `$failedBuckets` 是普通 hashtable，守护重启即清零 → 已确认耗尽的 `us` 又被当候选试了一遍。人工写死 `CFST_QUOTA_SKIP_BUCKETS=us` 能治标，但要把"额度刷新"也变成人工负担——不是解法。

3. **额度重置时刻不可得。** 把当前 30MB opencode 日志（跨 2026-09-02 至今）翻遍：95 条额度错误里 `retryAfterMs` / `reset at` / `resetAt` / `nextReset` **全部 0 命中**，唯一 18 次出现的 `20:29` 是无关的日志时间戳。面板那句"They reset at 20:29"是 TUI 渲染，不落盘；`/zen/v1/models`、`api.opencode.ai` 也**没有任何** `x-ratelimit-*` / `retry-after` 响应头。顺带修正一条我自己在排查中得出的假结论：用 `[regex]::Escape()` 配 `-SimpleMatch` 会把空格转成 `\ `，导致所有多词关键词**必然 0 命中**——差点把"确实没有重置时间"误判成"检索没做对"。

**修法**：

| # | 改动 | 要点 |
|---|---|---|
| 1 | 出口池落盘 `data\egress_pool.json` | Gen-Sub 每轮产出，带 `generation`；成员含 port/owner/edge_count/egress_ip/colo（egress 由 cloudflare trace 白拿，实测 `us=LAX / hk-a=HKG / hk-b=HKG`）。消费者比对 gen，不再各自抄一份端口表 |
| 2 | 失败知识持久化 `data\egress_ledger` | `E|member|kind|until|step|marked|reason`，`kind` 严格二分：`quota`（可归因的额度耗尽）/ `route`（链路不可达） |
| 3 | 退避阶梯 + 学重置时刻 | `8h → 4h → 2h → 1h → 45min 地板`；每次复探成功存一个 `R|member|epoch` 样本，攒够 2 个就用中位数小时做"锚点复探"（跳过阶梯）。**不硬编 0 点或 8 点**——没有官方依据 |
| 4 | 两类失效分两种成本 | `quota` 复探才花 1 次模型请求；`route` 复探只查端口 + cloudflare trace，**零额度成本** |
| 5 | `CFST_QUOTA_DIRECT_FALLBACK=auto` | 额度主机只有在"至少一条直连腿没被台账标 quota"时才允许兜底，否则快速失败并打 `[NO-EGRESS]`。直连腿**发现式注册**（实测校园网无全局 v6 地址、无 `::/0` 路由 → 只有 `direct-v4`），不硬编两条 |
| 6 | `-Ensure` 用**内容哈希**而非 mtime 判漂移 | 见下方实测教训 |
| 7 | 台账防死锁 | 候选全被台账挡住时第二轮忽略台账；`Get-NextBucket` 仍绝不返回当前桶 |

**顺手抓到的 mtime 假阳性**（同一根因链上的第二个成本）：

```
08:15:20  Gen-Sub 重写 xray_hk_config.json（边缘 IP 集合没变）
08:16:34  心跳的 Test-HkDrift（配置 mtime > 进程启动）判定漂移 → 重启 HK xray
08:40:20  mux_health: round=70 newconn=36      ← 这次重启的账单
```

`-Ensure` 改为比较"实例实际加载的配置内容哈希"（`data\.xray_hk_config.applied`，只在 `[DONE]` 之后写，启动失败绝不认领）后：内容相同 → `[SKIP]` 零成本；内容变化 → 重载；算不出哈希 → 不重启（判据不明时不动进程）。

**验证**：

- shim 侧 6 个隔离用例全通过（`%TEMP%\opencode\shim-cases\`，每例独立 root/端口，假隧道"接了 CONNECT 就装死"）：
  `A_quota_blocked`（台账挡住直连 → `[NO-EGRESS]`、客户端被断开、无 `[FIRSTBYTE-DIRECT]`）、
  `B_escape_hatch`（`=1` 旧行为保留，请求确实到达直连源站）、
  `C_no_ledger`（无台账仍兜底，不回归）、
  `D_route_kind`（`route` 不等于 `quota`，不该挡直连）、
  `E_plain_host`（普通主机保持立刻直连，保住 #14 的"启动不再卡 8 秒"）、
  `F_never_direct`（`=0` 时即使台账为空也不兜底）。
- `-Ensure` 三连测：无标记且实例更新 → `[ADOPT]` 不重启；再跑 → `[SKIP]`（pid 不变）；改坏 marker → `[ENSURE] applied=deadbeef current=f15b1b4a` 真重启、端口恢复、`10818 -> 204/0.75s`。
- 测试脚手架自身的教训：`urllib` 对 `127.0.0.1` **默认不走代理**，第一版测试因此"绕过 shim 直连假源站"，5 个用例全假失败。测代理组件必须手写 `CONNECT`。

**教训**：

- **症状要能反指到出口成员。** 额度按源站出口 IP 计，所以任何额度结论都必须带"这条连接实际从哪个成员出去"的证据（`bucket=` / `member=` / `local=`），否则"路断了"和"没额度"在面板上长得一模一样。
- **判据要用"内核实际加载的东西"，不要用文件时间戳。** mtime 只能说明"有人写过文件"，不能说明"内容变了"——本项目已经因此白烧过一轮握手。
- **不要为了跑通而人工写死状态**（`SKIP_BUCKETS=us` 就是这种诱惑）：让代码自己判定、把结论落到可持久化的地方，才是既能自愈又能审计的方案。

### 上线当天在真实日志里又抓到两个（说明"只测 shim 不测判据"是不够的）

重启后新代码生效、今天零次额度错误，但顺着日志核对时发现：

1. **归因函数不认识自己人写的标记。** `Get-ShimPathSince` 只认 `[proxy]` 和 `*->direct`，**漏了 `[FIRSTBYTE-DIRECT]`**。后果：一条"先试隧道、超时后改道直连"的连接，它的 `[CONNECT] ... [proxy]` 行被算成经隧道，而改道那行谁都不算 → 那次 429 依旧归因给隧道桶 → **继续误拉黑好桶**。等于修了 shim 却把 #16/#18 的入口留着。
   修法：按**最终出口**分类，并把两类直连分开——`[FIRSTBYTE-DIRECT]` / `[FIRSTBYTE]…直连重试` 属于"隧道改道"（要从前面的 `[proxy]` 里扣掉），`[gate->direct]` / `[break->direct]` / `[direct]` 属于"本来就没走隧道"（**不能重复扣**，否则隧道数会被减成负数，第一次改错就在这里）。另加 `refused`（`[NO-EGRESS]`）与 `members`（从 `member=direct-vX` 提取）。
2. **`auto` 保护在生产里永远打不开。** shim 消费的是 `direct-v4/v6` 台账，但 Watch-Quota 只会给 `us/hk-a/hk-b` 记 `quota` —— **没人写直连成员**，所以 `[NO-EGRESS]` 只在测试里出现过（测试是手工注入台账的）。
   修法：额度错误分支先做归因预检——窗口内"经隧道 0 条 / 走直连 N 条"就把 `member=` 记成 `quota` 台账并**不动隧道桶**；复探时直连腿只验可达性（`curl -4/-6 --noproxy`），因为 `proxy_mode=proxy` 下 shim 根本不会把请求交给直连，发模型请求测不到它，可达即撤销、由下一次真实错误重新学习。
3. （小）**开机竞态**：`-Ensure` 判"端口未监听"时启动项 `Start-TunnelHK.vbs` 也正在拉实例 → 起了两个 xray，抢不到端口那个报 `[FAIL] 30s 内未就绪`、调用方收到退出码 1（实测 pid 20780/20892）。修法：发现端口没监听先等 5 秒复查，并**重新取一次进程列表**（否则宽限期内起来的实例会被当成"进程不存在"再启一个）。
4. **切换成功时从不记旧桶的账**（当晚 20:07 实录）：hk-a 报额度耗尽触发熔断后切到 hk-b 成功，可 `egress_ledger` 依旧是空的——原实现只在**目标桶探针失败**时写 `quota`，成功分支只清目标桶的旧记录，从不写刚被判耗尽的 `$prev`。后果：旧桶在台账里仍是"健康"的，下一次换桶按顺序轮回去还会选中它（要么再撞 429，要么重启后这份知识直接丢掉）。修法：新增 `Set-PrevBucketQuotaLedger`，在 `$probe.Ok` 分支把 `$prev` 按同样阶梯记 `quota`；门槛与预检一致，只认 `Get-ShimPathSince` 窗口内 `tunnel > 0`（纯直连已被预检拦去记直连腿，`tunnel=0 且 direct=0` 属不可归因、宁可不记）。已按新代码当晚会写的值补录了 hk-a（step=0，8h 后复探），并只重启 `Watch-Quota`（不碰 shim / 心跳 / xray，**零握手成本**）让 `ef8a7ad` 的直连归因与本修复一起生效。

**追加教训**：改判据链路时，**写入端和读取端要一起测**——6 个 shim 用例全绿，却盖住了"读端根本看不懂新标记"这个真 bug。判据函数的验证要用真实日志样本喂，而不是靠人眼读代码。

## 19. 长思考停在半路像"卡死"：真长思考与 300s 才回收的僵死隧道连接混在一起

**现象**（2026-12-20 排查）：校园网下 opencode 有时超过 2 分钟只在 thinking 不出内容；断开重试可能恢复也可能继续卡。DB `session_message` 里 12-18~12-20 的 938 条生成中位 7.3s、p90 25.8s、≥120s 8 条；12-19 19:01:40 `provider.transport: Connection lost while reading the response: ECONNRESET`（307s）和 20:40:58 `aborted: Step interrupted`（304s）恰好对齐 shim 的 `[IDLE]` 日志。

**根因（两类叠加，不是同一个问题）**：
1. **真长思考**：`variant=high` 的 free 模型常产出 5k–30k reasoning tokens（15:15 30.8k/187s，15:26 26k/1081s），期间 reasoning 字节持续在流（72–210 tok/s），只是没有 `content` 文本可显示；重试仍会再次长思考。
2. **链路死了但 shim 要等 300s**：整条连接空闲 `CFST_PIPE_IDLE_TIMEOUT=300s` 才回收（Bug #13 的修复，不能退回按单方向 60s 计时）。当 `tunnel_health` 已测出当前桶不干活（如 12-19 18:58 `ok=0/30`）时，已建立的 opencode 连接仍钉在旧 mux 会话上；直到 300s 到点 `[IDLE]` 才断，客户端看到的就是 304~307s 后 ECONNRESET。12-19 20:40 那次则是热点直连模式，直连黑洞同样在 300s 才触发。

**修法（A2，只针对有健康证据的隧道桶）**：`Proxy-Shim.py` 新增后台 `health_reaper()`（`CFST_SHIM_HEALTH_REAP` 默认 1，`CFST_SHIM_HEALTH_REAP_POLL` 默认 5s）：`snapshot_health_verdict()` 判快照为 `bad`（新鲜、桶匹配、`running`、`ok=0` 或成功率低于 `CFST_TUNNEL_HEALTH_MIN_RATE`）时，只断开**经该桶、`CFST_QUOTA_HOSTS`（opencode）、且早于本次快照文件 mtime 建立**的活动连接（`[HEALTH-CUT]`），让客户端重连拿新的 mux 会话/节点；同一份快照只切一次，后续仍坏的快照才切新建的旧连接。直连、普通主机、`good`/`unknown`/`paused` 不动；`CFST_PIPE_IDLE_TIMEOUT` 保持 300s 不变（不重犯 #13）。直连模式（热点）黑洞没有隧道健康快照，不在覆盖范围。

**验证**：隔离临时目录 + 假隧道/直连回声服务，验证坏快照切掉 2 条经桶 opencode 隧道连接、保留普通主机和直连配额主机、坏快照之后新建的连接不被同一快照误切、下一份坏快照才切它；第二轮新快照计数 1 条，`[HEALTH-CUT]` 行与日志一致。

**教训**：**"没有字节"不等于"模型在思考"，也不等于"链路立刻死"**。看流式长回答要分三层：有没有字节在流（真长思考）、隧道桶健康快照（链路层证据）、空闲回收阈值（兜底）。有证据时按证据快速回收对应桶的连接，不要靠把全局超时调小（会重蹈 #13），也不要等 5 分钟。

## 20. A2 健康回收误切仍在流式输出的长回答：把门控阈值当回收判据、按桶快照切全部旧连接

**现象**（2026-12-20 11:51~11:54）：opencode 连续报 `Retry due · attempt 4 · Connection lost while reading the response: ECONNRESET`，界面显示 36m 12s / 120.0 tok/s。`36m 12s` 是整轮计时（11:16:32 提问 → 11:52:44 报错）；DB 三次失败消息结束于 11:51:34.783 / 11:52:09.812 / 11:52:44.836，均 `status=200` 且已收到 1.5万~4.4万字符流式内容，与 shim `[HEALTH-CUT]` 的 11:51:34 / 11:52:09 / 11:52:44 逐秒对齐；10:06:52 / 10:07:22 / 10:12:47 的同类报错也对齐 `[HEALTH-CUT]`。

**根因**：12-20 上线的 A2（#19）`health_reaper` 直接沿用新建连接门控 `snapshot_health_verdict` 的 0.8 阈值，且只要连接早于快照建立就断开，不检查这条连接是否仍在转发字节。`hk-b` 持续在 21~26/30 间抖动，`21~23/30 (70%~77%)` 的快照每轮都判 `bad` 并切断经该桶的全部 opencode 旧连接（含正在以 120 tok/s 流式输出的长回答），每轮坏快照至多切一次、无冷却无连续确认。11:50/11:51 的 `[IDLE] 312s` 是其他连接，这些失败只持续 31~74s，不是 #13 的 300s。

**修法**：回收判据与门控分离（`snapshot_reap_verdict`）：默认仅 `ok=0/30` 全失败（`CFST_SHIM_HEALTH_REAP_MAX_RATE=0.0`）才算坏，且连续 `CFST_SHIM_HEALTH_REAP_STREAK=2` 份新坏快照才动手、同桶两次回收至少隔 `CFST_SHIM_HEALTH_REAP_GAP=120s`；`pipe()` 每转发一个块刷新 `_pair_meta[...]['last_activity']`，`_select_health_victims` 只选双向静默 ≥ `CFST_SHIM_HEALTH_REAP_IDLE=60s` 的僵死连接（同时仍要求经桶隧道、额度主机、早于快照 mtime）。仍在流式输出的长回答不会被选；直连/普通主机/good/unknown/paused 不动；`CFST_PIPE_IDLE_TIMEOUT=300` 不变（不重犯 #13）。

**验证**：隔离临时目录 + 假隧道/直连回声服务：21/30 快照不切任何连接；单份 ok=0 不切；第二份 ok=0 只切静默超阈值的经桶配额连接，持续发送字节的活跃流、普通主机、直连连接全部保留；`[HEALTH-CUT]` 日志数量/内容与预期一致。

**教训**：**"新连接该不该走这条路"和"已有连接是不是死了"是两个判据，不能共用一个阈值**。桶级 70% 可用不代表某条流已死；回收已有流必须看连接自身的字节活动，并用连续快照/冷却兜住抖动。测试也要覆盖"活跃连接在坏快照下必须存活"，否则只看"静默连接能否被切"会再次误杀。
## 21. 心跳自适应退避把自己算溢出：`[int][Math]::Pow(2,31)` 打死保活循环

**现象**（2026-12-24 排查时发现，实际从 12-20 就在发作）：`data\keepalive_crash.log` 里
12-20 14:14、12-20 19:50、12-20 20:19、12-23 11:49、**12-24 09:15** 各有一条
`PSInvalidCastException: 无法将值"2147483648"转换为类型"System.Int32"`，位置都是
`Keep-Mux-Alive.ps1` 退避那几行。守护被 Watch-OpencodeProxy 在 09:16:22 捞回，看起来"没事"。

**根因**：`$backoff = [Math]::Min(8, [Math]::Max(1, [int]([Math]::Pow(2, $badStreak - 1))))`
—— `[int]` 转换发生在 `Min` 夹取**之前**。链路持续劣化（软封锁期 30 路全超时）时 `$badStreak`
单调上涨，到 32 就要求 2^31 = 2147483648 > Int32.MaxValue，当场抛异常。

**后果比崩一次严重**：trap 记下栈后 `continue`，但 `$badStreak` 不会回落 → 下一轮再抛 →
攒到 20 次 `break` 彻底放弃 → 心跳停摆 → mux 会话没人保温 → 每请求新握手 → 更被 DPI 数 →
门控读到 paused 判 unknown → 退直连 → 烧掉直连额度。一条"退避算错"最终变成"额度用完"。

**修法**：先把指数夹到 3（2^3=8）再做 `[int]` 转换，退避封顶 8 倍；同时把 `bucket=` 写进每轮
日志行（原先多轮日志分不清是哪个桶，排障只能靠时间点对）。

**验证**：解析 0 错误；重启后 `mux_health.log` 出现 `round=10 bucket=aliyun ok=30/30 newconn=2 conc=30`，
劣化期不再出现 CRASH 行。

**教训**：**任何"劣化越久值越大"的量，都不允许原样送进定宽转换**；夹取必须在转换之前完成。
带 `trap` 的常驻脚本尤其危险——它会"记录崩溃并继续"，把静默停摆伪装成已自愈。

## 22. 身份不明的 `us` 桶 + 门控单阈值抖动 + 只记不换：三条一起把系统锁成"余额已用完"

**现象**（2026-12-24 19:20~19:35）：opencode 直接报额度用完。现场：
`quota_active=hk-b`、`tunnel_health=0 30 32 running hk-b`、台账里 `us` 还剩 **16.1h**、
`direct-v4` 还剩 **7.8h**、`hk-a` 7.5h；shim 连打
`[NO-EGRESS] models.opencode.ai:443 bucket=hk-b 隧道无响应，直连不可用（直连在额度台账里(direct-v4)）`。
用户两个问题都很合理：①"我没连 CFST-AUTO-mux，us 怎么会用完？"②"我连上了，为什么不切到还有额度的 hk/aliyun？"

**根因链**（每条单看都不致命，叠起来就是死锁）：

1. **`us` 只是 10808 端口的别名，不等于我们的美国源站**。12:48:48 额度复探把 `quota_active`
   切到 `us`，12:48:57 心跳守卫当场判定"当前配置不是 mux"，此后 **6.5 小时**所有 opencode 流量
   被灌进一个身份不明的 10808；19:04 的 429 按**桶名**记到 `us` → 16h 冷却，真凶未知。
   而 CFST 订阅 30 个节点回同一个源站，所以"没选 mux 整包"照样可能真烧掉 `us` 那份额度——
   两种可能都无法区分，因为台账里没有出口 IP。
2. **门控单阈值 0.8 在软封锁边缘反复横跳**：同一分钟内 `ok=22/30(73%)` 判坏→新连接送直连，
   下一份 `ok=24/30(80%)` 又判好→送回隧道。每次抖动都可能是直连腿吃 429 并被记账。
3. **直连腿按 8h 阶梯锁**：19:20:22 那条 `direct-v4` 错误发生在人已切到手机热点
   （`net=lyc-phone`，`proxy_mode` 19:23 才跟上）时。热点是 CGNAT，IP 重连就换，
   却把回到校园后唯一的兜底路锁了 8h。
4. **隧道判死只写 route 台账，不换桶**：us 从 12:51 起三次 `[TRIGGER] 隧道不可达`，
   6 小时没有自救动作——守护只在"额度错误"时才换桶。
5. **收尾一击**：19:25:46 用户在 GUI 点"更新订阅/连接 CFST-AUTO-mux" → 内核重载 → 30 条会话作废
   → 心跳一轮 `newconn=311` → CF 边缘被数进软封锁，us/hk-a/hk-b 一起烂。
   只有 aliyun 完好（它是一条到阿里云的直连 TLS，不吃 CF 边缘握手计数），
   但它 `priority=40` 排最后，且只有"额度错误"才轮得到它。

**修法**（判据都只写一处）：

1. `Watch-Quota.ps1` 新增 **`Test-BucketIdentity`**：`us` 必须 `binConfigs\config.json` 的
   remarks=`CFST-AUTO-mux` 且节点为 IPv4 才算身份明确；不明 → **不作为切换目标、不作为回滚目标**，
   极端情况全不明才放行并打 `[WARN]`。
2. 新增 **`Set-QuotaLedger`** 作为记额度台账的唯一入口：身份不明只记 `route`（30min）；
   直连腿（`-DirectLeg`）一律 `route` 短冷却；能拿到出口 IP 就写进理由，并把**共用同一出口 IP 的
   其它桶**一并标记（额度按 IP 计）。
3. 新增 **`Invoke-SwitchAfterDeadTunnel`**：当前桶重载后仍不可达 → 直接换到下一个"有身份 +
   端口在监听 + 出口 IP 问得出来"的桶（`[SWITCH-ROUTE]`，300s 节流，不发额度探针——链路问题
   不该烧模型请求）。
4. **门控迟滞**（`Proxy-Shim.py`）：降级要 `rate <= CFST_TUNNEL_HEALTH_BAD_RATE`(0.6) **且**
   连续 `CFST_TUNNEL_HEALTH_BAD_STREAK`(2) 份不同快照；恢复仍 `rate >= 0.8`；中间带维持原判。
   快照身份键用 `(epoch, ok, total, mtime)`，与 #20 的 reaper 同一取向。
   **注意与 #20 不冲突**：reaper 的判据仍然独立，不共用 0.8。
5. **心跳并发爬坡**（`Keep-Mux-Alive.ps1`）：切桶 / 隧道重载 / 守卫恢复 / 换血后按
   `8 → 16 → 30` 起步（`[WARMUP]`），分母 `total` 跟着本轮并发走，否则 8 路成功会被读成 8/30。
6. 池与台账改为**按 mtime 重读**（`Load-EgressPool` / `Sync-Ledger`）：守护一跑几天，原先启动时
   读一次就再也不更新；人工改台账也会被下次整文件重写吞掉。
7. `Gen-Sub.ps1` 在 `egress_pool.json` 的 `us` 成员里记录**事实**（`kernel_remarks`、
   `kernel_nodes`），判定仍只在 Watch-Quota 一处。
8. 人工开关：`Watch-Quota.ps1 -Status`（含每桶身份判定）/ `-SwitchBucket <桶>` / `-Clear <成员|all>`。

**验证**：身份闸门用 AST 从真源码抽函数跑 6 例全过（mux/别的配置/零节点/读不到/xray 桶）；
门控迟滞离线 8 例全过（含"同秒两份必须算两份"这个回归点）；实测 `quota_active=aliyun` 后
`tunnel_health=30 30 2 running aliyun`、shim `[proxy] bucket=aliyun`、`api.opencode.ai` 200、
`-Clear` 空操作没有误发回收序号（66→66）。

**教训**：
- **桶名不是出口身份**。任何"按桶归因"的账，前提是该桶的出口可指认；指认不了就只能给短冷却，
  否则就是把别人的耗尽记到我们头上（或反过来锁死自己的兜底路）。
- **单阈值判据在噪声带里必然抖动**。凡"降级/恢复"都会产生代价的判定，都要做成双阈值 + 连续计数。
- **"没有额度错误"不等于"不用动"**。隧道已判死时不换桶，等于把用户留在无出口状态里；
  换桶的成本（一次心跳重建）远小于持续 [NO-EGRESS]。

## 23. 热点期的手动锁、选桶 pass 2、直连 route 记录与自愈一起卡死切换（2026-12-25）

**现象**：网络已是手机热点 `lyc-phone`，但 `data\proxy_mode` 一直停在 `proxy`（隧道全量走），
热点的普通流量也被送进隧道；`Watch-Quota` 只在 `proxy` 下工作，额度错误虽被处理却反复绕圈：
`aliyun` 耗尽后 `hk-a` 探针也耗尽并留下 8h quota 台账，只剩 `hk-b` 没试，守护停在 `aliyun`。

**根因（同一晚暴露的五条边界）**：

1. **残留的手动锁无 TTL**：`data\proxy_manual` 是 16:19:05 留下的 0 字节文件，按"存在即锁定"
   永远生效，AutoDetect 一直 `[MANUAL] skip` 不改 `proxy_mode`；16:17~16:18 短暂出现
   `proxy_mode=direct` 时 `Watch-Quota` 又按"非 direct 才切桶"跳过额度错误，形成死锁。
2. **`Get-NextBucket` 的 pass 2 形同虚设**：循环写成 `$pass -le 2` 才检查台账，导致 pass 1
   和 pass 2 条件完全相同；被台账挡住但身份正常的桶永远不会在 pass 2 被重试，程序直接落到
   pass 3 放行**身份不明**的 `us`。并且 `Get-AbortCooldown` 把被台账挡住/身份不明的桶也算成
   "还有没试过的候选"，退化成 30s 短冷却空转。
3. **直连腿的 route 记录不挡 shim 兜底**：`direct_fallback_allowed()` 原先只查 `quota` 类
   台账，直连不可达/复探失败留下的 `route` 记录挡不住兜底，链路故障仍会被伪装成额度错误。
4. **直连腿的 route 复探走错路径**：`Invoke-DueRouteRecheck` 对所有成员都按隧道端口处理，
   `direct-v4` 的 `port=0` 被拿去 `Ensure-HkTunnel`，route 记录永远清不掉。
5. **当前桶已有 route 记录时自愈/自救被短路**：`Update-FromTunnelFail` 见到未过期 route 就直接
   `continue`，既不重复自愈也不调用 `Invoke-SwitchAfterDeadTunnel`，当前桶只能干等复探。

另外，热点下 `proxy_mode=direct` 全直连会让额度主机也走没有额度的直连出口，而 `proxy` 又让
普通网站全走 30 路 mux 隧道并触发心跳；`aliyun` 只有 1 个出口，心跳仍按 30 路并发打它。

**修法**：

1. **热点 `quota` 模式**（`Proxy-Shim.py`、`Set-OpencodeProxy.ps1`）：
   `proxy_mode` 新增 `quota`（`CFST_HOTSPOT_MODE` 默认 `quota`，`direct` 恢复旧行为）——
   只有额度主机（`opencode.ai` 及子域）走隧道并沿用原有健康门控/熔断/台账；
   其余主机直接 `quota->direct`，不做门控、不探针、不付首字节预算。`Keep-Mux-Alive` 仅在
   `proxy_mode=proxy` 时运行（`quota`/`direct` 都暂停心跳）。
2. **选桶三阶段与冷却**：`Get-NextBucket` pass 1 跳过台账挡住 + 身份不明；pass 2 忽略台账但仍
   守身份闸门；pass 3 才允许身份不明并告警。`Get-AbortCooldown` 只统计真正可当候选的桶
   （排除跳过/本轮失败/台账未过期/身份不明）。
3. **台账与兜底一致**：`direct_fallback_allowed()` 对任何未过期台账记录（quota 或 route）都
   挡住直连兜底；`Set-QuotaLedger` 查共用出口只读缓存，不再同步 curl 拖死主循环。
4. **直连腿复探复用可达性检查**：抽出 `Invoke-DirectLegRecheck`，`quota` 与 `route` 两类
   `direct-v*` 记录都先 curl 检查，成功即撤销；无端口可 Ensure。
5. **route 记录不再阻断自救**：当前桶已有未过期 route 记录时跳过重复 Ensure，但仍按 300s
   节流调用 `Invoke-SwitchAfterDeadTunnel` 尝试换到可用桶。
6. **锁 TTL**：`Set-OpencodeProxy.ps1 -Action Lock -Mode proxy|direct|quota [-TtlMinutes N]`
   把到期 epoch（0=永久）写入 `data\proxy_manual`；`-Action Unlock` 删锁并立刻 AutoDetect。
   `Watch-OpencodeProxy.ps1` 每轮检查到期并自动删锁、触发一次 `lock-expired` AutoDetect；
   `Status` 同时显示热点模式与锁状态。
7. **热点偏好桶**：`Watch-Quota.ps1` 新增 `CFST_HOTSPOT_PREFER_BUCKET`（默认 `aliyun`，
   显式留空禁用），仅在模式边沿触发：进入 `quota` 时对齐到该桶（须身份 OK、未入台账、
   端口监听、出口可达）；`quota -> proxy` 且仍停在该桶时，让位给更高优先级且
   `Get-BucketEgress` 非空的可用桶。模式稳定时不重复触发，避免把人工切桶拉回。
   人工 `-SwitchBucket` 的回收用 `Invoke-ShimRecycle -Force` 跳过 10 分钟频控。
8. **心跳并发按出口边数封顶**（`Keep-Mux-Alive.ps1`）：`min($Concurrency, max(2, edge_count))`，
   `edge_count` 读 `data\egress_pool.json`（退回节点 IP 数），单出口桶不再被 30 路打满，
   本轮分母仍随实际并发 `$roundConc` 走；`Get-BucketEdgeCount` 按池文件 mtime 缓存解析映射。

**教训**：

- 任何"存在即锁定"的逃逸口都必须有到期语义，否则一次排障会变成永久状态；
- 多阶段回退循环里"某一阶段跳过条件与前阶段完全相同"是静默 bug，测试要断言每个 pass 的职责；
- 台账的 `kind` 只要代表"这条出口当前不可用"，所有消费方都应统一按未过期记录判断；
- 异常/无端口成员必须先分类再走专用复探路径，不能让通用路径拿 0 端口去操作隧道。
