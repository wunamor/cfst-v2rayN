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
$retryPending = $false
$nextRetry = [datetime]::MinValue

# shim 体检：HTTPS_PROXY 永久指向它，所以 shim 一挂 opencode 就挂，每轮都查。
# （端口探测走进程内 CIM，约 50ms、零流量，不需要额外节流）
$ShimPort = 10815
$pp = 0
if ([int]::TryParse([Environment]::GetEnvironmentVariable('CFST_PROXY_SHIM_PORT'), [ref]$pp) -and $pp -gt 0) { $ShimPort = $pp }

function Test-PortListening([int]$Port) {
  try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) }
  catch { return $false }
}

Write-WatchLog ("[START] 间隔 {0}s，校园 SSID={1}，每轮体检 shim 端口 {2}" -f $Interval, $(if ($env:CFST_OPENCODE_CAMPUS_SSID) { $env:CFST_OPENCODE_CAMPUS_SSID } else { 'ZJPU-WLAN（默认）' }), $ShimPort)

while ($true) {
  $name = Get-NetworkName
  if (-not $name) { $name = '' }
  $now = Get-Date

  $needRun = $false
  $reason = ''
  if ($name -ne $lastNet) {
    $needRun = $true
    $reason = 'net-change'
  } elseif ($retryPending -and $now -ge $nextRetry) {
    $needRun = $true
    $reason = 'retry'
  } elseif (-not (Test-PortListening $ShimPort)) {
    # HTTPS_PROXY 永久指向 shim，shim 死了就等于 opencode 死了。
    # 借 AutoDetect 把它捞回来（该函数内部会 Start-Shim）。
    $needRun = $true
    $reason = 'shim-down'
  }

  if ($needRun) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $child -Action AutoDetect *>&1
    $code = $LASTEXITCODE
    $ms = [int]$sw.Elapsed.TotalMilliseconds

    if ($code -eq 2) {
      $retryPending = $true
      $nextRetry = (Get-Date).AddSeconds(30)
      Write-WatchLog ("[WAIT] net={0} reason={1} 端口未监听，30s 后重试 {2}ms" -f $name, $reason, $ms)
    } else {
      $retryPending = $false
      $lastNet = $name
      $summary = ($out | Where-Object { $_ -match '^\[' } | Select-Object -Last 1)
      if (-not $summary) { $summary = '(no output)' }
      Write-WatchLog ("[RUN] net={0} reason={1} code={2} {3}ms :: {4}" -f $name, $reason, $code, $ms, $summary)
    }
  }

  if ($Once) { break }
  Start-Sleep -Seconds $Interval
}

exit 0
