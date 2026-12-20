param(
  [switch]$Restart,        # 即使已在运行也重启（换血后由 -Ensure 或心跳调用）
  [switch]$Ensure,         # 幂等自愈：配置比运行中的实例新（或实例/端口没了）才重启，否则零成本退出
  [switch]$Check,          # 只报告状态，不动作（诊断用）
  [switch]$Stop,           # 停止额度桶隧道实例
  [int]$WaitSeconds = 30   # 启动后等待 mixed 端口监听的秒数
)

# ============================================================================
# 额度桶隧道：本地起一个独立 xray 实例，跑 data\xray_hk_config.json
# ============================================================================
# 为什么单独一个实例：opencode 免费额度按源 IP 计。美国桶走 v2rayN（10808），
# 香港那台机器绑了两个 IPv4，各给一条 WS path（10818=hk-a / 10828=hk-b）；
# 阿里云机器只有一个出口 IP，走 443 上的 VLESS-WS（10838=aliyun）。本地一个 xray
# 实例同时开这些 mixed 入口，各套 outbound 互相隔离。与 v2rayN 完全隔离：v2rayN
# 每 30 分钟重载订阅都碰不到这些端口。
#
# 判据/守卫：
#   * CFST_TUNNEL_HK=0 且 CFST_TUNNEL_ALIYUN!=1 时不启动（只用美国桶）。
#   * 配置由 scripts\Gen-Sub.ps1 生成；**必须先有 xray_hk_config.json**，
#     否则这里不猜、直接 [FAIL]。
#   * 需要检查哪些端口由配置里的 inbounds 决定（配置缺省时按开关推导），
#     这样只启用 aliyun 时不会去等香港端口。
#   * 只在端口真的 Listen 且进程活着时才报 [OK]；端口起了但配置是旧的，
#     由 Keep-Mux-Alive 的漂移检测（配置内容哈希）触发 -Ensure 重启。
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
$PortAli = Get-IntEnv 'CFST_TUNNEL_PORT_ALIYUN' 10838
$ConfigFile = Join-Path $ProjectRoot 'data\xray_hk_config.json'

# 必需端口来自配置里实际声明的 inbounds（单一判据），配置不存在时按开关推导。
function Get-RequiredPorts {
  $ports = @()
  if (Test-Path $ConfigFile) {
    try {
      $j = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
      foreach ($ib in @($j.inbounds)) {
        $p = 0
        if ([int]::TryParse(('' + $ib.port), [ref]$p) -and $p -gt 0 -and $ports -notcontains $p) { $ports += $p }
      }
    } catch { }
  }
  if ($ports.Count -eq 0) {
    if ($env:CFST_TUNNEL_HK -ne '0') {
      foreach ($p in @($PortA, $PortB)) { if ($ports -notcontains $p) { $ports += $p } }
    }
    if ($env:CFST_TUNNEL_ALIYUN -eq '1') {
      if ($ports -notcontains $PortAli) { $ports += $PortAli }
    }
  }
  return @($ports | Sort-Object)
}

function Test-AllPortsReady([int[]]$Ports) {
  if (-not $Ports -or $Ports.Count -eq 0) { return $false }
  foreach ($p in $Ports) { if (-not (Test-Port $p)) { return $false } }
  return $true
}

function Get-PortStateText([int[]]$Ports) {
  if (-not $Ports -or $Ports.Count -eq 0) { return '(无)' }
  return (@($Ports | ForEach-Object { "{0}={1}" -f $_, (Test-Port $_) }) -join ' ')
}

$RequiredPorts = @(Get-RequiredPorts)
# "实例当前加载的是哪一份配置"的凭据：配置内容的 SHA256。
# 为什么不能用 mtime 判漂移：Gen-Sub 每 6 小时都会重写 xray_hk_config.json，但**边缘 IP 集合
# 未必变化**（实测 2026-12-17 08:15 那次重跑，内容除顺序外完全相同）。用 mtime 就会每次刷新
# 都重启一次 xray，白付约 30 次 TLS 握手；而握手次数正是本项目要压到 0 的量。
# 所以：内容哈希不同才重启；相同就零成本跳过。
$AppliedFile = Join-Path $ProjectRoot 'data\.xray_hk_config.applied'

function Get-ConfigHash {
  try {
    if (-not (Test-Path $ConfigFile)) { return '' }
    $alg = [System.Security.Cryptography.SHA256]::Create()
    try {
      $bytes = [System.IO.File]::ReadAllBytes($ConfigFile)
      # 注意 [BitConverter]:: 的类型括号——写成 BitConverter:: 会被 PowerShell 当成命令名，
      # 抛 CommandNotFoundException，被外层 catch 吞成"配置不可用"，于是每次都误重启。
      return ([BitConverter]::ToString($alg.ComputeHash($bytes))).Replace('-', '').ToLower()
    } finally { $alg.Dispose() }
  } catch { return '' }
}

function Read-AppliedHash {
  try {
    if (Test-Path $AppliedFile) { return ([System.IO.File]::ReadAllText($AppliedFile)).Trim().ToLower() }
  } catch { }
  return ''
}

function Write-AppliedHash([string]$Hash) {
  if (-not $Hash) { return }
  try { [System.IO.File]::WriteAllText($AppliedFile, $Hash, (New-Object System.Text.UTF8Encoding $false)) } catch { }
}

$pids = Get-HkPids

# ---- 只报告 ----
if ($Check) {
  Write-Host ''
  Write-Host ("配置   : {0}  exists={1}" -f $ConfigFile, (Test-Path $ConfigFile))
  if (Test-Path $ConfigFile) {
    Write-Host ("         mtime={0}" -f (Get-Item $ConfigFile).LastWriteTime)
  }
  Write-Host ("进程   : {0}" -f ($(if ($pids) { $pids -join ',' } else { '-' })))
  Write-Host ("端口   : {0}" -f (Get-PortStateText $RequiredPorts))
  if ($pids) {
    foreach ($p in $pids) {
      try { Write-Host ("          pid={0} start={1}" -f $p, (Get-Process -Id $p).StartTime) } catch { }
    }
  }
  Write-Host ("xray   : {0}" -f (Resolve-XrayPath))
  exit 0
}

# ---- 幂等自愈 -Ensure（2026-12-17 新增）----
# 语义：让"运行中的实例"与"配置文件"一致，可重复调用、无变化时零成本退出。
#   端口没监听 / 进程不在              → 重载
#   配置 mtime 晚于最早的实例启动时间   → 换过血但实例还是旧 IP → 重载
#   其余                              → [SKIP]，不动进程
# 为什么判据下沉到这里而不是留在 Keep-Mux-Alive：hk-a 与 hk-b 共用这一份
# xray_hk_config.json，"隧道是不是最新的"这个问题心跳、额度守护、人工排障都要问。
# 原先只有心跳知道怎么判——于是心跳一死（2026-12-16 实测死了 8 小时），换血的新 IP
# 就永远进不了隧道，表现为"HK 明明有额度却报限额"（docs\bugs.md #17）。
# 注意：这里**绝不用 -Restart 语义**去动进程。重启会丢掉全部 mux 会话，代价约 30 次
# TLS 握手，只在真的确认漂移时才付。
if ($Ensure) {
  $needRestart = $false
  $why = ''
  if (-not (Test-AllPortsReady $RequiredPorts)) {
    # 开机宽限（2026-12-17）：登录时 Start-TunnelHK.vbs 正在拉同一个实例，此刻"端口没监听"
    # 很可能只是它还没起完。直接判重启会和它抢，实测起了两个 xray（pid 20780/20892），
    # 后者撞不到端口报 [FAIL]、调用方收到退出码 1。等 5 秒复查一次再决定。
    $w = 0
    while ($w -lt 5 -and (-not (Test-AllPortsReady $RequiredPorts))) {
      Start-Sleep -Seconds 1
      $w++
    }
    # 宽限期内启动项可能已经把实例拉起来了，$pids 必须重新取一次，
    # 否则会走"进程不存在"分支再启一个，变成两个 xray 抢端口
    $pids = Get-HkPids
  }
  if (-not (Test-AllPortsReady $RequiredPorts)) {
    $needRestart = $true
    $why = ("端口未监听 {0}" -f (Get-PortStateText $RequiredPorts))
  } elseif (-not $pids -or @($pids).Count -eq 0) {
    $needRestart = $true
    $why = '实例进程不存在'
  } else {
    $oldest = $null
    foreach ($p in $pids) {
      try {
        $st = (Get-Process -Id $p -ErrorAction Stop).StartTime
        if (-not $oldest -or $st -lt $oldest) { $oldest = $st }
      } catch { }
    }
    if (-not $oldest) {
      $needRestart = $true
      $why = '取不到实例启动时间（进程可能正在退出）'
    } else {
      $cfg = Get-Item $ConfigFile -ErrorAction SilentlyContinue
      $curHash = Get-ConfigHash
      $applied = Read-AppliedHash
      if (-not $cfg) {
        $needRestart = $true
        $why = "配置文件不存在：$ConfigFile"
      } elseif (-not $curHash) {
        # 哈希算不出来（读盘失败等）时**不重启**：判据不明就动进程，等于用误判去换安全感，
        # 而每次误重启的代价是约 30 次 TLS 握手（正是本项目要压到 0 的量）。
        Write-Host '[SKIP] 算不出配置哈希（读盘失败？），本次不重启'
        exit 0
      } elseif ($applied -eq $curHash) {
        # 内容一致 → 不重启。这一条是 mtime 判据给不了的：Gen-Sub 每轮都会重写文件。
      } elseif (-not $applied) {
        # 没有加载标记（这个实例是在本次改造之前起的）：只有"实例确实比配置旧"才重启，
        # 否则就把当前内容认领为已加载版本，避免为了升级而白烧一轮握手。
        if ($cfg.LastWriteTime -gt $oldest) {
          $needRestart = $true
          $why = ("无加载标记，且配置 {0} 晚于实例启动 {1}" -f $cfg.LastWriteTime.ToString('MM-dd HH:mm:ss'), $oldest.ToString('MM-dd HH:mm:ss'))
        } else {
          Write-AppliedHash $curHash
          Write-Log ("[ADOPT] 实例比配置新，采纳当前内容哈希为已加载版本 sha256={0}" -f $curHash.Substring(0, 8))
        }
      } else {
        $needRestart = $true
        $why = ("配置内容已变化 applied={0} current={1}（换血后没重载）" -f $applied.Substring(0, 8), $curHash.Substring(0, 8))
      }
    }
  }

  if (-not $needRestart) {
    Write-Host ("[SKIP] 额度桶隧道与配置一致（pid={0}，{1} 监听中），Ensure 不重启" -f ($pids -join ','), ($RequiredPorts -join '/'))
    exit 0
  }
  Write-Log ("[ENSURE] 需要重载：{0}" -f $why)
  Write-Host ("[RUN] 检测到漂移，重启额度桶隧道：{0}" -f $why)
  $Restart = $true
}

# ---- 停止 ----
if ($Stop) {
  foreach ($p in $pids) {
    try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[STOP] 已停止额度桶隧道 xray pid={0}" -f $p) }
    catch { Write-Log ("[WARN] 停止 pid={0} 失败：{1}" -f $p, $_.Exception.Message) }
  }
  exit 0
}

# ---- 功能开关 ----
if (($env:CFST_TUNNEL_HK -eq '0') -and ($env:CFST_TUNNEL_ALIYUN -ne '1')) {
  Write-Host '[OK] CFST_TUNNEL_HK=0 且 CFST_TUNNEL_ALIYUN!=1，额度桶隧道未启用'
  exit 0
}

if (-not (Test-Path $ConfigFile)) {
  Write-Log ("[FAIL] 找不到 {0}：先跑 scripts\Gen-Sub.ps1 生成（需要 CFST_HK_* 或 CFST_ALIYUN_* 配置）" -f $ConfigFile)
  exit 1
}

$xray = Resolve-XrayPath
if (-not $xray) {
  Write-Log '[FAIL] 找不到 xray.exe：设置 CFST_XRAY_PATH，或让 CFST_V2RAYN_DB 指向 v2rayN 的 guiNDB.db'
  exit 1
}
$asset = Resolve-XrayAsset $xray
if ($asset) { $env:XRAY_LOCATION_ASSET = $asset }

# ---- 已在运行：非 -Restart 且所有必需端口都在监听 → 什么都不做 ----
if ($pids -and -not $Restart -and (Test-AllPortsReady $RequiredPorts)) {
  Write-Host ("[SKIP] 额度桶隧道已在运行（pid={0}，{1} 监听中）" -f ($pids -join ','), ($RequiredPorts -join '/'))
  exit 0
}

# ---- 清掉旧实例（含"进程活着但端口没起"的半死状态）----
foreach ($p in $pids) {
  try { Stop-Process -Id $p -Force -ErrorAction Stop; Write-Log ("[KILL] 停止旧额度桶隧道 xray pid={0}" -f $p) }
  catch { Write-Log ("[WARN] 停止 pid={0} 失败：{1}" -f $p, $_.Exception.Message) }
}
# 等端口释放，避免新实例撞端口而静默失败
for ($i = 1; $i -le 10; $i++) {
  if (@($RequiredPorts | Where-Object { Test-Port $_ }).Count -eq 0) { break }
  Start-Sleep -Milliseconds 500
}
if (@($RequiredPorts | Where-Object { Test-Port $_ }).Count -gt 0) {
  Write-Log ("[FAIL] 端口 {0} 仍被占用（不是本脚本起的 xray？），放弃启动" -f ($RequiredPorts -join '/'))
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
Write-Log ("[RUN] 启动额度桶隧道 xray pid={0}（配置 {1}，asset={2}，端口 {3}）" -f $proc.Id, $ConfigFile, $(if ($asset) { $asset } else { '-' }), ($RequiredPorts -join '/'))

$ok = $false
for ($i = 1; $i -le $WaitSeconds; $i++) {
  if ($proc.HasExited) { break }
  if (Test-AllPortsReady $RequiredPorts) { $ok = $true; break }
  Start-Sleep -Seconds 1
}

if (-not $ok) {
  $tail = ''
  try { $tail = (Get-Content (Join-Path $ProjectRoot 'data\xray_hk.log') -Tail 5 -ErrorAction SilentlyContinue) -join ' | ' } catch { }
  Write-Log ("[FAIL] {0}s 内未就绪：alive={1} {2}；xray log: {3}" -f `
      $WaitSeconds, (-not $proc.HasExited), (Get-PortStateText $RequiredPorts), $tail.Substring(0, [Math]::Min(400, $tail.Length)))
  exit 1
}

Write-Log ("[DONE] 额度桶隧道就绪：pid={0}，mixed={1}" -f $proc.Id, (($RequiredPorts | ForEach-Object { "127.0.0.1:$_" }) -join ', '))
# 记下"这个实例加载的是哪一份内容"，供下次 -Ensure 比较。写在这里（而不是启动前）是故意的：
# 启动失败时绝不能把未生效的配置认领成已加载。
Write-AppliedHash (Get-ConfigHash)
exit 0
