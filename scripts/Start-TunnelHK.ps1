param(
  [switch]$Restart,        # 即使已在运行也重启（换血后由 Keep-Mux-Alive 调用）
  [switch]$Check,          # 只报告状态，不动作（诊断用）
  [switch]$Stop,           # 停止香港隧道实例
  [int]$WaitSeconds = 30   # 启动后等待两个 mixed 端口监听的秒数
)

# ============================================================================
# 香港额度桶隧道：本地起一个独立 xray 实例，跑 data\xray_hk_config.json
# ============================================================================
# 为什么单独一个实例：opencode 免费额度按源 IP 计。美国桶走 v2rayN（10808），
# 香港那台机器绑了两个 IPv4，各给一条 WS path，本地一个 xray 实例同时开两个
# mixed 入口（10818=hk-a / 10828=hk-b），两套 outbound 各自均衡到 30 个 CF 边缘
# IP。与 v2rayN 完全隔离：v2rayN 每 30 分钟重载订阅都碰不到这两个端口。
#
# 判据/守卫：
#   * CFST_TUNNEL_HK=0 时不启动（只用美国桶）。
#   * 配置由 scripts\Gen-Sub.ps1 生成；**必须先有 xray_hk_config.json**，
#     否则这里不猜、直接 [FAIL]。
#   * 只在端口真的 Listen 且进程活着时才报 [OK]；端口起了但配置是旧的，
#     由 Keep-Mux-Alive 的漂移检测（配置 mtime > 进程启动时间）触发 -Restart。
#   * 日志 data\tunnel_hk.log（>1MB 轮转 .1）。
# 由根目录 Start-TunnelHK.vbs 静默启动（无窗口），已挂用户启动目录。
# ============================================================================

$ErrorActionPreference = 'Continue'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

# .env：已有环境变量优先（与其余脚本一致）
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

$logFile = Join-Path $ProjectRoot 'data\tunnel_hk.log'
$utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Log([string]$Message) {
  $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message
  Write-Host $line
  try {
    if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 1MB) {
      Move-Item -Path $logFile -Destination ($logFile + '.1') -Force
    }
    [System.IO.File]::AppendAllText($logFile, ($line + "`r`n"), $utf8NoBom)
  } catch { }
}

function Get-IntEnv([string]$Name, [int]$Default) {
  $v = 0
  $raw = [Environment]::GetEnvironmentVariable($Name)
  if ([int]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
  return $Default
}

function Test-Port([int]$Port) {
  return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}

# 只认命令行里带 xray_hk_config.json 的 xray 实例，绝不误杀 v2rayN 的内核
function Get-HkPids {
  return @(Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains('xray_hk_config.json') } |
    ForEach-Object { [int]$_.ProcessId })
}

# xray.exe：优先 CFST_XRAY_PATH；否则由 CFST_V2RAYN_DB 推导 <v2rayN 根>\bin\xray\xray.exe
function Resolve-XrayPath {
  if ($env:CFST_XRAY_PATH -and (Test-Path $env:CFST_XRAY_PATH)) { return $env:CFST_XRAY_PATH }
  $db = $env:CFST_V2RAYN_DB
  if (-not [string]::IsNullOrWhiteSpace($db)) {
    $root = Split-Path (Split-Path $db -Parent) -Parent
    $cand = Join-Path $root 'bin\xray\xray.exe'
    if (Test-Path $cand) { return $cand }
  }
  return ''
}

# xray 需要 geoip/geosite 资源文件（分流规则里有 geoip:cn / geosite:cn）。
# v2rayN 自己会设 XRAY_LOCATION_ASSET；我们手动起实例必须自己设，否则启动即退出。
function Resolve-XrayAsset([string]$XrayPath) {
  if ($env:CFST_XRAY_ASSET -and (Test-Path $env:CFST_XRAY_ASSET)) { return $env:CFST_XRAY_ASSET }
  if ($XrayPath) {
    $binDir = Split-Path (Split-Path $XrayPath -Parent) -Parent
    if (Test-Path (Join-Path $binDir 'geoip.dat')) { return $binDir }
    if (Test-Path (Join-Path $binDir 'bin')) { return (Join-Path $binDir 'bin') }
  }
  return ''
}

$PortA = Get-IntEnv 'CFST_TUNNEL_PORT_HK_A' 10818
$PortB = Get-IntEnv 'CFST_TUNNEL_PORT_HK_B' 10828
$ConfigFile = Join-Path $ProjectRoot 'data\xray_hk_config.json'

$pids = Get-HkPids

# ---- 只报告 ----
if ($Check) {
  Write-Host ''
  Write-Host ("配置   : {0}  exists={1}" -f $ConfigFile, (Test-Path $ConfigFile))
  if (Test-Path $ConfigFile) {
    Write-Host ("         mtime={0}" -f (Get-Item $ConfigFile).LastWriteTime)
  }
  Write-Host ("进程   : {0}" -f ($(if ($pids) { $pids -join ',' } else { '-' })))
  Write-Host ("端口   : {0}={1}  {2}={3}" -f $PortA, (Test-Port $PortA), $PortB, (Test-Port $PortB))
  if ($pids) {
    foreach ($p in $pids) {
      try { Write-Host ("          pid={0} start={1}" -f $p, (Get-Process -Id $p).StartTime) } catch { }
    }
  }
  Write-Host ("xray   : {0}" -f (Resolve-XrayPath))
  exit 0
}

# ---- 停止 ----
if ($Stop) {
  foreach ($p in $pids) {
    try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[STOP] 已停止香港隧道 xray pid={0}" -f $p) }
    catch { Write-Log ("[WARN] 停止 pid={0} 失败：{1}" -f $p, $_.Exception.Message) }
  }
  exit 0
}

# ---- 功能开关 ----
if ($env:CFST_TUNNEL_HK -eq '0') {
  Write-Host '[OK] CFST_TUNNEL_HK=0，香港额度桶隧道未启用'
  exit 0
}

if (-not (Test-Path $ConfigFile)) {
  Write-Log ("[FAIL] 找不到 {0}：先跑 scripts\Gen-Sub.ps1 生成（需要 CFST_HK_HOST / CFST_HK_PATH_A / CFST_HK_PATH_B）" -f $ConfigFile)
  exit 1
}

$xray = Resolve-XrayPath
if (-not $xray) {
  Write-Log '[FAIL] 找不到 xray.exe：设置 CFST_XRAY_PATH，或让 CFST_V2RAYN_DB 指向 v2rayN 的 guiNDB.db'
  exit 1
}
$asset = Resolve-XrayAsset $xray
if ($asset) { $env:XRAY_LOCATION_ASSET = $asset }

# ---- 已在运行：非 -Restart 且两个端口都在监听 → 什么都不做 ----
if ($pids -and -not $Restart -and (Test-Port $PortA) -and (Test-Port $PortB)) {
  Write-Host ("[SKIP] 香港隧道已在运行（pid={0}，{1}/{2} 监听中）" -f ($pids -join ','), $PortA, $PortB)
  exit 0
}

# ---- 清掉旧实例（含"进程活着但端口没起"的半死状态）----
foreach ($p in $pids) {
  try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[KILL] 停止旧香港隧道 xray pid={0}" -f $p) }
  catch { Write-Log ("[WARN] 停止 pid={0} 失败：{1}" -f $p, $_.Exception.Message) }
}
# 等端口释放，避免新实例撞端口而静默失败
for ($i = 1; $i -le 10; $i++) {
  if (-not (Test-Port $PortA) -and -not (Test-Port $PortB)) { break }
  Start-Sleep -Milliseconds 500
}
if ((Test-Port $PortA) -or (Test-Port $PortB)) {
  Write-Log ("[FAIL] 端口 {0}/{1} 仍被占用（不是本脚本起的 xray？），放弃启动" -f $PortA, $PortB)
  exit 1
}

# ---- 启动 ----
# 注意：**不要**给 Start-Process 加 -RedirectStandardOutput/-Error。PS 5.1 在重定向时
# 会以 bInheritHandles=TRUE 创建子进程，导致 xray 继承父进程的 stdout 管道句柄——
# 父进程（本脚本）早退出了，管道却一直被 xray 吊着，调用方（如自动化工具/计划任务的
# 输出采集）会以为脚本没结束而一直等。xray 自己的日志由配置里的 log.output 写到
# data\xray_hk.log，启动前的配置自检也覆盖了 99% 的失败原因，不需要这两个重定向。
$testOut = & $xray run -test -c $ConfigFile 2>&1
if ($LASTEXITCODE -ne 0) {
  $detail = (($testOut | Select-Object -Last 5) -join ' | ')
  Write-Log ("[FAIL] 配置自检不通过（xray run -test 退出码 {0}）：{1}" -f $LASTEXITCODE, $detail.Substring(0, [Math]::Min(500, $detail.Length)))
  exit 1
}

$argLine = 'run -c ' + $(if ($ConfigFile -match '\s') { '"' + $ConfigFile + '"' } else { $ConfigFile })
try {
  $proc = Start-Process -FilePath $xray -ArgumentList $argLine -WorkingDirectory $ProjectRoot `
    -WindowStyle Hidden -PassThru
} catch {
  Write-Log ("[FAIL] 启动 xray 失败：{0}" -f $_.Exception.Message)
  exit 1
}
Write-Log ("[RUN] 启动香港隧道 xray pid={0}（配置 {1}，asset={2}）" -f $proc.Id, $ConfigFile, $(if ($asset) { $asset } else { '-' }))

$ok = $false
for ($i = 1; $i -le $WaitSeconds; $i++) {
  if ($proc.HasExited) { break }
  if ((Test-Port $PortA) -and (Test-Port $PortB)) { $ok = $true; break }
  Start-Sleep -Seconds 1
}

if (-not $ok) {
  $tail = ''
  try { $tail = (Get-Content (Join-Path $ProjectRoot 'data\xray_hk.log') -Tail 5 -ErrorAction SilentlyContinue) -join ' | ' } catch { }
  Write-Log ("[FAIL] {0}s 内未就绪：alive={1} {2}={3} {4}={5}；xray log: {6}" -f `
      $WaitSeconds, (-not $proc.HasExited), $PortA, (Test-Port $PortA), $PortB, (Test-Port $PortB), $tail.Substring(0, [Math]::Min(400, $tail.Length)))
  exit 1
}

Write-Log ("[DONE] 香港隧道就绪：pid={0}，hk-a=127.0.0.1:{1}，hk-b=127.0.0.1:{2}" -f $proc.Id, $PortA, $PortB)
exit 0
