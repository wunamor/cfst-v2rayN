param(
  [int]$Interval = 0,        # 每轮结束后再等 N 秒（秒），0 = 读 CFST_KEEPALIVE_INTERVAL（默认 3）
  [int]$Concurrency = 0,     # 每轮并发请求数 = 要保活的 mux 会话数，0 = 读 CFST_KEEPALIVE_CONCURRENCY（默认 30）
  [int]$SocksPort = 0,       # 0 = 读 CFST_LOCAL_SOCKS_PORT（默认 10808）
  [int]$MaxTime = 0,         # 单个请求的超时（秒），0 = 读 CFST_KEEPALIVE_MAXTIME（默认 25）
  [string]$TargetHost = '',  # 心跳目标域名，0 = 读 CFST_KEEPALIVE_TARGET（默认 cp.cloudflare.com）
  [string]$TargetPath = '/generate_204',
  [int]$LogEveryRounds = 10,
  [switch]$Once              # 只跑一轮就退出（调试用）
)

# ============================================================================
# 心跳保活：把 30 条 mux 会话一直吊住，让每个 CF IP 一辈子只握 1 次手
# ============================================================================
# 校园网按"每个目的 IP 的 TLS 握手次数"记账（阈值约 6~15 次/短窗口）。mux 能把多条流
# 压进一条 TLS 连接，但会话空闲约 9 秒就被回收，每次重连 = 1 次握手。本脚本持续把会话
# 吊住。**校园网实测（2026-11-07, ZJPU-WLAN）**：连续 27 轮 / 3.5 分钟全程 ok=30/30、
# alive=30，newconn 只在冷启动那一轮是 30、之后 26 轮全为 0 —— 即 30 条 TCP 连接
#（判据是连接四元组 节点IP|本端端口）从头到尾没换过，一次额外握手都没产生。
#
# 四个踩过的坑（不要再犯）：
# 1) 判据别用"两轮命中的节点集合是否重合"。roundRobin 是确定性的，会话被重建也照样落回
#    同一个 IP，重合率永远 100% —— 那是假信号。必须看**本端端口**（新端口 = 新连接 = 1 次握手）。
# 2) 目标必须走均衡器（catch-all）。**不能用自己的源站域名**：它命中路由里的直连规则
#    （XShell），直连不经过隧道 = 等于没心跳。曾试图用 curl 的 --connect-to 把目标地址
#    换成 CF IP 来绕过直连规则，实测无效——判据：--connect-to 换成不可路由的 192.0.2.1
#    仍然 2.29s 回 400，说明 curl 交给 SOCKS5 代理的目标仍是**域名**，不是 IP。
# 3) `-o NUL` 在多 URL 时只对**紧跟它的第一个** URL 生效，其余会把响应体吐进 stdout 和
#    状态码拼成一行（`handshake error: bad "Upgrade" header400`），导致按行匹配状态码时把
#    29/30 成功误判成 1/30 并错误退避。必须每个 URL 前面各配一对 `-o NUL`。
# 4) 走隧道的 30 路并发冷启动要 15 秒左右才跑得完（会话都建好后一轮 1.5~5 秒），所以
#    --max-time 必须给到 25 秒；给 10 秒会把好轮判成坏轮。节奏也不是"每 6 秒一轮"，
#    而是"背靠背跑完一轮 + 轮间睡几秒"。
#
# 为什么每轮要 30 个并发：balancer 是 roundRobin，一个连接换一个 outbound，只有并发数
# 等于 outbound 数才会一轮命中全部 30 个节点、各续一条会话（并发数小于节点数时，热点
# 集合会随轮次漂移，每轮都在新建会话，等于没保活）。
# 反过来：**绝不能发 Connection: close**——流一关，mux 会话就留不住，每轮都得重新握手
#（实测发 close 时 newconn≈ok、ok 只有 9~17/30，越保活越糟）。轮间只睡几秒（< 9 秒空闲
# 窗口），让 30 条会话始终有活跃的流。
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

# ============================================================================
# 静默死亡守卫（2026-12-16 新增，勿删）
# 本脚本此前"死了但不留痕迹"：$ErrorActionPreference=Stop + wscript 隐藏启动（无控制台、
# stderr 不落盘），任何一次异常（Get-NetTCPConnection 抖动、读到半写的 JSON、句柄失效）都会
# 让心跳整体消失，mux_health.log 最后一行停在 11:12，而没人知道。
# 后果比"没保活"更严重：香港桶的配置漂移检测也在这个循环里，于是 15:05 换血的新 IP 从没进入
# xray（实测到 19:24 它仍在连 10:13 那批已烧掉的边缘 IP）→ 隧道每条连接首字节超时 → shim 只能
# 兜底直连 → 用户看到"免费额度用完"，而 HK 其实还有额度。
# 现在：异常先落盘（含脚本行号与调用栈），然后继续跑；连续 20 次才放弃，放弃也写原因。
$script:trapHits = 0
trap {
  $script:trapHits++
  try {
    $enc = New-Object System.Text.UTF8Encoding $false
    $where = '?'
    if ($_.InvocationInfo) { $where = "$($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)" }
    $msg = if ($_.Exception) { "$($_.Exception.GetType().FullName): $($_.Exception.Message)" } else { 'unknown' }
    $crash = Join-Path $ProjectRoot 'data\keepalive_crash.log'
    if ((Test-Path $crash) -and ((Get-Item $crash).Length -gt 1MB)) { Move-Item -LiteralPath $crash "$crash.1" -Force }
    [System.IO.File]::AppendAllText($crash,
      ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + "  [CRASH#$($script:trapHits)] $where  $msg`r`n$($_.ScriptStackTrace)`r`n"), $enc)
    Write-Host "[CRASH#$($script:trapHits)] $where $msg"
    Write-Health "[CRASH#$($script:trapHits)] $where $msg（完整栈见 data\keepalive_crash.log）"
  } catch { }
  if ($script:trapHits -ge 20) {
    try { Write-Health '[ABORT] 连续异常 20 次，心跳放弃运行（原因见 data\keepalive_crash.log）' } catch { }
    break
  }
  Start-Sleep -Seconds 3
  continue
}

# .env：已有环境变量优先（与 Main.ps1 的优先级一致）
$envFile = Join-Path $ProjectRoot '.env'
if (Test-Path $envFile) {
  Get-Content $envFile -Encoding UTF8 | ForEach-Object {
    $line = $_.Trim()
    if ($line -and -not $line.StartsWith('#') -and $line.Contains('=')) {
      $i = $line.IndexOf('=')
      $k = $line.Substring(0, $i).Trim()
      $v = $line.Substring($i + 1).Trim()
      if (-not [Environment]::GetEnvironmentVariable($k)) { [Environment]::SetEnvironmentVariable($k, $v) }
    }
  }
}

if ($env:CFST_KEEPALIVE -eq '0') {
  Write-Host '[OK] CFST_KEEPALIVE=0，心跳保活未启用'
  exit 0
}

function Get-IntEnv([string]$Name, [int]$Default) {
  $raw = [Environment]::GetEnvironmentVariable($Name)
  $v = 0
  if ([int]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
  return $Default
}

if ($Interval -le 0) { $Interval = Get-IntEnv 'CFST_KEEPALIVE_INTERVAL' 3 }
if ($Concurrency -le 0) { $Concurrency = Get-IntEnv 'CFST_KEEPALIVE_CONCURRENCY' 30 }
if ($SocksPort -le 0) { $SocksPort = Get-IntEnv 'CFST_LOCAL_SOCKS_PORT' 10808 }
if ($MaxTime -le 0) { $MaxTime = Get-IntEnv 'CFST_KEEPALIVE_MAXTIME' 25 }
if (-not $TargetHost) {
  $TargetHost = $env:CFST_KEEPALIVE_TARGET
  if (-not $TargetHost) { $TargetHost = 'cp.cloudflare.com' }
}
if ($Concurrency -lt 1) { $Concurrency = 1 }
if ($MaxTime -lt 15) { $MaxTime = 15 }
if ($Interval -lt 1) { $Interval = 1 }
if ($Interval -gt 8) {
  Write-Host "[WARN] 轮间隔 ${Interval}s 已超过 mux 会话空闲存活窗口（实测约 9 秒），会话会反复重建，等于没保活"
}

$curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
if (-not $curl) {
  Write-Host '[FAIL] 找不到 curl.exe（Windows 10 1803+ 自带），心跳保活无法运行'
  exit 1
}

$logFile = Join-Path $ProjectRoot 'data\mux_health.log'
# 隧道健康快照：scripts\Proxy-Shim.py 逐连接读它，决定这次连接值不值得走隧道
$healthFile = Join-Path $ProjectRoot 'data\tunnel_health'
$codeFile = Join-Path ([System.IO.Path]::GetTempPath()) ('cfst_keepalive_codes_' + $PID + '.txt')

# 清理历史遗留：每轮把 curl 的状态码写进一个临时文件，进程被杀时不会自己删。
# 实测 %TEMP% 里攒了 11 个（每次重启留一个）。启动时按"PID 还在不在"回收别人的残渣，
# 自己的那份在每轮读完之后删（见循环里 $codes 那一段）。
try {
  $stale = @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter 'cfst_keepalive_codes_*.txt' -ErrorAction SilentlyContinue)
  $removed = 0
  foreach ($s in $stale) {
    if ($s.Name -match '(\d+)\.txt$') {
      $otherPid = [int]$matches[1]
      if ($otherPid -eq $PID) { continue }
      if (-not (Get-Process -Id $otherPid -ErrorAction SilentlyContinue)) {
        Remove-Item $s.FullName -Force -ErrorAction SilentlyContinue
        $removed++
      }
    }
  }
  if ($removed -gt 0) { Write-Host "[OK] 回收了 $removed 个历史遗留的 keepalive 临时文件" }
} catch { }
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Health([string]$Message) {
  try {
    [System.IO.File]::AppendAllText($logFile, ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message + "`r`n"), $utf8NoBom)
  } catch { }
}

# 每轮覆盖写一份健康快照，格式：<epoch 秒> <ok> <total> <alive> <running|paused> <bucket>（无 BOM）。
# 为什么需要它：Proxy-Shim 是 opencode 的唯一出口，它原先只在"隧道端口连不上"时降级直连，
# 而校园网的真实故障形态是"端口活着、CONNECT 也回 200，但数据不回来"（2026-11-12 实测：
# TLS 握手 2.6~3.7s、吞吐 23KB/s）。那种状态下 shim 会把请求一直吊到自己的 60s 空闲超时，
# 而 opencode 10s 就超时了 —— 表现就是"开 v2rayN 就访问不了"。这里每轮都写（不是每 10 轮），
# 让 shim 能在几十秒内看出"隧道已经不干活了"并改走直连。
# 第 6 个字段是额度桶：shim 正在用的桶与快照的桶不一致时，这份数据说明不了那个桶的好坏，
# 必须当作"未测量"（fail-closed），否则切桶瞬间会拿旧桶的数字把新桶错误地打进直连。
function Write-TunnelHealth([int]$Ok, [int]$Total, [int]$Alive, [string]$State, [string]$Bucket) {
  try {
    $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    [System.IO.File]::WriteAllText($healthFile, "$epoch $Ok $Total $Alive $State $Bucket", $utf8NoBom)
  } catch { }
}

function Invoke-LogRotation {
  try {
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 2MB) {
      Move-Item -Path $logFile -Destination ($logFile + '.1') -Force
    }
  } catch { }
}

# 节点 IP 列表：**读内核真正在跑的配置**（binConfigs\config.json），只用来数会话、不做任何写操作。
# 曾经读 data\surviving_ips.txt（台账），2026-11-08 踩坑：v2rayN 更新订阅后并不会重载内核，
# 台账（新 IP）与内核实际连的（旧 IP）交集 0/30 → alive 恒 0、newconn 恒 0。那**不是"零握手"，
# 是"根本没在数"**（判据彻底失明，且看不出来）。必须以内核在跑的配置为准。
function Get-NodeIps {
  if ([string]::IsNullOrWhiteSpace($V2rayNConfigPath) -or -not (Test-Path $V2rayNConfigPath)) { return @() }
  try {
    $j = Get-Content $V2rayNConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    return @($j.outbounds | Where-Object { $_.settings.vnext } | ForEach-Object { $_.settings.vnext[0].address } | Where-Object { $_ })
  } catch { return @() }
}

# v2rayN 已下载的最新 mux 配置里的节点 IP（用来和"内核在跑的"比，判断是否需要重载）
function Get-LatestMuxProfileIps {
  if ([string]::IsNullOrWhiteSpace($V2rayNConfigPath)) { return @() }
  $guiDir = Join-Path (Split-Path (Split-Path $V2rayNConfigPath -Parent) -Parent) 'guiConfigs'
  if (-not (Test-Path $guiDir)) { return @() }
  $cands = @(Get-ChildItem $guiDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 5)
  foreach ($f in $cands) {
    try {
      $j = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
      if ([string]$j.remarks -eq 'CFST-AUTO-mux') {
        return @($j.outbounds | Where-Object { $_.settings.vnext } | ForEach-Object { $_.settings.vnext[0].address } | Where-Object { $_ })
      }
    } catch { }
  }
  return @()
}

function Test-ConfigDrift {
  $run = Get-NodeIps
  $new = Get-LatestMuxProfileIps
  if ($run.Count -eq 0 -or $new.Count -eq 0) { return $false }
  if ($run.Count -ne $new.Count) { return $true }
  foreach ($ip in $new) { if ($run -notcontains $ip) { return $true } }
  return $false
}

function Test-SocksReady {
  return [bool](Get-NetTCPConnection -LocalPort $SocksPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Get-AliveSessions([string[]]$NodeIps) {
  if (-not $NodeIps -or $NodeIps.Count -eq 0) { return -1 }
  # 只数到节点 443 的连接：阿里云主机同时开着 SSH(22)，不筛端口会把 SSH 误算成隧道存活。
  return @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
    Where-Object { $NodeIps -contains $_.RemoteAddress -and $_.RemotePort -eq 443 }).Count
}

# 每轮 10 位以内、每个 IP 一条连接即可，不关心内容；带轮号避免命中任何中间缓存
# $N = 本轮并发数（= 本轮要保温的 mux 会话数）。不等于 $Concurrency：切桶/重载后的
# 头几轮按阶梯起步（见 Start-Warmup），否则 30 路同时新建就是 30+ 次 TLS 握手。
function Get-RoundArgs([int]$RoundNo, [int]$N) {
  $a = @(
    '-s', '--max-time', "$MaxTime",
    '--parallel', '--parallel-max', "$N",
    # 故意**不发** Connection: close。实测（2026-11-07 校园网）：发 close 时流一结束
    # mux 会话就留不住，每轮 newconn 几乎等于 ok（= 每轮重新握手 30 次，越保活越糟）；
    # 不发 close 让 30 条流在整轮里保持打开，连接四元组能连续 75 秒不变、重连数为 0。
    # 另注：curl --parallel 一上来就会为 30 个 URL 各开一条连接，所以"复用连接导致
    # 只发出几个请求"的担心不成立——真正需要小心的是反向：close 把会话一起关掉。
    '-x', "socks5h://127.0.0.1:$SocksPort",
    '-w', "%{http_code}\n"
  )
  for ($i = 1; $i -le $N; $i++) {
    # -o 只对它后面紧跟的那个 URL 生效，必须逐个配对，否则响应体会污染 -w 输出
    $a += @('-o', 'NUL', "http://$TargetHost$TargetPath`?ka=${RoundNo}_$i")
  }
  return $a
}

# ---- 冷启动阶梯（2026-12-24）----
# 切桶、隧道重载、守卫恢复之后，30 路并发同时新建 = 一轮就是几十次 TLS 握手。实测
# hk-b 在 19:36-19:37 两轮 newconn=305 / 311，正是校园网 DPI 记账要抓的形态：越猛越封，
# 封了以后 ok 掉到 22/30 甚至 0/30，shim 门控跟着抖，最后把额度错误算到直连头上。
# 所以指纹表一重建就按 8 → 16 → $Concurrency 爬坡：慢一轮拿到全部节点，但不会自杀。
$script:WarmSteps = @(8, 16)
$script:WarmIdx = 0   # 启动也从 8 路起步：进程刚拉起时那 30 路同样是 30 次握手

function Start-Warmup([string]$Why) {
  $script:WarmIdx = 0
  Write-Health "[WARMUP] $Why → 并发按 $($script:WarmSteps -join '→')→$Concurrency 爬坡（避免一轮几十次握手）"
}

function Get-RoundConcurrency {
  if ($script:WarmIdx -lt $script:WarmSteps.Count) {
    $n = [Math]::Min($Concurrency, [int]$script:WarmSteps[$script:WarmIdx])
    $script:WarmIdx++
    return $n
  }
  return $Concurrency
}

Write-Host "[RUN] 心跳保活启动：$Concurrency 路并发背靠背，轮间睡 ${Interval}s，单请求超时 ${MaxTime}s -> http://$TargetHost$TargetPath（socks 端口跟随 data\quota_active）"
Write-Health "[START] interval=${Interval}s concurrency=$Concurrency maxtime=${MaxTime}s target=$TargetHost$TargetPath bucket=follow(quota_active)"
# 先写 paused：此刻还没有任何实测样本，shim 应该按旧行为（只看端口）判断，而不是把
# 上一轮遗留的 running 快照当真。
Write-TunnelHealth 0 0 0 'paused' 'us'

# ---- 双守卫：当前跑的是不是 mux + 隧道到底有没有在用（2026-11-08 扩展）----
# 守卫一（2026-11-07）：用户不总是在校园网。切到别的节点/订阅后，30 路心跳会白烧
# 那个节点的流量，alive 恒为 0（节点 IP 集合对不上），backoff 还会一路拉高。
# 判据 = binConfigs\config.json 的 remarks（我们那份整包配置固定是 CFST-AUTO-mux）。
# 守卫二（2026-11-08）：即便挂着 mux 配置，**人在手机热点上也不该心跳**。
# 心跳的唯一意义是骗过校园网的"每 IP TLS 握手次数"计数，热点没有这种 DPI，
# 跑起来只是约 5 req/s 的手机流量 + 换血后固定的 30 次握手。
# 判据 = data\proxy_mode（守护进程按 SSID 维护）：proxy=全部走隧道（校园）→ 心跳；
# quota/direct=非校园热点（quota 仅额度主机走隧道，普通主机直连）→ 停。注意这个判据与
# "挂哪个节点"无关，纯粹看校园 DPI 的 30 路 mux 心跳有没有必要。
# 顺带好处：热点下也跳过配置漂移重载，不会在你正常上网时重启 v2rayN；
# 回校园后 mode 变 proxy，下一轮复查就自动恢复心跳并补上重载。
$modeFile = Join-Path $ProjectRoot 'data\proxy_mode'
# 额度桶：us = v2rayN mux（本脚本原来的唯一目标）；hk-a / hk-b / aliyun = 本地 xray
# 实例的 mixed 入口。心跳只保活"当前在用的桶"，否则会白烧另一个桶 30 次握手。
$quotaFile = Join-Path $ProjectRoot 'data\quota_active'
$hkConfigPath = Join-Path $ProjectRoot 'data\xray_hk_config.json'
$UsSocksPort = $SocksPort
$hkPortA = Get-IntEnv 'CFST_TUNNEL_PORT_HK_A' 10818
$hkPortB = Get-IntEnv 'CFST_TUNNEL_PORT_HK_B' 10828
$aliPort = Get-IntEnv 'CFST_TUNNEL_PORT_ALIYUN' 10838
$V2rayNConfigPath = $env:CFST_V2RAYN_CONFIG
if ([string]::IsNullOrWhiteSpace($V2rayNConfigPath)) {
  $dbPath = $env:CFST_V2RAYN_DB
  if (-not [string]::IsNullOrWhiteSpace($dbPath)) {
    # <root>\guiConfigs\guiNDB.db -> <root>\binConfigs\config.json
    $V2rayNConfigPath = Join-Path (Split-Path (Split-Path $dbPath -Parent) -Parent) 'binConfigs\config.json'
  }
}

$nodeIps = Get-NodeIps
$bucket = 'us'
$round = 0
$badStreak = 0
$backoff = 1
$waitLogged = $false
# 连接指纹表：RemoteAddress|LocalPort。出现新指纹 = xray 新建了一条到节点的 TCP 连接
# = 一次 TLS 握手。这是本项目真正要压到 0 的量，直接写进健康日志。
$tuples = @{}
$winNewConn = 0
$pausedReason = ''   # '' = 在跑；'profile' = 配置不是 mux；'direct' = 隧道没在用（热点等）
$lastReloadTry = [datetime]::MinValue
$lastHkStartTry = [datetime]::MinValue
# 暂停期间维护香港隧道的节流戳（2026-12-16）：心跳暂停不等于 HK 桶不需要换血
$lastHkDriftTry = [datetime]::MinValue

function Test-MuxProfileActive {
  # 读不到 / 解析失败时一律返回 $true：宁可继续心跳，也不要因为守卫误判而静默停摆
  try {
    if ([string]::IsNullOrWhiteSpace($V2rayNConfigPath) -or -not (Test-Path $V2rayNConfigPath)) { return $true }
    $raw = Get-Content $V2rayNConfigPath -Raw -ErrorAction Stop
    return ($raw -match '"remarks"\s*:\s*"CFST-AUTO-mux"')
  } catch { return $true }
}

function Test-TunnelInUse {
  # 读 data\proxy_mode（Set-OpencodeProxy.ps1 / Watch-OpencodeProxy.ps1 维护）。
  # 只有明确写着 proxy 才算"隧道在用"：热点下 direct 和 quota 都不需要 30 路 mux 心跳
  # （quota 只让额度主机走隧道，普通主机直连；30 路心跳在热点上只是白烧流量）。
  # 读不到 / 内容异常一律当 proxy 处理——宁可多跑，也不要静默停摆让校园网失去保护。
  try {
    if (-not (Test-Path $modeFile)) { return $true }
    $m = ([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower()
    return ($m -eq 'proxy')
  } catch { return $true }
}

# ---- 额度桶（us / hk-a / hk-b / aliyun）----
# 读 data\quota_active；缺失或非法一律回到 us（原行为），绝不因为一个坏文件停摆。
function Get-QuotaBucket {
  try {
    if (Test-Path $quotaFile) {
      $v = ([System.IO.File]::ReadAllText($quotaFile)).Trim().ToLower()
      if ($v -eq 'hk-a' -or $v -eq 'hk-b' -or $v -eq 'aliyun') { return $v }
    }
  } catch { }
  return 'us'
}

function Get-BucketSocksPort([string]$Bucket) {
  if ($Bucket -eq 'hk-a') { return $hkPortA }
  if ($Bucket -eq 'hk-b') { return $hkPortB }
  if ($Bucket -eq 'aliyun') { return $aliPort }
  return $UsSocksPort
}

# xray 桶的节点 IP 来自 data\xray_hk_config.json（tags 前缀 HK-A- / HK-B- / ALIYUN-）。
# 这与"读内核真正在跑的配置"是同一原则：xray 进程跑的就是这份文件。
function Get-HkNodeIps([string]$Bucket) {
  $prefix = if ($Bucket -eq 'hk-b') { 'HK-B-' } elseif ($Bucket -eq 'aliyun') { 'ALIYUN-' } else { 'HK-A-' }
  if (-not (Test-Path $hkConfigPath)) { return @() }
  try {
    $j = Get-Content $hkConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    return @($j.outbounds |
      Where-Object { $_.tag -and $_.tag.StartsWith($prefix) } |
      ForEach-Object { $_.settings.vnext[0].address } | Where-Object { $_ })
  } catch { return @() }
}

function Get-NodeIpsForBucket([string]$Bucket) {
  if ($Bucket -eq 'us') { return Get-NodeIps }
  return Get-HkNodeIps $Bucket
}

# 该桶的出口边数（Gen-Sub 写进 data\egress_pool.json 的 edge_count；池读不到退回节点 IP 数）。
# 并发必须按边数封顶：aliyun 只有 1 个出口（edge_count=1），30 路并发只是把同一出口打满；
# 校园 us/hk-a/hk-b 是 30 个边，保持 30 路不变。
# 心跳每 3 秒调用一次而池 6 小时才换一次：按文件路径 + LastWriteTimeUtc 缓存
# bucket->edge_count 映射，仅 mtime 变化才重新读盘和 ConvertFrom-Json。
$script:EdgePoolCachePath = ''
$script:EdgePoolCacheMtime = $null
$script:EdgePoolCacheMap = @{}

function Get-BucketEdgeCount([string]$Bucket) {
  $poolFile = Join-Path $ProjectRoot 'data\egress_pool.json'
  try {
    if (Test-Path $poolFile) {
      $mt = (Get-Item $poolFile).LastWriteTimeUtc
      if ($script:EdgePoolCachePath -ne $poolFile -or $script:EdgePoolCacheMtime -ne $mt -or $null -eq $script:EdgePoolCacheMap) {
        $map = @{}
        $pj = [System.IO.File]::ReadAllText($poolFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($m in @($pj.members)) {
          $id = ('' + $m.id).Trim().ToLower()
          $ec = 0
          if ($id -and [int]::TryParse(('' + $m.edge_count), [ref]$ec) -and $ec -gt 0) { $map[$id] = $ec }
        }
        $script:EdgePoolCacheMap = $map
        $script:EdgePoolCachePath = $poolFile
        $script:EdgePoolCacheMtime = $mt
      }
      $key = ('' + $Bucket).Trim().ToLower()
      if ($script:EdgePoolCacheMap.ContainsKey($key)) { return [int]$script:EdgePoolCacheMap[$key] }
    } else {
      # 池文件暂时缺失：清掉缓存，避免旧映射残留；继续走节点 IP 数兜底。
      $script:EdgePoolCachePath = ''
      $script:EdgePoolCacheMtime = $null
      $script:EdgePoolCacheMap = @{}
    }
  } catch { }
  $ips = @(Get-NodeIpsForBucket $Bucket)
  if ($ips.Count -gt 0) { return $ips.Count }
  return 0
}

# 本轮实际并发：在爬坡值基础上按出口边数封顶（见 Get-BucketEdgeCount）。
# 单出口 aliyun 只留 2 路最小健康样本；池/节点都读不到时不封顶，保持原并发。
function Get-BucketConcurrency([int]$Base, [string]$Bucket) {
  $n = $Base
  $edgeCount = Get-BucketEdgeCount $Bucket
  if ($edgeCount -gt 0) {
    $edgeCap = [Math]::Min($Concurrency, [Math]::Max(2, $edgeCount))
    if ($n -gt $edgeCap) { $n = $edgeCap }
  }
  if ($n -lt 1) { $n = 1 }
  return $n
}

# 只认命令行里带 xray_hk_config.json 的 xray 实例，绝不误伤 v2rayN 的内核（它跑 config.json）
function Get-HkPids {
  return @(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains('xray_hk_config.json') } |
    ForEach-Object { [int]$_.ProcessId })
}

# 漂移判据已下沉到 Start-TunnelHK.ps1 的 -Ensure（见下方 Invoke-HkEnsure）。
# 这里不再自己复制一份"配置 mtime vs 进程启动时间"的判断：两处判据迟早给出两个答案，
# 而 2026-12-16 的故障正是"只有心跳知道该重载，心跳一死就没人负责"（docs\bugs.md #17）。

# 问一次 Start-TunnelHK -Ensure。**漂移判据只写在那一处**（配置 mtime vs 实例启动时间），
# 心跳不再自己复制一份 —— 两处判据迟早会给出不同答案，而这次故障就是"只有心跳知道该重载"。
# 返回 $true = 实例确实被重载过。判断方式是比较 xray 最早启动时间的前后值，
# **不去捕获子进程 stdout**：Start-Process 的重定向会让 PS 5.1 以继承句柄方式创建子进程，
# 长驻的 xray 会把这个句柄一直吊住（详见 Start-TunnelHK.ps1 里那段注释）。
function Get-HkOldestStart {
  $ids = @(Get-HkPids)
  if ($ids.Count -eq 0) { return $null }
  $starts = @($ids | ForEach-Object { try { (Get-Process -Id $_ -ErrorAction Stop).StartTime } catch { } } |
              Where-Object { $_ })
  if ($starts.Count -eq 0) { return $null }
  return ($starts | Measure-Object -Minimum).Minimum
}

function Invoke-HkEnsure {
  $script = Join-Path $PSScriptRoot 'Start-TunnelHK.ps1'
  if (-not (Test-Path $script)) { Write-Health '[WARN] 找不到 Start-TunnelHK.ps1，无法维护香港隧道'; return $false }
  $before = Get-HkOldestStart
  try {
    # 不能用 -Wait：-Ensure 起完常驻 xray 就退出，而 -Wait 等的是整棵进程树，
    # 会把心跳永久吊在 xray 上（2026-12-13 实测卡了 5 个多小时、期间零日志写入）。
    $proc = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -Ensure') `
      -WindowStyle Hidden -PassThru
    if (-not $proc.WaitForExit(90000)) {
      Write-Health ("[WARN] 香港隧道 Ensure 超时 90s（pid={0} 仍在运行），交给下一轮再查" -f $proc.Id)
      return $false
    }
    if ($proc.ExitCode -ne 0) {
      Write-Health ("[WARN] 香港隧道 Ensure 退出码 {0}" -f $proc.ExitCode)
      return $false
    }
  } catch {
    Write-Health ("[WARN] 香港隧道 Ensure 失败：{0}" -f $_.Exception.Message)
    return $false
  }
  $after = Get-HkOldestStart
  return [bool]($after -and ((-not $before) -or ($after -gt $before)))
}

# 香港桶配置漂移维护：交给 Start-TunnelHK -Ensure（幂等，配置一致时零成本），
# 真重载了才重建指纹表。必须在"正常运行"和"心跳暂停"两条路径上都调用（2026-12-16）：
# hk-a/hk-b 走本机独立 xray，与 v2rayN 挂哪个节点、当前是否热点无关；原先只在未暂停路径里
# 调用，于是心跳一暂停（或一死），换血的新 IP 就永远进不了隧道，表现为"隧道全超时 →
# shim 兜底直连 → 看起来像额度用完"（docs\bugs.md #17）。
# 副作用：可能重启 xray 实例（约 5 秒）、改写 $nodeIps / $tuples / $winNewConn。
function Update-HkTunnelIfDrifted {
  if ($script:bucket -eq 'us') { return $false }
  if (-not (Invoke-HkEnsure)) { return $false }
  Write-Host "[RELOAD] 香港隧道已按最新配置重载（bucket=$($script:bucket)）"
  $fresh = Get-NodeIpsForBucket $script:bucket
  # 必须用 $script: 前缀：PowerShell 里函数内的裸赋值只作用于函数局部作用域，
  # 直接写 $nodeIps 会让主循环继续用旧的节点集合，判据（newconn/alive）当场失真。
  $script:nodeIps = $fresh
  $script:tuples = @{}
  $script:winNewConn = 0
  Start-Warmup '香港隧道已按最新配置重载'
  Write-Health "[ROTATE] 香港隧道已重载（节点 $($fresh.Count) 个），指纹表重建（下一轮 newconn = 换血成本）"
  Start-Sleep -Seconds 2
  return $true
}

while ($true) {
  # 每轮开头读一次额度桶（一次小文件读取）。切桶由外部写 data\quota_active 触发，
  # 这里只跟随：换端口、换节点集合、重建指纹表，绝不重启任何进程。
  $bucketNow = Get-QuotaBucket
  if ($bucketNow -ne $bucket) {
    $bucket = $bucketNow
    $SocksPort = Get-BucketSocksPort $bucket
    $nodeIps = Get-NodeIpsForBucket $bucket
    $tuples = @{}
    $winNewConn = 0
    $waitLogged = $false
    $round = 0          # 立刻复查一次守卫（proxy_mode=direct 时不该在新桶上白跑心跳）
    Start-Warmup "额度桶切到 $bucket"
    Write-Host "[BUCKET] 额度桶切到 $bucket（socks 127.0.0.1:$SocksPort，节点 $($nodeIps.Count) 个），指纹表重建"
    Write-Health "[BUCKET] 额度桶 -> $bucket（socks $SocksPort，节点 $($nodeIps.Count)），指纹表重建"
  }

  if (-not (Test-SocksReady)) {
    # 香港桶的隧道由本机独立 xray 实例提供：没监听就拉起（每 60s 最多试一次），
    # 不像 us 桶那样干等 v2rayN。us 桶保持原逻辑（等用户/内核恢复）。
    if ($bucket -ne 'us' -and ((Get-Date) - $lastHkStartTry).TotalSeconds -ge 60) {
      $lastHkStartTry = Get-Date
      Write-Health "[WAIT] $bucket 端口 $SocksPort 未监听，尝试拉起香港隧道"
      Invoke-HkEnsure | Out-Null
      Start-Sleep -Seconds 2
    }
  }

  if (-not (Test-SocksReady)) {
    if (-not $waitLogged) {
      Write-Host "[WARN] 本地 socks 端口 $SocksPort 未监听（bucket=$bucket），等待中"
      Write-Health "[WAIT] socks $SocksPort 未监听（bucket=$bucket）"
      Write-TunnelHealth 0 0 0 'paused' $bucket
      $waitLogged = $true
    }
    Start-Sleep -Seconds 5
    continue
  }
  $waitLogged = $false

  # 每 10 轮复查一次：配置是不是 mux + 隧道是不是真的在用。任一不满足就暂停，
  # 恢复条件满足后自动 RESUME（并重建指纹表，避免把恢复瞬间的握手算成假重连）。
  # 香港桶没有 v2rayN 的 remarks 可查，配置是否匹配由下面的漂移检测负责。
  if (($round % 10) -eq 0) {
    $profileOk = if ($bucket -eq 'us') { Test-MuxProfileActive } else { $true }
    $tunnelOk  = Test-TunnelInUse
    $pauseReason = ''
    if (-not $profileOk) { $pauseReason = 'profile' }
    elseif (-not $tunnelOk) { $pauseReason = 'direct' }

    if ($pauseReason -ne '') {
      if ($pausedReason -ne $pauseReason) {
        if ($pauseReason -eq 'profile') {
          Write-Host "[PAUSE] v2rayN 当前配置不是 CFST-AUTO-mux（切到别的节点了），心跳暂停，每 60s 复查"
          Write-Health "[PAUSE] 当前配置不是 mux，心跳暂停（不白烧当前节点的流量）"
        } else {
          $modeNow = ''
          try { $modeNow = ([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower() } catch { }
          Write-Host "[PAUSE] 当前网络不需要 30 路 mux 心跳（proxy_mode=$modeNow，热点 direct/quota），心跳暂停，每 60s 复查"
          Write-Health "[PAUSE] proxy_mode=$modeNow（非 proxy：热点直连/仅额度主机走隧道），心跳暂停（省流量、省握手）"
        }
        $pausedReason = $pauseReason
      }
      # 暂停 ≠ 香港桶可以放着不管（2026-12-16 修复，勿回退）：漂移检测原先排在这个 continue
      # 之后，于是心跳一暂停，换血的新 IP 就永远进不了 HK 隧道——实测 xray 从 10:13 跑到 19:24
      # 用的还是 10:13 那批已烧掉的边缘 IP（进程在连的 3 条连接 0 条命中 15:05 的新列表），
      # HK 明明还有额度却整条路不通，只能被兜底到已耗尽的直连出口，表现成"有时正常有时限额"。
      if ($bucket -ne 'us' -and ((Get-Date) - $lastHkDriftTry).TotalSeconds -ge 300) {
        $lastHkDriftTry = Get-Date
        Write-Health '[MAINTAIN] 心跳暂停中，仍检查香港桶配置漂移（HK 隧道与 v2rayN 挂哪个节点无关）'
        Update-HkTunnelIfDrifted | Out-Null
      }
      # 暂停期间每 60 秒刷新一次，明确告诉 shim"没有在测"（shim 读到 paused 会退回只看端口）
      Write-TunnelHealth 0 0 0 'paused' $bucket
      Start-Sleep -Seconds 60
      continue
    }
    if ($pausedReason -ne '') {
      Write-Host "[RESUME] 守卫恢复，心跳恢复（bucket=$bucket）"
      Write-Health "[RESUME] 守卫恢复（mux 配置 + proxy_mode=proxy），心跳恢复（指纹表重建，bucket=$bucket）"
      $pausedReason = ''
      $nodeIps = Get-NodeIpsForBucket $bucket
      $tuples = @{}
      Start-Warmup '守卫恢复（重新开跑就是冷启动）'
    }
  }

  # 每 10 轮（约 5 分钟）查一次"配置漂移"，否则 6 小时换血形同虚设——
  # 新 IP 进了订阅、进了 burned 冷却，却从没被使用。
  if (($round % 10) -eq 0) {
    if ($bucket -eq 'us') {
      # us 桶：v2rayN 已把新订阅下载进 guiConfigs，但内核还在跑旧配置（2026-11-08 实测
      # 它不会自己重载）。漂移就触发提权任务重启 v2rayN。
      if (((Get-Date) - $lastReloadTry).TotalMinutes -ge 10) {
        if (Test-ConfigDrift) {
          $lastReloadTry = Get-Date
          Write-Host '[RELOAD] 订阅已更新但内核仍在跑旧配置，触发 CFST-Reload-Core'
          Write-Health '[RELOAD] 检测到配置漂移（订阅已更新、内核未重载），触发 CFST-Reload-Core'
          try { schtasks /run /tn CFST-Reload-Core 2>&1 | Out-Null } catch { }
          # 重载要重启 v2rayN（约 10 秒）。等它落定再重建指纹表，否则这段窗口会把判据打瞎。
          Start-Sleep -Seconds 20
          $fresh = Get-NodeIps
          if ($fresh.Count -gt 0) {
            $nodeIps = $fresh
            $tuples = @{}
            $winNewConn = 0
            Start-Warmup 'us 桶重载完成（新节点集合就是全新的一批连接）'
            Write-Health '[ROTATE] 重载完成，按新配置重建指纹表（下一轮 newconn = 本次换血的握手成本）'
          }
        }
      }
    } else {
      # 香港桶：交给统一的漂移维护（含重启后重建指纹表）
      Update-HkTunnelIfDrifted | Out-Null
    }
  }

  $round++
  # 换血后节点集合变了，旧指纹才作废。
  # 早先是无条件清空，结果把同一批仍然活着的连接重新计成"新建"，
  # 制造出 round=190 newconn=30 这种假重连（2026-11-07 实测），而 newconn 正是主判据。
  if (($round % 30) -eq 1) {
    $fresh = Get-NodeIpsForBucket $bucket
    $changed = ($fresh.Count -ne $nodeIps.Count)
    if (-not $changed) {
      foreach ($ip in $fresh) { if ($nodeIps -notcontains $ip) { $changed = $true; break } }
    }
    if ($changed -and $fresh.Count -gt 0) {
      $nodeIps = $fresh
      $tuples = @{}
      Start-Warmup '换血：节点集合变了'
      Write-Health "[ROTATE] 节点集合已变化（换血），指纹表重建"
    }
  }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  # 本轮并发数（爬坡期 < $Concurrency，且按出口边数封顶，见 Get-BucketConcurrency）。
  # 分母必须跟着它走，否则 8 路成功会被写成 8/30，shim 的门控当场把好隧道判成坏的。
  $roundConc = Get-BucketConcurrency (Get-RoundConcurrency) $bucket
  $proc = Start-Process -FilePath $curl -ArgumentList (Get-RoundArgs $round $roundConc) `
    -WindowStyle Hidden -PassThru -RedirectStandardOutput $codeFile
  # 轮内持续采样连接指纹：既能数出实时会话数，也能发现"会话被重建"
  while (-not $proc.HasExited -and $sw.Elapsed.TotalSeconds -lt ($MaxTime + 10)) {
    foreach ($cn in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
        Where-Object { $nodeIps -contains $_.RemoteAddress -and $_.RemotePort -eq 443 })) {
      $key = $cn.RemoteAddress + '|' + $cn.LocalPort
      if (-not $tuples.ContainsKey($key)) {
        $tuples[$key] = $true
        $winNewConn++
      }
    }
    Start-Sleep -Milliseconds 400
  }
  try { $proc.WaitForExit(5000) | Out-Null } catch { }
  $sw.Stop()

  $codes = @(Get-Content $codeFile -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  # 读完即删：否则脚本被杀时每轮留下的文件会一直堆在 %TEMP%
  Remove-Item $codeFile -Force -ErrorAction SilentlyContinue
  $ok = @($codes | Where-Object { $_ -match '^(200|204|206)$' }).Count
  $total = $codes.Count
  if ($total -eq 0) { $total = $roundConc }
  $alive = Get-AliveSessions $nodeIps
  # 每轮都写：shim 靠它判断隧道是否还值得用（判据来自实测，不是端口是否存在）
  Write-TunnelHealth $ok $total $alive 'running' $bucket

  $healthy = ($ok -ge [Math]::Max(1, [int]($roundConc * 0.8)))
  if ($healthy) {
    if ($badStreak -ge 3) {
      $recMsg = "round=$round bucket=$bucket ok=$ok/$total alive=$alive newconn=$winNewConn 链路恢复"
      Write-Host "[OK] $recMsg"
      Write-Health "[OK] $recMsg"
    }
    $badStreak = 0
    $backoff = 1
  } else {
    $badStreak++
    # 自适应退避：链路已经不行时继续高频猛打只会把它彻底打死
    # （2026-11-07 实测：热点上 30 路 × 6 秒猛打约 5 分钟后，整条链路连同 google 一起超时）。
    # 指数必须夹住：[Math]::Pow(2,31)=2147483648 已经超出 Int32，$badStreak 到 32 时
    # [int] 转换抛 PSInvalidCastException，而 $ErrorActionPreference=Stop 直接把心跳打死
    #（keepalive_crash.log 里 12-20 / 12-23 / 12-24 各一次）。封顶 8 倍。
    $exp = [Math]::Min(3, [Math]::Max(0, $badStreak - 1))
    $backoff = [int][Math]::Pow(2, $exp)
  }

  $shouldLog = ($round % $LogEveryRounds -eq 0) -or ($badStreak -eq 3) -or ($badStreak -eq 1 -and $round -le 2)
  if ($shouldLog) {
    $msg = "round=$round bucket=$bucket ok=$ok/$total alive=$alive newconn=$winNewConn backoff=$backoff conc=$roundConc elapsed_ms=$([int]$sw.Elapsed.TotalMilliseconds)"
    $tag = if ($healthy) { '[OK]' } else { '[WARN]' }
    if (-not $healthy) { Write-Host "$tag $msg" }
    Write-Health "$tag $msg"
    Invoke-LogRotation
    $winNewConn = 0
  }

  if ($Once) { break }

  # 一轮实测要 15 秒左右，所以间隔是"轮结束后再睡"，而不是固定周期
  $sleepMs = [int](($Interval * $backoff * 1000))
  if ($sleepMs -lt 200) { $sleepMs = 200 }
  Start-Sleep -Milliseconds $sleepMs
}

if ($Once) {
  Write-Host "[DONE] 单轮完成：ok=$ok/$total alive=$alive newconn=$winNewConn 耗时=$([math]::Round($sw.Elapsed.TotalSeconds,1))s"
  exit 0
}
