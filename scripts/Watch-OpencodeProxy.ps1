param(
  [int]$Interval = 0,   # 轮询间隔（秒），0 = 读 CFST_PROXY_WATCH_INTERVAL（默认 10）
  [switch]$Once         # 只跑一轮就退出（调试用）
)

# ============================================================================
# opencode 代理自动切换守护：网络变了就自动改 直连/隧道，不需要用户手动跑命令
# ============================================================================
# 实际判定与动作全部在 Set-OpencodeProxy.ps1 -Action AutoDetect 里（网络身份 = SSID，
# 不是连通性测试；动作只是写 data\proxy_mode 一行）。本脚本只负责"什么时候去跑它"：
#   - 每 Interval 秒读一次当前网络名（进程内调用，几十毫秒，零流量）
#   - 网络名变了 → 跑一次 AutoDetect
#   - 每轮体检一次 Proxy-Shim 端口：HTTPS_PROXY 永久指向 shim，shim 死了就等于
#     opencode 死了，所以借 AutoDetect 把它捞回来（该函数内部会 Start-Shim）
#   - 2026-12-05 起体检改成**功能探针**：连上 10815 发一条 GET（shim 内部直接
#     应答 200，不出外网），2 秒内必须有回包。端口在监听不等于能用——那天
#     17:03 事件循环卡死，端口一直 LISTEN，客户端却全是超时/ECONNREFUSED。
#   - 连续 2 次探针失败才判挂起，重启带节流：两次重启至少隔 60 秒，连续 3 次
#     重启仍无效就暂停 30 分钟（状态存 data\shim_restart.state，重启守护不丢）
#   - 每 3 轮（约 30 秒）把 python/opencode/xray 的内存与句柄数写进
#     data\resource_sample.csv，供下次内存泄露定位进程与时间
#   - AutoDetect 返回 2（shim 起不来）→ 30 秒后重试
#   - 状态没变就什么都不做（幂等）
#
# 注意：2026-11-08 起不再改环境变量，所以也**不再频繁重启 opencode 后台服务**——
# 只有首次把 HTTPS_PROXY 迁到 shim 端口时会重启一次。
#
# 日志：data\opencode_proxy.log，每行一条，超过 2MB 轮转成 .1
# 单实例：Local\CFST-OpencodeProxyWatch 互斥量，重复启动直接退出
# 关闭：CFST_PROXY_WATCH=0
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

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

if ($env:CFST_PROXY_WATCH -eq '0') {
  Write-Host '[OK] CFST_PROXY_WATCH=0，代理自动切换未启用'
  exit 0
}

function Get-IntEnv([string]$Name, [int]$Default) {
  $raw = [Environment]::GetEnvironmentVariable($Name)
  $v = 0
  if ([int]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
  return $Default
}

if ($Interval -le 0) { $Interval = Get-IntEnv 'CFST_PROXY_WATCH_INTERVAL' 10 }

$utf8NoBom = New-Object System.Text.UTF8Encoding $false
$logFile = Join-Path $ProjectRoot 'data\opencode_proxy.log'

function Write-WatchLog([string]$Msg) {
  $line = "{0} | {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
  try {
    $dir = Split-Path $logFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 2MB) {
      Move-Item -Path $logFile -Destination "$logFile.1" -Force
    }
    [System.IO.File]::AppendAllText($logFile, $line + "`r`n", $utf8NoBom)
  } catch { }
  Write-Host $line
}

# 与 Set-OpencodeProxy.ps1 里的 Get-NetworkName 保持一致（只用于"网络是否变了"）
function Get-NetworkName {
  try {
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
    if ($profiles.Count -eq 0) { return $null }
    $wlan = $profiles | Where-Object { $_.InterfaceAlias -match '^(WLAN|Wi-?Fi)' } | Select-Object -First 1
    if ($wlan) { return $wlan.Name }
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
             Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if ($route) {
      $p = $profiles | Where-Object { $_.InterfaceIndex -eq $route.ifIndex } | Select-Object -First 1
      if ($p) { return $p.Name }
    }
    $p2 = $profiles | Where-Object { $_.Name -notmatch 'vEthernet|VMware|Loopback|VPN' } | Select-Object -First 1
    if ($p2) { return $p2.Name }
    return $null
  } catch { return $null }
}

# 单实例守卫
$mutex = New-Object -TypeName System.Threading.Mutex -ArgumentList @($false, 'Local\CFST-OpencodeProxyWatch')
$hasLock = $false
try { $hasLock = $mutex.WaitOne(0) } catch { $hasLock = $false }
if (-not $hasLock) {
  Write-WatchLog '[SKIP] 已有实例在运行，退出'
  exit 0
}

$child = Join-Path $PSScriptRoot 'Set-OpencodeProxy.ps1'
$lastNet = $null
# 网络身份去抖（2026-12-13）：见 docs/bugs.md #15。新名字要连续读到这么多次才动手
$ConfirmSamples = 2
# 两次真实切换之间的最小间隔（秒）。冷却期内只记 [HOLD]
$ChangeHoldSec = 120
$pendingNet = ''
$pendingCount = 0
$lastSwitchAt = [datetime]::MinValue
$retryPending = $false
$nextRetry = [datetime]::MinValue

# shim 体检：HTTPS_PROXY 永久指向它，所以 shim 一挂 opencode 就挂，每轮都查。
# （端口探测走进程内 CIM，约 50ms、零流量，不需要额外节流）
$ShimPort = 10815
$pp = 0
if ([int]::TryParse([Environment]::GetEnvironmentVariable('CFST_PROXY_SHIM_PORT'), [ref]$pp) -and $pp -gt 0) { $ShimPort = $pp }

# 功能探针的目标主机：shim 在内存里直接回 200，不会解析、不会拨号，也不受
# proxy_mode / 额度桶影响。必须与 Proxy-Shim.py 的 CFST_SHIM_HEALTH_HOST 一致。
$HealthHost = [Environment]::GetEnvironmentVariable('CFST_SHIM_HEALTH_HOST')
if (-not $HealthHost) { $HealthHost = 'cfst-shim-health.local' }

# 重启节流参数（都有默认值，可用 .env 覆盖）
$RestartGapSeconds = Get-IntEnv 'CFST_SHIM_RESTART_GAP' 60
$MaxRestarts       = Get-IntEnv 'CFST_SHIM_MAX_RESTARTS' 3
$GiveUpSeconds     = Get-IntEnv 'CFST_SHIM_GIVEUP' 1800
$stateFile         = Join-Path $ProjectRoot 'data\shim_restart.state'
$sampleFile        = Join-Path $ProjectRoot 'data\resource_sample.csv'

# ---- 心跳保活看护（2026-12-16 新增）----
# 心跳进程此前没有任何监管：实测 11:20 静默死亡，8 小时无人发现，连带香港桶不再换血。
$modeFile          = Join-Path $ProjectRoot 'data\proxy_mode'
$manualFile        = Join-Path $ProjectRoot 'data\proxy_manual'
$healthFile        = Join-Path $ProjectRoot 'data\tunnel_health'
$kaStateFile       = Join-Path $ProjectRoot 'data\keepalive_restart.state'
$KaRestartGap      = Get-IntEnv 'CFST_KEEPALIVE_RESTART_GAP' 300
$KaMaxRestarts     = Get-IntEnv 'CFST_KEEPALIVE_MAX_RESTARTS' 3
$KaGiveUpSeconds   = Get-IntEnv 'CFST_KEEPALIVE_GIVEUP' 1800
$KaCheckEvery      = Get-IntEnv 'CFST_KEEPALIVE_CHECK_EVERY' 6   # 每 N 轮查一次进程（默认 6 轮 ≈ 60s）
$KaWatchOff        = ($env:CFST_KEEPALIVE_WATCH -eq '0') -or ($env:CFST_KEEPALIVE -eq '0')

function Test-PortListening([int]$Port) {
  try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) }
  catch { return $false }
}

# ---------------------------------------------------------------------------
# 功能探针：端口在监听 != 能干活
# ---------------------------------------------------------------------------
# 2026-12-05 17:03 实测：shim 的事件循环卡住后，10815 一直处于 LISTEN，
# 客户端却拿到超时/ECONNREFUSED，而端口级检查每 10 秒都判定"健康"，导致
# opencode 的模型列表请求连挂 3 分钟。这里改成真的发一条请求：shim 在内存里
# 直接回 200（不解析、不拨号、不出外网），2 秒内没回包就算失败。
function Test-ShimHealthy {
  param([int]$Port, [int]$ConnectTimeoutMs = 1500, [int]$ReadTimeoutMs = 2000)
  $client = $null
  try {
    $client = New-Object System.Net.Sockets.TcpClient
    $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne($ConnectTimeoutMs)) { return $false }
    $client.EndConnect($iar)

    $stream = $client.GetStream()
    $stream.ReadTimeout = $ReadTimeoutMs
    $stream.WriteTimeout = $ReadTimeoutMs
    $req = "GET http://$HealthHost/ HTTP/1.1`r`nHost: $HealthHost`r`nConnection: close`r`n`r`n"
    $bytes = [Text.Encoding]::ASCII.GetBytes($req)
    $stream.Write($bytes, 0, $bytes.Length)

    $buf = New-Object byte[] 128
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { return $false }
    $text = [Text.Encoding]::ASCII.GetString($buf, 0, $n)
    # 只认 shim 自己回的那句 "200 OK"。别的代理会回 "200 Connection Established"，
    # 那也是 200 但不代表这个 shim 的事件循环是活的。
    return [bool]($text -match '^HTTP/1\.[01] 200 OK')
  } catch { return $false }
  finally { if ($client) { $client.Close() } }
}

# ---------------------------------------------------------------------------
# 重启状态（落盘，守护重启后不会忘记"刚重启过"）
# ---------------------------------------------------------------------------
function Read-RestartState {
  param([string]$Path = $stateFile)
  $st = [pscustomobject]@{ LastRestart = 0; FailStreak = 0; GiveUpUntil = 0 }
  try {
    if (Test-Path $Path) {
      foreach ($line in Get-Content $Path -ErrorAction Stop) {
        $kv = $line.Split('=', 2)
        if ($kv.Count -ne 2) { continue }
        $v = 0
        if (-not [int]::TryParse($kv[1].Trim(), [ref]$v)) { continue }
        switch ($kv[0].Trim()) {
          'last_restart' { $st.LastRestart = $v }
          'fail_streak'  { $st.FailStreak  = $v }
          'giveup_until' { $st.GiveUpUntil = $v }
        }
      }
    }
  } catch { }
  return $st
}

function Write-RestartState($st, [string]$Path = $stateFile) {
  try {
    $text = "last_restart=$($st.LastRestart)`nfail_streak=$($st.FailStreak)`ngiveup_until=$($st.GiveUpUntil)`n"
    [System.IO.File]::WriteAllText($Path, $text, $utf8NoBom)
  } catch { }
}

# 探针恢复正常后清零失败计数，让下一次故障重新获得完整的重启预算。
function Reset-RestartState([string]$Path = $stateFile) {
  $st = Read-RestartState -Path $Path
  if ($st.FailStreak -ne 0 -or $st.GiveUpUntil -ne 0) {
    $st.FailStreak = 0
    $st.GiveUpUntil = 0
    Write-RestartState $st -Path $Path
  }
}

# 杀掉挂起的 shim（端口释放后，AutoDetect 里的 Start-Shim 才会拉起新的）。
function Stop-ShimProcess {
  $pat = 'Proxy-' + 'Shim.py'      # 拆开拼，避免本脚本自己的命令行被匹配
  $procs = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.CommandLine -like "*$pat*" -and $_.ProcessId -ne $PID })
  foreach ($p in $procs) {
    try {
      Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
      Write-WatchLog ("[KILL] 已终止无响应的 shim pid={0}" -f $p.ProcessId)
    } catch {
      Write-WatchLog ("[WARN] 终止 shim pid={0} 失败：{1}" -f $p.ProcessId, $_.Exception.Message)
    }
  }
  if ($procs.Count -gt 0) { return [int]$procs[0].ProcessId }
  return 0
}

# 判断这次允不允许重启：冷却期内跳过，连续失败到上限就暂停一段时间。
# 返回 restart / cooldown / giveup / noproc。
function Invoke-ShimRestartIfAllowed {
  $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $st = Read-RestartState
  if ($epoch -lt $st.GiveUpUntil) { return 'giveup' }
  if (($epoch - $st.LastRestart) -lt $RestartGapSeconds) { return 'cooldown' }

  $killed = Stop-ShimProcess
  if ($killed -eq 0 -and (Test-PortListening $ShimPort)) {
    # 端口还占着却找不到进程：盲目重启只会把 10815 变成"第二个 shim 起不来"，
    # 计一次失败让 giveup 兜底，等下轮再看。
    Write-WatchLog ("[WARN] 找不到 shim 进程但 {0} 仍在监听，跳过本次重启" -f $ShimPort)
    $st.FailStreak = $st.FailStreak + 1
    if ($st.FailStreak -ge $MaxRestarts) { $st.GiveUpUntil = $epoch + $GiveUpSeconds }
    Write-RestartState $st
    return 'noproc'
  }

  $st.LastRestart = $epoch
  $st.FailStreak = $st.FailStreak + 1
  if ($st.FailStreak -ge $MaxRestarts) { $st.GiveUpUntil = $epoch + $GiveUpSeconds }
  Write-RestartState $st
  Write-WatchLog ("[RESTART] shim 连续 2 次探针无响应，已杀 pid={0}；本轮第 {1}/{2} 次重启" -f $killed, $st.FailStreak, $MaxRestarts)
  return 'restart'
}

# ---------------------------------------------------------------------------
# 心跳保活看护（2026-12-16 新增）
# 背景：Keep-Mux-Alive.ps1 由 wscript 隐藏启动，原先既没有 trap 也没有任何监管——实测它
# 11:20 静默死亡，8 小时无人发现。后果不只是"没保活"：**香港桶的配置漂移检测就在这个循环里**，
# 于是 15:05 换血的新 IP 从没进入 HK xray（它到 19:24 仍在连 10:13 那批已烧掉的边缘 IP），
# 隧道每条连接首字节超时 → shim 兜底直连 → 用户看到"免费额度用完"，而 HK 其实还有额度。
# 判据用"进程在不在"而不是"快照新不新"：心跳被守卫暂停时进程仍活着并每 60s 写 paused，
# 那种情况下不该重启（重启也只会立刻再暂停，白烧一次握手）。
# ---------------------------------------------------------------------------
function Test-KeepAliveRunning {
  $pat = 'Keep-Mux-' + 'Alive.ps1'   # 拆开拼，避免本脚本自己的命令行被匹配
  $p = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
         Where-Object { $_.CommandLine -like "*$pat*" -and $_.ProcessId -ne $PID })
  return ($p.Count -gt 0)
}

# 心跳没了就重新拉起。副作用：可能启动一个隐藏 powershell 进程、写 data\keepalive_restart.state。
function Invoke-KeepAliveWatch {
  if ($KaWatchOff) { return }

  # 隧道当前不是全量在用就不该有心跳：proxy_mode=direct / quota（手机热点）时心跳自己的守卫会暂停，
  # 此时"没有活跃心跳"是正常状态，强行拉起只会白烧手机流量。读不到按"需要心跳"处理。
  $mode = ''
  try { $mode = ([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower() } catch { }
  if ($mode -and $mode -ne 'proxy') { return }

  if (Test-KeepAliveRunning) {
    Reset-RestartState -Path $kaStateFile
    return
  }

  $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $st = Read-RestartState -Path $kaStateFile
  if ($epoch -lt $st.GiveUpUntil) { return }
  if (($epoch - $st.LastRestart) -lt $KaRestartGap) { return }

  $st.LastRestart = $epoch
  $st.FailStreak = $st.FailStreak + 1
  if ($st.FailStreak -ge $KaMaxRestarts) { $st.GiveUpUntil = $epoch + $KaGiveUpSeconds }
  Write-RestartState $st -Path $kaStateFile

  $age = 'no-file'
  try {
    if (Test-Path $healthFile) {
      $sec = ((Get-Date) - (Get-Item $healthFile).LastWriteTime).TotalSeconds
      if ($sec -lt 0) { $sec = 0 }
      if ($sec -gt 2147483) { $sec = 2147483 }
      $age = [int]$sec
    }
  } catch { }

  $vbs = Join-Path $ProjectRoot 'Start-KeepAlive.vbs'
  if (-not (Test-Path $vbs)) {
    Write-WatchLog ("[WARN] 找不到 $vbs，无法拉起心跳保活")
    return
  }
  try {
    Start-Process -FilePath 'wscript.exe' -ArgumentList ('"' + $vbs + '"') -WindowStyle Hidden | Out-Null
    Write-WatchLog ("[KEEPALIVE] 心跳进程不在（proxy_mode={0}，tunnel_health {1}s 未更新），已拉起 Start-KeepAlive.vbs（第 {2}/{3} 次）" -f $(if ($mode) { $mode } else { '?' }), $age, $st.FailStreak, $KaMaxRestarts)
  } catch {
    Write-WatchLog ("[WARN] 拉起心跳失败：{0}" -f $_.Exception.Message)
  }
}

# ---------------------------------------------------------------------------
# 资源采样（定位内存泄露用，每 3 轮约 30 秒一行）
# ---------------------------------------------------------------------------
function Get-ProcStat([string]$Name, [string]$CmdLike) {
  $items = @(Get-CimInstance Win32_Process -Filter "Name='$Name'" -ErrorAction SilentlyContinue)
  if ($CmdLike) { $items = @($items | Where-Object { $_.CommandLine -like $CmdLike }) }
  $ws = 0; $priv = 0; $handles = 0; $count = 0
  foreach ($it in $items) {
    $p = Get-Process -Id $it.ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { continue }
    $count++
    $ws      += [int]($p.WorkingSet64 / 1MB)
    $priv    += [int]($p.PrivateMemorySize64 / 1MB)
    $handles += [int]$p.HandleCount
  }
  return [pscustomobject]@{ Count = $count; WsMB = $ws; PrivMB = $priv; Handles = $handles }
}

function Write-ResourceSample([int]$Round) {
  if ($SampleEvery -le 0 -or ($Round % $SampleEvery) -ne 0) { return }
  $header = 'time,shim_count,shim_ws_mb,shim_priv_mb,shim_handles,oc_count,oc_ws_mb,oc_priv_mb,oc_handles,xray_count,xray_ws_mb,xray_priv_mb,xray_handles'
  try {
    $shim = Get-ProcStat 'python.exe' ('*' + ('Proxy-' + 'Shim.py') + '*')
    $oc   = Get-ProcStat 'opencode.exe' '*serve*'
    $xray = Get-ProcStat 'xray.exe' ''
    $line = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12}' -f `
      (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),
      $shim.Count, $shim.WsMB, $shim.PrivMB, $shim.Handles,
      $oc.Count, $oc.WsMB, $oc.PrivMB, $oc.Handles,
      $xray.Count, $xray.WsMB, $xray.PrivMB, $xray.Handles

    if (-not (Test-Path $sampleFile)) {
      [System.IO.File]::WriteAllText($sampleFile, $header + "`r`n", $utf8NoBom)
    } elseif ((Get-Item $sampleFile).Length -gt 2MB) {
      Move-Item -Path $sampleFile -Destination "$sampleFile.1" -Force
      [System.IO.File]::WriteAllText($sampleFile, $header + "`r`n", $utf8NoBom)
    }
    [System.IO.File]::AppendAllText($sampleFile, $line + "`r`n", $utf8NoBom)
  } catch { }
}

# 手动锁定 TTL（2026-12-25，docs\bugs.md #23）：data\proxy_manual 内容为到期 epoch 秒，
# 0/空 = 永久。到期后删除文件并返回 $true，由主循环触发一次 AutoDetect（不等网络变化）。
function Remove-ExpiredManualLock {
  if (-not (Test-Path $manualFile)) { return $false }
  $raw = ''
  try { $raw = ([System.IO.File]::ReadAllText($manualFile)).Trim() } catch { }
  $until = [long]0
  if ($raw -match '^\d+$') { [void][long]::TryParse($raw, [ref]$until) }
  if ($until -le 0 -or [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -lt $until) { return $false }
  try { Remove-Item $manualFile -Force -ErrorAction Stop } catch { return $false }
  Write-WatchLog '[MANUAL] lock expired, removed proxy_manual; re-run AutoDetect'
  return $true
}

$probeFails = 0                       # 连续探针失败次数，连续 2 次才判挂起
$round = 0
$SampleEvery = Get-IntEnv 'CFST_SHIM_SAMPLE_EVERY' 3   # 每 N 轮采一次资源样本（默认 3 ≈ 30s）
$lastGiveUpLog = [datetime]::MinValue
$lastCoolLog = [datetime]::MinValue

$ConfirmSamples = Get-IntEnv 'CFST_NET_CONFIRM_SAMPLES' $ConfirmSamples
$ChangeHoldSec = Get-IntEnv 'CFST_NET_CHANGE_HOLD' $ChangeHoldSec
Write-WatchLog ("[START] 间隔 {0}s，校园 SSID={1}，每轮功能探针 127.0.0.1:{2}，身份确认 {3} 次/切换冷却 {4}s，心跳看护每 {5} 轮（{6}）" -f $Interval, $(if ($env:CFST_OPENCODE_CAMPUS_SSID) { $env:CFST_OPENCODE_CAMPUS_SSID } else { 'ZJPU-WLAN（默认）' }), $ShimPort, $ConfirmSamples, $ChangeHoldSec, $KaCheckEvery, $(if ($KaWatchOff) { '已关闭' } else { "启用，冷却 ${KaRestartGap}s/上限 $KaMaxRestarts" }))

while ($true) {
  $name = Get-NetworkName
  if (-not $name) { $name = '' }
  $now = Get-Date
  $round++

  $needRun = $false
  $reason = ''
  if ($name -match '未识别|Unidentified') {
    # 未识别的网络 = Windows 漫游/认证中的瞬时状态，不是网络身份。
    # 以前它被当成'非校园' → 写 direct，把隧道关掉（20:22:56 就是这一条）
    $pendingCount = 0
  } elseif ($name -and $name -ne $lastNet) {
    # 同一个新名字连续第 N 次读到才计数；读到别的（或空）就重新开始
    if ($name -eq $pendingNet) { $pendingCount++ } else { $pendingNet = $name; $pendingCount = 1 }
    # 先算 double 再夹到 [0, ChangeHoldSec]，最后才转 int：
    # 直接 [int](...) 在 $lastSwitchAt 还是初始哨兵值时会得到 -6.4e10 秒，
    # PowerShell 抛 InvalidCastIConvertible 并**打死守护**（2026-12-13 踩过）
    $holdSec = $ChangeHoldSec - ($now - $lastSwitchAt).TotalSeconds
    if ($holdSec -lt 0) { $holdSec = 0 }
    if ($holdSec -gt $ChangeHoldSec) { $holdSec = $ChangeHoldSec }
    $holdLeft = [int]$holdSec
    if ($pendingCount -ge $ConfirmSamples -and $holdLeft -le 0) {
      $needRun = $true
      $reason = 'net-change'
    } elseif ($pendingCount -eq 1 -or $holdLeft -le 0) {
      # 只在第一次看到新名字、或样本够了但还在冷却时记一行，避免 10 秒一行的噪音
      Write-WatchLog ("[HOLD] net={0} 样本 {1}/{2} 冷却剩余 {3}s，暂不改写 proxy_mode（切网抖动会白烧 mux 握手）" -f $name, $pendingCount, $ConfirmSamples, $holdLeft)
    }
  } elseif ($retryPending -and $now -ge $nextRetry) {
    $needRun = $true
    $reason = 'retry'
  } elseif (Test-ShimHealthy -Port $ShimPort) {
    # 探针通过：清掉失败计数与重启预算
    $probeFails = 0
    Reset-RestartState
  } else {
    # 探针失败：连续 2 次才判"挂起"，避免一次抖动就杀进程
    $probeFails++
    if ($probeFails -ge 2) {
      $verdict = Invoke-ShimRestartIfAllowed
      switch ($verdict) {
        'restart' {
          $needRun = $true
          $reason = 'shim-hung'
          $probeFails = 0
        }
        'giveup' {
          # 重启也救不回来：暂停一段时间，别把机器拖进无限重启
          if (($now - $lastGiveUpLog).TotalSeconds -ge 60) {
            $lastGiveUpLog = $now
            Write-WatchLog ("[GIVEUP] shim 连续重启 {0} 次仍无响应，暂停重启 {1} 分钟（{2}）" -f $MaxRestarts, [int]($GiveUpSeconds / 60), $stateFile)
          }
        }
        'cooldown' {
          if (($now - $lastCoolLog).TotalSeconds -ge 30) {
            $lastCoolLog = $now
            Write-WatchLog ("[COOL] shim 无响应，距上次重启不足 {0}s，本轮不重启" -f $RestartGapSeconds)
          }
        }
      }
    } else {
      Write-WatchLog ("[PROBE] shim 127.0.0.1:{0} 无响应（连续 {1}/2 次）" -f $ShimPort, $probeFails)
    }
  }

  # 心跳保活看护（2026-12-16）：每 KaCheckEvery 轮查一次进程在不在，没了就静默拉起。
  # 放在 shim 探针之后、net-change 判定之后，保证每轮都会执行（不依赖 needRun）。
  if ($KaCheckEvery -gt 0 -and ($round % $KaCheckEvery) -eq 0) { Invoke-KeepAliveWatch }

  # 手动锁定 TTL（2026-12-25，docs\bugs.md #23）：到期后每个轮询周期自动删锁并触发
  # 一次 AutoDetect，不用等网络变化（0/空 = 永久锁，不删）。
  $lockRemoved = Remove-ExpiredManualLock
  $lockPresent = Test-Path $manualFile
  if ($lockRemoved -and -not $needRun) { $needRun = $true; $reason = 'lock-expired' }

  # 手动锁定（2026-12-11；2026-12-25 加 TTL）：data\proxy_manual 有效期内，网络变化不再触发自动改写。
  # 只拦 net-change；shim 挂了（reason=shim-hung/retry）和锁过期（lock-expired）仍要走 AutoDetect。
  # 真正写 proxy_mode 的是 Set-OpencodeProxy.ps1，那里也有一道同样的守卫（双保险）。
  if ($needRun -and $reason -eq 'net-change' -and $lockPresent) {
    Write-WatchLog '[MANUAL] skip auto-switch (proxy_manual present)'
    $lastNet = $name
    $pendingCount = 0
    $needRun = $false
  }

  if ($needRun) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $child -Action AutoDetect *>&1
    $code = $LASTEXITCODE
    $ms = [int]$sw.Elapsed.TotalMilliseconds

    if ($code -eq 2) {
      $retryPending = $true
      $nextRetry = (Get-Date).AddSeconds(30)
      Write-WatchLog ("[WAIT] net={0} reason={1} 探针未通过，30s 后重试 {2}ms" -f $name, $reason, $ms)
    } else {
      $retryPending = $false
      $lastNet = $name
      $pendingCount = 0
      if ($reason -eq 'net-change') { $lastSwitchAt = Get-Date }
      $summary = ($out | Where-Object { $_ -match '^\[' } | Select-Object -Last 1)
      if (-not $summary) { $summary = '(no output)' }
      Write-WatchLog ("[RUN] net={0} reason={1} code={2} {3}ms :: {4}" -f $name, $reason, $code, $ms, $summary)
    }
  }

  Write-ResourceSample -Round $round
  if ($Once) { break }
  Start-Sleep -Seconds $Interval
}

exit 0
