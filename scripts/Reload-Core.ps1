param(
  [switch]$Check,     # 只报告漂移状态，不动作（诊断用）
  [switch]$Force,     # 即使没有漂移也强制重载一次
  [switch]$TrySelfHeal,      # 先试"杀 xray 让 v2rayN 自己拉起"（实测当前版本不会自愈，仅留给将来验证）
  [int]$WaitSelfHeal = 20,   # -TrySelfHeal 时等 v2rayN 自己拉起的秒数
  [int]$WaitRestart  = 40    # 重启 v2rayN 后等 10808 恢复的秒数
)

# ============================================================================
# 内核重载：让 v2rayN 真正把"更新后的订阅内容"应用到运行中的内核
# ============================================================================
# 背景（2026-11-08 实测）：v2rayN 对 ConfigType=Custom 的整包配置订阅，每 30 分钟会
# 把新内容下载进 guiConfigs\<profile>.json，但**不会重新应用到运行中的内核**——
# binConfigs\config.json 一直停在旧内容，xray 也一直用旧 IP。
# 后果：6 小时换血形同虚设（新 IP 进了订阅、进了 burned 冷却，却从没被使用），
# 且 Keep-Mux-Alive 的 alive/newconn 判据按新台账过滤、与实际连接交集为 0 → 完全失明。
#
# 本脚本比较"v2rayN 已下载的最新配置"（guiConfigs）与"内核在跑的配置"（binConfigs）
# 的节点 IP 集合，不一致就触发一次重载：
#   1) 先杀 xray，等 v2rayN 自己用最新配置拉起（最轻，不动 v2rayN 界面）
#   2) 等不到就兜底重启 v2rayN（会短暂断流，托盘图标重建）
#
# 两个必须的守卫：
#   * 只在运行配置的 remarks 是 CFST-AUTO-mux 时动作。用户切到别的节点时，
#     guiConfigs 里的 mux 配置和 binConfigs 永远"不一致"，不加这个守卫会一直杀内核。
#   * 必须提权运行（v2rayN 由 RunLevel=Highest 的计划任务拉起，普通权限杀不掉）。
#     故由计划任务 CFST-Reload-Core（RunLevel=Highest）调用，见 Start-ReloadCore.vbs。
# ============================================================================

$ErrorActionPreference = 'Continue'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

# .env：已有环境变量优先（与 Main.ps1 / Keep-Mux-Alive.ps1 一致）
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

$logFile = Join-Path $ProjectRoot 'data\core_reload.log'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Log([string]$Message) {
  $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message
  Write-Host $line
  try {
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 2MB) {
      Move-Item -Path $logFile -Destination ($logFile + '.1') -Force
    }
    [System.IO.File]::AppendAllText($logFile, ($line + "`r`n"), $utf8NoBom)
  } catch { }
}

function Test-Elevated {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---- v2rayN 路径解析（与 Keep-Mux-Alive.ps1 同一套规则）----
$ConfigPath = $env:CFST_V2RAYN_CONFIG
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
  $dbPath = $env:CFST_V2RAYN_DB
  if (-not [string]::IsNullOrWhiteSpace($dbPath)) {
    # <root>\guiConfigs\guiNDB.db -> <root>\binConfigs\config.json
    $ConfigPath = Join-Path (Split-Path (Split-Path $dbPath -Parent) -Parent) 'binConfigs\config.json'
  }
}
if ([string]::IsNullOrWhiteSpace($ConfigPath) -or -not (Test-Path $ConfigPath)) {
  Write-Log '[FAIL] 找不到 binConfigs\config.json（检查 CFST_V2RAYN_DB / CFST_V2RAYN_CONFIG）'
  exit 1
}
$V2rayNRoot = Split-Path (Split-Path $ConfigPath -Parent) -Parent
$GuiDir     = Join-Path $V2rayNRoot 'guiConfigs'
$V2rayNExe  = Join-Path $V2rayNRoot 'v2rayN.exe'

function Get-NodeIpsFromJson([string]$Path) {
  try {
    $j = Get-Content $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    return @($j.outbounds | Where-Object { $_.settings.vnext } | ForEach-Object { $_.settings.vnext[0].address } | Where-Object { $_ })
  } catch { return @() }
}
function Get-IpKey([string[]]$Ips) {
  if (-not $Ips) { return '' }
  return (($Ips | Sort-Object -Unique) -join ',')
}
function Test-Port([int]$Port) {
  return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}
function Get-XrayPids {
  return @(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessId })
}

$SocksPort = 10808
if ($env:CFST_LOCAL_SOCKS_PORT) { [int]::TryParse($env:CFST_LOCAL_SOCKS_PORT, [ref]$SocksPort) | Out-Null }

# ---- 运行中配置 ----
$runRaw = ''
try { $runRaw = Get-Content $ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop } catch { }
$runRemarks = ''
if ($runRaw) { try { $runRemarks = [string](($runRaw | ConvertFrom-Json).remarks) } catch { } }
$runIps   = Get-NodeIpsFromJson $ConfigPath
$runMtime = (Get-Item $ConfigPath).LastWriteTime

if ($runRemarks -ne 'CFST-AUTO-mux') {
  Write-Log ("[SKIP] 运行中的配置不是 mux 整包（remarks='{0}'），不做漂移重载" -f $runRemarks)
  exit 0
}

# ---- v2rayN 已下载的最新 mux 配置 ----
$latest = $null
if (Test-Path $GuiDir) {
  $latest = Get-ChildItem $GuiDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
    Where-Object {
      try { ([string]((Get-Content $_.FullName -Raw -Encoding UTF8) | ConvertFrom-Json).remarks) -eq 'CFST-AUTO-mux' } catch { $false }
    } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

if (-not $latest) {
  Write-Log '[SKIP] guiConfigs 里找不到 remarks=CFST-AUTO-mux 的配置，无从比较'
  exit 0
}

$newIps   = Get-NodeIpsFromJson $latest.FullName
$newMtime = $latest.LastWriteTime
$drift    = ((Get-IpKey $runIps) -ne (Get-IpKey $newIps))

if ($Check) {
  Write-Host ''
  Write-Host ("运行中 : {0}  mtime={1}  IP={2}" -f $ConfigPath, $runMtime, $runIps.Count)
  Write-Host ("最新   : {0}  mtime={1}  IP={2}" -f $latest.Name, $newMtime, $newIps.Count)
  Write-Host ("漂移   : {0}" -f $drift)
  if ($drift) {
    $added   = @($newIps | Where-Object { $runIps -notcontains $_ })
    $removed = @($runIps | Where-Object { $newIps -notcontains $_ })
    Write-Host ("  新增 {0} 个，移除 {1} 个" -f $added.Count, $removed.Count)
  }
  exit 0
}

if (-not $drift -and -not $Force) {
  exit 0   # 无漂移：静默退出，不写日志（每 10 轮调用一次，避免刷屏）
}

if (-not (Test-Elevated)) {
  Write-Log '[FAIL] 需要管理员权限才能重载内核（v2rayN 以 RunLevel=Highest 运行）；应由计划任务 CFST-Reload-Core 调用'
  exit 2
}

# ---- 重载 ----
$added   = @($newIps | Where-Object { $runIps -notcontains $_ })
$removed = @($runIps | Where-Object { $newIps -notcontains $_ })
Write-Log ("[DRIFT] 内核在跑的配置落后于订阅：新增 {0} 个 IP、移除 {1} 个（运行 mtime={2}，最新 mtime={3}）" -f $added.Count, $removed.Count, $runMtime, $newMtime)

$oldMtime = $runMtime
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# 实测（2026-11-08）：v2rayN **没有内核看门狗**——杀掉 xray 后 20 秒内不会自己拉起，
# 代理会一直死着（判据：旧 xray pid 13724 被杀后，20 秒内没有新进程、10808 未恢复）。
# 所以默认直接重启 v2rayN（实测约 8 秒恢复）。-TrySelfHeal 只留给将来验证新版本。
$selfHeal = $false
if ($TrySelfHeal) {
  $oldPids = Get-XrayPids
  Write-Log ("[RUN] 尝试杀 xray 让 v2rayN 自愈（pids={0}）" -f ($(if ($oldPids) { $oldPids -join ',' } else { '-' })))
  foreach ($p in $oldPids) {
    try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[OK] 已停止 xray pid={0}" -f $p) }
    catch { Write-Log ("[WARN] 停止 xray pid={0} 失败：{1}" -f $p, $_.Exception.Message) }
  }
  for ($i = 1; $i -le $WaitSelfHeal; $i++) {
    Start-Sleep -Seconds 1
    $pids = Get-XrayPids
    $mt   = (Get-Item $ConfigPath).LastWriteTime
    if ($pids -and ($pids | Where-Object { $oldPids -notcontains $_ }) -and $mt -ne $oldMtime -and (Test-Port $SocksPort)) {
      $selfHeal = $true
      break
    }
  }
  if ($selfHeal) { Write-Log ("[RELOAD] v2rayN 自行拉起内核（{0}s）" -f [int]$sw.Elapsed.TotalSeconds) }
  else { Write-Log ("[WARN] {0}s 内未自愈" -f $WaitSelfHeal) }
}

if (-not $selfHeal) {
  Write-Log '[RUN] 重启 v2rayN 以应用最新订阅'
  Get-CimInstance Win32_Process -Filter "Name='v2rayN.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
    try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop; Write-Log ("[OK] 已停止 v2rayN pid={0}" -f $_.ProcessId) }
    catch { Write-Log ("[WARN] 停止 v2rayN pid={0} 失败：{1}" -f $_.ProcessId, $_.Exception.Message) }
  }
  Start-Sleep -Seconds 2
  # 残留内核必须清掉，否则新 v2rayN 起内核会撞端口
  foreach ($p in (Get-XrayPids)) {
    try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[OK] 清理残留 xray pid={0}" -f $p) } catch { }
  }
  Start-Sleep -Seconds 1
  if (-not (Test-Path $V2rayNExe)) {
    Write-Log ("[FAIL] 找不到 {0}" -f $V2rayNExe)
    exit 1
  }
  Start-Process -FilePath $V2rayNExe -WorkingDirectory $V2rayNRoot
  Write-Log '[RUN] 已重新拉起 v2rayN'
  for ($i = 1; $i -le $WaitRestart; $i++) {
    Start-Sleep -Seconds 1
    if ((Test-Port $SocksPort) -and ((Get-Item $ConfigPath).LastWriteTime -ne $oldMtime)) { break }
  }
}

# ---- 校验 ----
Start-Sleep -Seconds 2
$finalIps   = Get-NodeIpsFromJson $ConfigPath
$finalMtime = (Get-Item $ConfigPath).LastWriteTime
$ok = ((Get-IpKey $finalIps) -eq (Get-IpKey $newIps)) -and (Test-Port $SocksPort)
if ($ok) {
  Write-Log ("[DONE] 重载完成：内核 IP 已与订阅一致（{0} 个，mtime={1}），10808 监听正常" -f $finalIps.Count, $finalMtime)
  exit 0
} else {
  Write-Log ("[FAIL] 重载后仍不一致：内核 IP={0} 个（mtime={1}），10808={2}" -f $finalIps.Count, $finalMtime, (Test-Port $SocksPort))
  exit 1
}
