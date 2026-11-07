param(
  [int]$Interval = 0,        # 心跳间隔（秒），0 = 读 CFST_KEEPALIVE_INTERVAL（默认 6）
  [int]$Concurrency = 0,     # 每轮并发请求数 = 要保活的 mux 会话数，0 = 读 CFST_KEEPALIVE_CONCURRENCY（默认 30）
  [int]$SocksPort = 0,       # 0 = 读 CFST_LOCAL_SOCKS_PORT（默认 10808）
  [string]$TargetHost = '',  # 0 = 读 CFST_KEEPALIVE_TARGET（默认 cp.cloudflare.com）
  [string]$TargetPath = '/generate_204',
  [int]$LogEveryRounds = 10,
  [switch]$Once              # 只跑一轮就退出（调试用）
)

# ============================================================================
# 心跳保活：把 30 条 mux 会话一直吊着，让每个 CF IP 一辈子只握 1 次手
# ============================================================================
# 依据（2026-11-07 实测）：
#   - mux 会话空闲约 9 秒就被回收（+9s 时 29 条掉到 9 条，+24s 只剩 1 条）
#   - 每 6 秒发一轮 30 个请求后，会话数稳定在 30~31，且 110 秒内节点集合 100% 重合
#     （= 同一批节点在复用，没有产生新的 TLS 握手）
# 校园网按"每个目的 IP 的 TLS 握手次数"记账，握手次数不增长就不会被封。
#
# 目标域名必须"走均衡器"：本项目自己的源站域名命中路由里的直连规则（XShell），
# 直连不经过隧道 = 等于没心跳（踩过：发 30 个请求，到节点的连接数 0）。
# 这里默认打 Cloudflare 的 204 探测端点，走 catch-all 均衡器，流量极小。
#
# 为什么每轮要 30 个并发：balancer 是 roundRobin，一个连接换一个 outbound，
# 30 个并发才会命中 30 个节点、各建立/复用自己的 mux 会话。
# 用 Connection: close 是为了防止 curl 复用连接导致只发出几个请求。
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

if ($Interval -le 0) { $Interval = Get-IntEnv 'CFST_KEEPALIVE_INTERVAL' 6 }
if ($Concurrency -le 0) { $Concurrency = Get-IntEnv 'CFST_KEEPALIVE_CONCURRENCY' 30 }
if ($SocksPort -le 0) { $SocksPort = Get-IntEnv 'CFST_LOCAL_SOCKS_PORT' 10808 }
if (-not $TargetHost) {
  $TargetHost = $env:CFST_KEEPALIVE_TARGET
  if (-not $TargetHost) { $TargetHost = 'cp.cloudflare.com' }
}
if ($Interval -lt 3) { $Interval = 3 }
if ($Interval -gt 8) {
  Write-Host "[WARN] 心跳间隔 ${Interval}s 超过 mux 会话空闲存活窗口（实测约 9 秒），会话会反复重建，等于没保活"
}

$curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
if (-not $curl) {
  Write-Host '[FAIL] 找不到 curl.exe（Windows 10 1803+ 自带），心跳保活无法运行'
  exit 1
}

$logFile = Join-Path $ProjectRoot 'data\mux_health.log'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Health([string]$Message) {
  try {
    [System.IO.File]::AppendAllText($logFile, ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message + "`r`n"), $utf8NoBom)
  } catch { }
}

function Invoke-LogRotation {
  try {
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 2MB) {
      Move-Item -Path $logFile -Destination ($logFile + '.1') -Force
    }
  } catch { }
}

function Get-NodeIps {
  $f = Join-Path $ProjectRoot 'data\surviving_ips.txt'
  if (-not (Test-Path $f)) { return @() }
  return @(Get-Content $f -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Test-SocksReady {
  return [bool](Get-NetTCPConnection -LocalPort $SocksPort -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Get-AliveSessions([string[]]$NodeIps) {
  if (-not $NodeIps -or $NodeIps.Count -eq 0) { return -1 }
  return @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
    Where-Object { $NodeIps -contains $_.RemoteAddress }).Count
}

$urls = @()
for ($i = 1; $i -le $Concurrency; $i++) { $urls += "http://$TargetHost$TargetPath?k=$i" }

$curlBaseArgs = @(
  '--parallel', '--parallel-max', "$Concurrency",
  '-H', 'Connection: close',
  '-x', "socks5h://127.0.0.1:$SocksPort",
  '-w', "%{http_code}\n"
)

Write-Host "[RUN] 心跳保活启动：每 ${Interval}s 发 $Concurrency 个请求 -> http://$TargetHost$TargetPath（socks 127.0.0.1:$SocksPort）"
Write-Health "[START] interval=${Interval}s concurrency=$Concurrency target=$TargetHost$TargetPath"

$nodeIps = Get-NodeIps
$round = 0
$badStreak = 0
$backoff = 1
$waitLogged = $false

while ($true) {
  if (-not (Test-SocksReady)) {
    if (-not $waitLogged) {
      Write-Host "[WARN] 本地 socks 端口 $SocksPort 未监听（v2rayN 内核没开？），等待中"
      Write-Health "[WAIT] socks $SocksPort 未监听"
      $waitLogged = $true
    }
    Start-Sleep -Seconds 5
    continue
  }
  $waitLogged = $false

  $round++
  if (($round % 30) -eq 1) { $nodeIps = Get-NodeIps }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $codes = @()
  try {
    # 冷启动（头两轮）或链路异常时给足时间：30 条 mux 会话要逐个握手，5 秒建不完
    $maxTime = if ($round -le 2 -or $badStreak -ge 2) { 20 } else { 6 }
    $curlArgs = @('-s', '-o', 'NUL', '--max-time', "$maxTime") + $curlBaseArgs + $urls
    $codes = @(& $curl $curlArgs 2>$null)
  } catch {
    $codes = @()
  }
  $sw.Stop()

  $ok = @($codes | Where-Object { $_ -eq '204' -or $_ -eq '200' }).Count
  $total = @($codes | Where-Object { $_.Trim() }).Count
  $alive = Get-AliveSessions $nodeIps

  $healthy = ($ok -ge [Math]::Max(1, [int]($Concurrency * 0.8)))
  if ($healthy) {
    if ($badStreak -ge 3) {
      $recMsg = "round=$round ok=$ok/$total alive=$alive 链路恢复"
      Write-Host "[OK] $recMsg"
      Write-Health "[OK] $recMsg"
    }
    $badStreak = 0
    $backoff = 1
  } else {
    $badStreak++
    # 自适应退避：链路已经不行时继续按 6 秒高频猛打只会把它彻底打死
    # （2026-11-07 实测：30 路 × 6 秒跑约 5 分钟后，整条链路连同 google 一起超时）
    $backoff = [Math]::Min(8, [Math]::Max(1, [int]([Math]::Pow(2, [Math]::Max(0, $badStreak - 1)))))
  }

  $shouldLog = ($round % $LogEveryRounds -eq 0) -or ($badStreak -eq 3)
  if ($shouldLog) {
    $msg = "round=$round ok=$ok/$total alive=$alive backoff=$backoff elapsed_ms=$([int]$sw.Elapsed.TotalMilliseconds)"
    $tag = if ($healthy) { '[OK]' } else { '[WARN]' }
    if (-not $healthy) { Write-Host "$tag $msg" }
    Write-Health "$tag $msg"
    Invoke-LogRotation
  }

  if ($Once) { break }

  $sleepMs = [int](($Interval * $backoff * 1000) - $sw.Elapsed.TotalMilliseconds)
  if ($sleepMs -lt 200) { $sleepMs = 200 }
  Start-Sleep -Milliseconds $sleepMs
}

if ($Once) {
  Write-Host "[DONE] 单轮完成：ok=$ok/$total alive=$alive"
  exit 0
}
