param(
  [int]$Interval = 0,   # 轮询间隔（秒），0 = 读 CFST_PROXY_WATCH_INTERVAL（默认 10）
  [switch]$Once         # 只跑一轮就退出（调试用）
)

# ============================================================================
# opencode 代理自动切换守护：网络变了就自动开/关代理，不需要用户手动跑命令
# ============================================================================
# 判据与动作全部在 Set-OpencodeProxy.ps1 -Action AutoDetect 里（网络身份 = SSID，
# 不是连通性测试）。本脚本只负责"什么时候去跑它"：
#   - 每 Interval 秒读一次当前网络名（进程内调用，几十毫秒，零流量）
#   - 网络名变了 → 跑一次 AutoDetect（它自己会判断要不要改、要不要重启）
#   - AutoDetect 返回 2（判定该走隧道但 10808 没监听）→ 30 秒后重试，
#     避免 v2rayN 还没起来时把 opencode 指向一个连不通的代理
#   - 状态没变就什么都不做（幂等；顺带避免频繁写用户环境变量——
#     连续 SetEnvironmentVariable 会广播 WM_SETTINGCHANGE，遇到卡死的窗口进程会把脚本拖住）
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

Write-WatchLog ("[START] 间隔 {0}s，校园 SSID={1}" -f $Interval, $(if ($env:CFST_OPENCODE_CAMPUS_SSID) { $env:CFST_OPENCODE_CAMPUS_SSID } else { 'ZJPU-WLAN（默认）' }))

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
