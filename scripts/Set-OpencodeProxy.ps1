param(
  [ValidateSet('On', 'Off', 'Status', 'AutoDetect', 'Clear', 'Lock', 'Unlock')]
  [string]$Action = 'Status',
  [string]$Mode = '',          # Lock 用：proxy | direct | quota
  [int]$TtlMinutes = 0,        # Lock 用：锁定时长（分钟）；0 = 永久
  [switch]$Probe,
  [switch]$NoRestart      # 不重启 opencode 后台服务（调试用）
)

# ============================================================================
# opencode 直连 / 走隧道的自动切换（Proxy-Shim 方案，2026-11-08 定案）
# ============================================================================
# 结论先说：**不再按网络改环境变量**。HTTPS_PROXY 永久指向本地 shim
# （默认 http://127.0.0.1:10815），切网只是往 data\proxy_mode 写一行
# 'direct' / 'proxy' / 'quota'，由 shim 逐条连接决定去向：
#   proxy  → HTTP CONNECT 给 v2rayN 的 mixed 入口（10808）→ 走 CF 隧道（校园）
#   direct → 自己直连目标站
#   quota  → 仅额度主机（opencode.ai 及其子域）走隧道，其余直连（热点，默认）
#   proxy 但隧道没起来 → shim 自动降级直连（日志 [FALLBACK]），不把调用方打死
# 非校园时写哪种模式由 CFST_HOTSPOT_MODE 决定（默认 quota，见 docs\bugs.md #23）。
#
# ---- 为什么废弃"改环境变量 + 重启服务"的老做法（实测踩坑）----
# 环境变量只对新进程生效，而真正发请求的是常驻的 `opencode serve --service`，
# 它的环境在启动那一刻就定格。守护进程改完变量再去 `opencode service restart`，
# 会和一个**切网前就存在的 opencode 客户端**抢着拉起服务：那个客户端进程环境里
# 还带着旧值，它一拉起就把新值污染回去，重启赢不了这个竞态。
# 实测（2026-11-08 热点 lyc-phone）：守护 14:00:19 报 `[RESTART] ok`，但 14:00:15
# 由旧客户端（pid 6324，13:59:24 启动）拉起的 serve（pid 22804）才是活着的实例，
# 它的 HTTPS_PROXY 仍是校园时代的 10808 —— 判据看起来一切正常，实际没切过来。
# 现在环境变量恒定不变，竞态从根上消失，也不再需要重启任何进程。
#
# ---- 另一个坑：不要用 [Environment]::SetEnvironmentVariable ----
# 实测（2026-11-08）：它每次都广播 WM_SETTINGCHANGE，本机有挂起窗口时单次调用
# 18.3 秒，连写 7 个变量直接把脚本挂死。改成直写 HKCU\Environment + 自己用
# SendMessageTimeout（100ms + SMTO_ABORTIFHUNG）广播，注册表写入 13ms、整套 <50ms。
# 因为现在只在**首次迁移**时才动环境变量，这条路径已经极少走到了。
#
# ---- 判据为什么是"网络身份"而不是连通性（2026-11-08 实测）----
# 校园与热点下 api/models.opencode.ai **都能直连成功**（两域名同时解析到
# 104.20.32.17 与 172.66.173.149，撞上哪个纯看运气），"通/不通"根本区分不了，
# 反而会把校园网误判成"不需要代理"。所以按默认路由网卡的连接名（SSID）判定。
#
# 用法：
#   .\scripts\Set-OpencodeProxy.ps1 -Action AutoDetect   # 按 SSID 自动决定（守护调它）
#   .\scripts\Set-OpencodeProxy.ps1 -Action On / Off     # 手动强制 隧道 / 直连
#   .\scripts\Set-OpencodeProxy.ps1 -Action Lock -Mode quota -TtlMinutes 60  # 锁定模式（0=永久）
#   .\scripts\Set-OpencodeProxy.ps1 -Action Unlock       # 解除锁定并立即自动判定
#   .\scripts\Set-OpencodeProxy.ps1 -Action Status -Probe
#   .\scripts\Set-OpencodeProxy.ps1 -Action Clear        # 逃生口：清掉代理变量，彻底不经过 shim
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

# .env：已有环境变量优先（与 Main.ps1 一致）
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

# ---- 配置 ----
$ShimPort = 10815
$p = 0
if ([int]::TryParse($env:CFST_PROXY_SHIM_PORT, [ref]$p) -and $p -gt 0) { $ShimPort = $p }
$TunnelPort = 10808
$t = 0
if ([int]::TryParse($env:CFST_TUNNEL_PORT, [ref]$t) -and $t -gt 0) { $TunnelPort = $t }

$ModeFile  = Join-Path $ProjectRoot 'data\proxy_mode'
$manualFile = Join-Path $ProjectRoot 'data\proxy_manual'
$proxyUrl  = "http://127.0.0.1:$ShimPort"
# localhost / 内网段必须排除：opencode 客户端要访问它自己起的 localhost API，
# 被代理掉表现为"模型列表 0 条"（踩过）。
$noProxy   = '127.0.0.1,localhost,::1,192.168.0.0/16,10.0.0.0/8'
$envKeys   = @('HTTPS_PROXY', 'HTTP_PROXY', 'https_proxy', 'http_proxy', 'NO_PROXY', 'no_proxy', 'ALL_PROXY')

$campusSsids = @('ZJPU-WLAN')
if (-not [string]::IsNullOrWhiteSpace($env:CFST_OPENCODE_CAMPUS_SSID)) {
  $campusSsids = @($env:CFST_OPENCODE_CAMPUS_SSID.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if ($campusSsids.Count -eq 0) { $campusSsids = @('ZJPU-WLAN') }
$restartEnabled = ($env:CFST_PROXY_WATCH_RESTART -ne '0')

# 非校园（热点）模式（2026-12-25）：quota = 仅额度主机走隧道（默认）；
# direct = 全部直连（旧行为）；proxy = 全部走隧道（排障用）。非法值回退 quota。
$hotspotMode = 'quota'
$hm = ('' + $env:CFST_HOTSPOT_MODE).Trim().ToLower()
if ($hm -eq 'proxy' -or $hm -eq 'direct' -or $hm -eq 'quota') { $hotspotMode = $hm }

# ---------------------------------------------------------------------------
# 网络身份（与 Watch-OpencodeProxy.ps1 保持一致）
# ---------------------------------------------------------------------------
function Get-NetworkName {
  try {
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
    if ($profiles.Count -eq 0) { return $null }
    $wlan = $profiles | Where-Object { $_.InterfaceAlias -match '^(WLAN|Wi-?Fi)' } | Select-Object -First 1
    if ($wlan) { return [pscustomobject]@{ Name = $wlan.Name; Alias = $wlan.InterfaceAlias; Kind = 'wlan' } }
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
             Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if ($route) {
      $pr = $profiles | Where-Object { $_.InterfaceIndex -eq $route.ifIndex } | Select-Object -First 1
      if ($pr) { return [pscustomobject]@{ Name = $pr.Name; Alias = $pr.InterfaceAlias; Kind = 'default-route' } }
    }
    $pr2 = $profiles | Where-Object { $_.Name -notmatch 'vEthernet|VMware|Loopback|VPN' } | Select-Object -First 1
    if ($pr2) { return [pscustomobject]@{ Name = $pr2.Name; Alias = $pr2.InterfaceAlias; Kind = 'fallback' } }
    return $null
  } catch { return $null }
}

function Test-CampusNetwork([string]$Name) {
  if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
  foreach ($s in $campusSsids) { if ($Name -ieq $s) { return $true } }
  return $false
}

# ---------------------------------------------------------------------------
# 模式文件：唯一的切换开关
# ---------------------------------------------------------------------------
function Read-Mode {
  try {
    $m = ([System.IO.File]::ReadAllText($ModeFile)).Trim().ToLower()
    if ($m -eq 'proxy' -or $m -eq 'direct' -or $m -eq 'quota') { return $m }
  } catch { }
  return 'direct'
}

function Write-Mode([string]$Mode) {
  if ($Mode -ne 'proxy' -and $Mode -ne 'direct' -and $Mode -ne 'quota') { throw "非法模式: $Mode" }
  $dir = Split-Path $ModeFile -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  # 无 BOM（shim 用 Python 读，带 BOM 会让 'proxy' 变成 'proxy' 匹配失败）
  [System.IO.File]::WriteAllText($ModeFile, $Mode + "`n", (New-Object System.Text.UTF8Encoding $false))
}

# 手动锁定 data\proxy_manual：内容 = 到期 epoch 秒；0 或旧版空文件 = 永久锁定。
function Get-LockState {
  $st = @{ Exists = $false; Active = $false; Expired = $false; Permanent = $false; Until = [long]0 }
  if (-not (Test-Path $manualFile)) { return $st }
  $st.Exists = $true
  $raw = ''
  try { $raw = ([System.IO.File]::ReadAllText($manualFile)).Trim() } catch { }
  $until = [long]0
  if ($raw -match '^\d+$') { [void][long]::TryParse($raw, [ref]$until) }
  if ($until -le 0) {
    $st.Active = $true; $st.Permanent = $true
    return $st
  }
  if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $until) {
    $st.Expired = $true
    return $st
  }
  $st.Active = $true; $st.Until = $until
  return $st
}

# ---------------------------------------------------------------------------
# 用户级环境变量：只在首次迁移时动，且绕开 SetEnvironmentVariable 的广播挂起
# ---------------------------------------------------------------------------
function Get-UserEnv([string]$Name) {
  try {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
    if (-not $key) { return $null }
    try { return [string]$key.GetValue($Name, $null) } finally { $key.Close() }
  } catch { return $null }
}

function Set-UserEnv([string]$Name, [string]$Value) {
  $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
  try {
    if ([string]::IsNullOrEmpty($Value)) { $key.DeleteValue($Name, $false) }
    else { $key.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::String) }
  } finally { $key.Close() }
}

function Send-EnvBroadcast {
  if (-not ('CFST.EnvBroadcast' -as [type])) {
    try {
      Add-Type -Namespace CFST -Name EnvBroadcast -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
    } catch { }
  }
  if (-not ('CFST.EnvBroadcast' -as [type])) { return }
  try {
    $r = [UIntPtr]::Zero
    # HWND_BROADCAST=0xffff, WM_SETTINGCHANGE=0x001A, SMTO_ABORTIFHUNG=0x0002
    [CFST.EnvBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 0x0002, 100, [ref]$r) | Out-Null
  } catch { }
}

# 让 HTTPS_PROXY 指向 shim；已经是这个值就什么都不做（幂等）。
# 返回 $true 表示"这次真的改了"，调用方据此决定是否重启一次后台服务。
function Ensure-ProxyEnv {
  $cur = Get-UserEnv 'HTTPS_PROXY'
  if ($cur -eq $proxyUrl) { return $false }

  Set-UserEnv 'HTTPS_PROXY' $proxyUrl
  Set-UserEnv 'HTTP_PROXY'  $proxyUrl
  Set-UserEnv 'https_proxy' $proxyUrl
  Set-UserEnv 'http_proxy'  $proxyUrl
  Set-UserEnv 'NO_PROXY'    $noProxy
  Set-UserEnv 'no_proxy'    $noProxy
  Set-UserEnv 'ALL_PROXY'   $null     # Bun 不支持 SOCKS，设了只会 UnsupportedProxyProtocol
  Send-EnvBroadcast

  $env:HTTPS_PROXY = $proxyUrl
  $env:HTTP_PROXY  = $proxyUrl
  $env:https_proxy = $proxyUrl
  $env:http_proxy  = $proxyUrl
  $env:NO_PROXY    = $noProxy
  $env:no_proxy    = $noProxy
  Remove-Item 'Env:ALL_PROXY' -ErrorAction SilentlyContinue
  return $true
}

function Clear-ProxyEnv {
  foreach ($k in $envKeys) { Set-UserEnv $k $null }
  Send-EnvBroadcast
  foreach ($k in $envKeys) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------------------
# shim 进程与端口
# ---------------------------------------------------------------------------
function Test-PortListening([int]$Port) {
  try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) }
  catch { return $false }
}

function Get-ShimPid {
  $pat = 'Proxy-' + 'Shim.py'
  $ps = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
          Where-Object { $_.CommandLine -like "*$pat*" -and $_.ProcessId -ne $PID })
  if ($ps.Count -gt 0) { return [int]$ps[0].ProcessId }
  return 0
}

function Start-Shim {
  $py = (Get-Command python -ErrorAction SilentlyContinue).Source
  if (-not $py) { return $false }
  $shimPy = Join-Path $PSScriptRoot 'Proxy-Shim.py'
  if (-not (Test-Path $shimPy)) { return $false }
  $old = $env:CFST_PROXY_SHIM_PORT
  try {
    # 显式把端口传下去：计划任务/启动目录的会话里未必有 .env 环境变量
    $env:CFST_PROXY_SHIM_PORT = "$ShimPort"
    Start-Process -FilePath $py -ArgumentList @('-u', $shimPy) -WindowStyle Hidden | Out-Null
  } catch { return $false }
  finally {
    if ($null -eq $old) { Remove-Item 'Env:CFST_PROXY_SHIM_PORT' -ErrorAction SilentlyContinue }
    else { $env:CFST_PROXY_SHIM_PORT = $old }
  }
  for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-PortListening $ShimPort) { return $true }
  }
  return (Test-PortListening $ShimPort)
}

# ---------------------------------------------------------------------------
# opencode 后台服务（只在环境变量真的变了时重启一次）
# ---------------------------------------------------------------------------
function Get-OpencodeServicePid {
  $svc = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue |
           Where-Object { $_.CommandLine -match 'serve' })
  if ($svc.Count -gt 0) { return [int]$svc[0].ProcessId }
  return 0
}

function Restart-OpencodeService {
  $exe = (Get-Command 'opencode.exe' -ErrorAction SilentlyContinue).Source
  if (-not $exe) {
    $svc = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue |
           Where-Object { $_.CommandLine -match 'serve' } | Select-Object -First 1
    if ($svc -and $svc.ExecutablePath) { $exe = $svc.ExecutablePath }
  }
  if (-not $exe) { return 'skip（找不到 opencode.exe）' }

  $oldPid = Get-OpencodeServicePid
  try {
    Start-Process -FilePath $exe -ArgumentList @('service', 'restart') -WindowStyle Hidden | Out-Null
  } catch { return "err（$($_.Exception.Message)）" }

  for ($i = 0; $i -lt 10; $i++) {
    Start-Sleep -Seconds 2
    $newPid = Get-OpencodeServicePid
    if ($newPid -gt 0 -and $newPid -ne $oldPid) {
      return ("ok（pid {0} → {1}）" -f $(if ($oldPid -gt 0) { $oldPid } else { '未运行' }), $newPid)
    }
  }
  return 'warn（20 秒内没等到服务重建）'
}

# ---------------------------------------------------------------------------
# 自动判定：返回 0（成功/保持/跳过）或 2（shim 起不来）
# ---------------------------------------------------------------------------
function Invoke-AutoDetect {
  $net = Get-NetworkName
  if (-not $net) {
    Write-Host '[SKIP] 读不到当前网络身份（有线/隐藏网络？），保持现状不改'
    return 0
  }
  $campus = Test-CampusNetwork $net.Name
  $wantMode = if ($campus) { 'proxy' } else { $hotspotMode }
  $curMode  = Read-Mode
  Write-Host ("[NET] {0}（{1}，判据 {2}）→ 模式={3}，当前={4}" -f $net.Name, $net.Alias, $net.Kind, $wantMode, $curMode)
  Write-Host ("      校园名单：{0}" -f ($campusSsids -join ', '))

  # shim 必须活着，否则 HTTPS_PROXY 指向它就是自杀
  if (-not (Test-PortListening $ShimPort) -and -not (Start-Shim)) {
    Write-Host "[FAIL] 判定为 $wantMode，但 Proxy-Shim 起不来；不改动环境变量"
    return 2
  }

  # 只有首次（或值不对）才动环境变量；动了就要重启一次服务
  $envChanged = Ensure-ProxyEnv

  # 手动锁定（2026-12-11；2026-12-25 加 TTL，docs\bugs.md #23）：
  # data\proxy_manual 有效期内不改 proxy_mode；TTL 到期则自动删除并继续判定。
  # 起因是校园网下 quota 桶 hk-a 整天没被测过（tunnel_health 停在 08:02 paused us），
  # 健康闸 fail-open，于是每条新连接都先等 8s 首字节超时才回退直连。用户手动固化
  # direct 后，断网重连/换 SSID 不该再把它改回 proxy。
  $lock = Get-LockState
  if ($lock.Expired) {
    Remove-Item $manualFile -Force -ErrorAction SilentlyContinue
    Write-Host '[MANUAL] data\proxy_manual 已过期，自动解除锁定并继续自动判定'
    $lock = Get-LockState
  }
  if ($lock.Active) {
    $untilTxt = if ($lock.Permanent) { '永久' }
                else { '至 ' + [DateTimeOffset]::FromUnixTimeSeconds($lock.Until).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') }
    Write-Host ("[MANUAL] skip auto-switch (proxy_manual present, {0}) → keep {1}" -f $untilTxt, $curMode)
    if ($envChanged) {
      if ($NoRestart -or -not $restartEnabled) {
        Write-Host '[NEXT] 已跳过重启：需手动重启 opencode 后台服务才生效'
      } else {
        Write-Host ("[RESTART] opencode 后台服务：{0}" -f (Restart-OpencodeService))
      }
    }
    return 0
  }

  $changed = $false
  if ($wantMode -ne $curMode) { Write-Mode $wantMode; $changed = $true; Write-Host "[RUN] proxy_mode = $wantMode" }

  if (-not $changed -and -not $envChanged) {
    Write-Host '[OK] 状态一致，无需变更（幂等，不写文件、不重启）'
    return 0
  }
  if ($envChanged) {
    Write-Host "[RUN] HTTPS_PROXY 已指向 shim：$proxyUrl"
    if ($NoRestart -or -not $restartEnabled) {
      Write-Host '[NEXT] 已跳过重启：需手动重启 opencode 后台服务才生效'
    } else {
      Write-Host ("[RESTART] opencode 后台服务：{0}" -f (Restart-OpencodeService))
    }
  } elseif ($changed) {
    Write-Host '[OK] 只改了模式文件，shim 逐条连接生效（无需重启任何进程）'
  }
  return 0
}

# ---------------------------------------------------------------------------
# 动作
# ---------------------------------------------------------------------------
switch ($Action) {

  'On' {
    if (-not (Start-Shim)) { Write-Host '[FAIL] Proxy-Shim 起不来（检查 python / scripts\Proxy-Shim.py）'; exit 1 }
    Write-Mode 'proxy'
    Write-Host "[OK] 模式 = proxy：HTTPS_PROXY=$proxyUrl 的流量走隧道（127.0.0.1:$TunnelPort）"
    if (-not (Test-PortListening $TunnelPort)) {
      Write-Host "[WARN] v2rayN 的 $TunnelPort 没在监听，shim 会自动降级直连（日志 data\shim_proxy.log 的 [FALLBACK]）"
    }
    if (Ensure-ProxyEnv) {
      Write-Host "[RUN] HTTPS_PROXY 已迁移到 shim（$proxyUrl）"
      if ($NoRestart -or -not $restartEnabled) {
        Write-Host '[NEXT] 已跳过重启：需手动重启 opencode 后台服务才生效'
      } else {
        Write-Host ("[RESTART] opencode 后台服务：{0}" -f (Restart-OpencodeService))
      }
    } else {
      Write-Host '[OK] 环境变量已指向 shim，无需重启'
    }
  }

  'Off' {
    if (-not (Start-Shim)) { Write-Host '[FAIL] Proxy-Shim 起不来'; exit 1 }
    Write-Mode 'direct'
    Write-Host '[OK] 模式 = direct：shim 直连目标站，不走隧道（HTTPS_PROXY 保持不变）'
    Write-Host "     要彻底不经过 shim：.\scripts\Set-OpencodeProxy.ps1 -Action Clear"
  }

  'Clear' {
    Write-Mode 'direct'
    Clear-ProxyEnv
    Write-Host '[OK] 已清除用户级代理变量（彻底绕过 shim；下次 AutoDetect 会重新迁移）'
    if ($NoRestart -or -not $restartEnabled) {
      Write-Host '[NEXT] 已跳过重启：需手动重启 opencode 后台服务才生效'
    } else {
      Write-Host ("[RESTART] opencode 后台服务：{0}" -f (Restart-OpencodeService))
    }
  }

  'AutoDetect' {
    $rc = Invoke-AutoDetect
    exit $rc
  }

  'Lock' {
    $m = ('' + $Mode).Trim().ToLower()
    if ($m -notin @('proxy', 'direct', 'quota')) {
      Write-Host "[FAIL] -Action Lock 需要 -Mode proxy|direct|quota（收到 '$Mode'）"
      exit 1
    }
    if ($TtlMinutes -lt 0) {
      Write-Host ("[FAIL] -TtlMinutes 不能为负（收到 {0}）" -f $TtlMinutes)
      exit 1
    }
    if (-not (Test-PortListening $ShimPort) -and -not (Start-Shim)) {
      Write-Host '[FAIL] Proxy-Shim 起不来（检查 python / scripts\Proxy-Shim.py）'
      exit 1
    }
    Write-Mode $m
    $until = [long]0
    if ($TtlMinutes -gt 0) {
      $until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + ([long]$TtlMinutes * 60)
    }
    $dir = Split-Path $manualFile -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # 无 BOM；0 = 永久锁（旧版 0 字节空文件同样按永久处理）
    [System.IO.File]::WriteAllText($manualFile, ('' + $until) + "`n", (New-Object System.Text.UTF8Encoding $false))
    if ($TtlMinutes -gt 0) {
      $untilTxt = [DateTimeOffset]::FromUnixTimeSeconds($until).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
      Write-Host ("[OK] 已锁定模式 = {0}（TTL {1} 分钟，至 {2}）；到期后自动解除" -f $m, $TtlMinutes, $untilTxt)
    } else {
      Write-Host ("[OK] 已永久锁定模式 = {0}（解除：-Action Unlock）" -f $m)
    }
    if (Ensure-ProxyEnv) {
      Write-Host "[RUN] HTTPS_PROXY 已迁移到 shim（$proxyUrl）"
      if ($NoRestart -or -not $restartEnabled) {
        Write-Host '[NEXT] 已跳过重启：需手动重启 opencode 后台服务才生效'
      } else {
        Write-Host ("[RESTART] opencode 后台服务：{0}" -f (Restart-OpencodeService))
      }
    } else {
      Write-Host '[OK] 环境变量已指向 shim，无需重启'
    }
  }

  'Unlock' {
    if (Test-Path $manualFile) {
      Remove-Item $manualFile -Force
      Write-Host '[OK] 已删除 data\proxy_manual（手动锁定解除）'
    } else {
      Write-Host '[OK] data\proxy_manual 不存在（本来就没有手动锁定）'
    }
    # 立即做一次自动判定，免得还要等网络变化
    $rc = Invoke-AutoDetect
    exit $rc
  }

  'Status' {
    $net = Get-NetworkName
    Write-Host '=== 网络身份 ==='
    if ($net) {
      $want = if (Test-CampusNetwork $net.Name) { 'proxy' } else { $hotspotMode }
      Write-Host ("  当前网络 : {0}（{1}，判据 {2}）" -f $net.Name, $net.Alias, $net.Kind)
      Write-Host ("  校园名单 : {0}" -f ($campusSsids -join ', '))
      Write-Host ("  热点模式 : {0}（CFST_HOTSPOT_MODE：quota=仅额度主机走隧道 / direct=全直连 / proxy=全走隧道）" -f $hotspotMode)
      Write-Host ("  应为模式 : {0}" -f $want)
    } else {
      Write-Host '  当前网络 : 读不到（有线/隐藏网络）'
    }

    Write-Host '=== 切换状态 ==='
    Write-Host ("  data\proxy_mode : {0}" -f (Read-Mode))
    $lk = Get-LockState
    if (-not $lk.Exists) {
      Write-Host '  手动锁 : 无'
    } elseif ($lk.Permanent) {
      Write-Host '  手动锁 : 有效（永久；AutoDetect 只保持模式不改写）'
    } elseif ($lk.Active) {
      $leftMin = [int][Math]::Ceiling(($lk.Until - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60)
      Write-Host ("  手动锁 : 有效（至 {0}，剩余约 {1} 分钟）" -f [DateTimeOffset]::FromUnixTimeSeconds($lk.Until).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'), $leftMin)
    } elseif ($lk.Expired) {
      Write-Host '  手动锁 : 已过期（下次 AutoDetect / 守护轮询会自动删除）'
    }
    Write-Host ("  期望 HTTPS_PROXY : {0}" -f $proxyUrl)
    $hkcu = Get-UserEnv 'HTTPS_PROXY'
    $mark = if ([string]::IsNullOrWhiteSpace($hkcu)) { '未设置（还没迁移到 shim）' }
            elseif ($hkcu -eq $proxyUrl) { 'OK（指向 shim）' }
            else { "不一致（仍指向 $hkcu）<== 需要跑一次 AutoDetect" }
    Write-Host ("  HKCU HTTPS_PROXY  : {0}" -f $mark)
    Write-Host ("  HKCU NO_PROXY     : {0}" -f $(if (Get-UserEnv 'NO_PROXY') { Get-UserEnv 'NO_PROXY' } else { '(未设置)' }))

    Write-Host '=== 运行状态 ==='
    $shimPid = Get-ShimPid
    $shimUp  = Test-PortListening $ShimPort
    Write-Host ("  Proxy-Shim : 端口 {0} {1}  pid={2}" -f $ShimPort, $(if ($shimUp) { '监听中' } else { '未监听' }), $(if ($shimPid) { $shimPid } else { '-' }))
    Write-Host ("  隧道 10808 : " + $(if (Test-PortListening $TunnelPort) { '监听中' } else { '未监听（shim 会降级直连）' }))
    $svc = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.CommandLine -match 'serve' })
    if ($svc.Count) {
      Write-Host ("  opencode 后台 : pid={0} 启动于 {1}" -f $svc[0].ProcessId, $svc[0].CreationDate.ToString('HH:mm'))
      # 实况判据：serve 进程有没有在用 shim
      $viaShim = @(Get-NetTCPConnection -OwningProcess $svc[0].ProcessId -RemotePort $ShimPort -ErrorAction SilentlyContinue)
      $viaOld  = @(Get-NetTCPConnection -OwningProcess $svc[0].ProcessId -RemotePort $TunnelPort -ErrorAction SilentlyContinue)
      Write-Host ("                连 shim={0} 条，直连隧道={1} 条（>0 说明它环境里还是旧端口）" -f $viaShim.Count, $viaOld.Count)
    } else {
      Write-Host '  opencode 后台 : 未运行'
    }
    $wpat = 'Watch-Opencode' + 'Proxy.ps1'
    $watch = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
               Where-Object { $_.CommandLine -like "*$wpat*" -and $_.ProcessId -ne $PID })
    Write-Host ("  代理守护     : " + $(if ($watch.Count) { '运行中 pid=' + ($watch | ForEach-Object { $_.ProcessId }) } else { '未运行（Start-ProxyWatch.vbs）' }))

    if ($Probe) {
      Write-Host '=== 实探测（经 shim）==='
      $viaShim = Test-PortListening $ShimPort
      foreach ($u in @('https://api.opencode.ai/v1/session', 'https://models.opencode.ai/api.json', 'https://www.bilibili.com')) {
        if ($viaShim) {
          $r = & curl.exe -s -o NUL -w '%{http_code}/%{time_total}s' --max-time 25 -x $proxyUrl $u 2>$null
        } else {
          $r = '(shim 未监听，跳过)'
        }
        Write-Host ("  {0,-38} -> {1}" -f $u, $r)
      }
    }
  }
}

exit 0
