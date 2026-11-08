param(
  [ValidateSet('On', 'Off', 'Status', 'AutoDetect')]
  [string]$Action = 'Status',
  [int]$Port = 0,
  [switch]$Probe,
  [switch]$NoRestart   # 只改环境变量、不重启 opencode 后台服务（调试用）
)

# ============================================================================
# 让 opencode 走 CFST 的隧道（校园网下 opencode / 免费 Zen 模型连不上的解法）
# ============================================================================
# 实测（2026-11-07 校园网 ZJPU-WLAN）：
#   - api.opencode.ai -> 172.66.173.149、models.opencode.ai -> 172.67.x，都落在毒瘤段，
#     校园网内直连 100% 超时；走隧道 api.opencode.ai 404/1.3s（到达）、
#     opencode/deepseek-v4.1-flash-free 一次真实对话 10.1s 拿到回复。
#   - opencode 是 Bun 编译的原生二进制：fetch 认 HTTPS_PROXY / http_proxy，
#     但 SOCKS 直接报 UnsupportedProxyProtocol —— 所以它必须走一个"说 HTTP"的端口。
#     这里用 127.0.0.1:10808：v2rayN 生成的 inbound 全是 mixed（SOCKS+HTTP 同端口，
#     见 ServiceLib/Services/CoreConfig/V2ray/V2rayInboundService.cs），我们生成的
#     mux 整包配置也把 10808 写成 mixed，所以**换到任意节点都还在**（2026-11-07 定案）。
#   - 必须同时设 NO_PROXY：opencode 的客户端要访问它自己起的 localhost API，
#     不设 NO_PROXY 会把内部调用一起代理掉，表现为"模型列表 0 条"（踩过）。
#
# 只在"用户环境变量"层面开关，不动系统级，随时可 Off 还原。
#
# ---- 判据为什么不是"连通性测试"（2026-11-08 实测定案）----
# 早先的 AutoDetect 用 curl 直连 api/models.opencode.ai，任一超时就算校园网。实测这条
# 判据不成立：
#   热点 lyc-phone ：models 200 / 8.0s（贴着超时线）、api 404 / 1.2s
#   校园 ZJPU-WLAN ：models 200 / 0.8~2.0s、api 404 / 0.36s，强制打 172.66.173.149
#                    也是 200 / 6.4s
# 两种网络**都能通**，而且两个域名都同时解析到 104.20.32.17（正常）和 172.66.173.149
# （毒瘤段），curl 先撞上哪个纯看运气。也就是说"通/不通"根本无法区分校园网与手机流量，
# 反而会把校园网误判成"不需要代理"，让 opencode 在校园网直接不可用。
#
# 现在改用**网络身份**：默认路由网卡对应的连接名（WLAN 的 Name 就是 SSID），
# 命中 CFST_OPENCODE_CAMPUS_SSID（默认 ZJPU-WLAN，逗号分隔、忽略大小写）→ 走隧道，
# 其余 → 直连。零流量、零 CF 握手、毫秒级、100% 确定，也正好是"只有校园网才绕 CF"。
# 读不到网络身份（有线/隐藏网络）时不猜，保持现状。
#
# 环境变量只对新进程生效，而真正发请求的是常驻的 `opencode serve --service`（环境在启动
# 那一刻定格）。所以状态一变就调用 `opencode service restart`，让它带着新环境重建——
# 不需要用户重开终端。代价是会中断当前正在跑的 opencode 会话，这是切换网络的必然结果。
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

if ($Port -le 0) {
  # 默认用 10808（v2rayN 的主监听端口）。依据：v2rayN 生成的 inbound 全是 mixed
  # （同时支持 SOCKS 与 HTTP），所以无论当前选的是 CFST-AUTO-mux 还是任意普通节点，
  # 10808 都在、都能当 HTTP 代理用。10809（CFST_LOCAL_HTTP_PORT）只是备用入口。
  $Port = 10808
  $p = 0
  if ([int]::TryParse($env:CFST_OPENCODE_PROXY_PORT, [ref]$p) -and $p -gt 0) { $Port = $p }
}

$proxyUrl = "http://127.0.0.1:$Port"
# localhost / 内网段不能走代理，否则 opencode 自己的内部 API、本地开发服务全被带偏
$noProxy = '127.0.0.1,localhost,::1,192.168.0.0/16,10.0.0.0/8'
$keys = @('HTTPS_PROXY', 'HTTP_PROXY', 'https_proxy', 'http_proxy', 'ALL_PROXY', 'NO_PROXY', 'no_proxy')

# 校园网 SSID 名单（逗号分隔，忽略大小写）。默认只有 ZJPU-WLAN。
$campusSsids = @('ZJPU-WLAN')
if (-not [string]::IsNullOrWhiteSpace($env:CFST_OPENCODE_CAMPUS_SSID)) {
  $campusSsids = @($env:CFST_OPENCODE_CAMPUS_SSID.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if ($campusSsids.Count -eq 0) { $campusSsids = @('ZJPU-WLAN') }

# 状态变化后是否自动重启 opencode 后台服务（CFST_PROXY_WATCH_RESTART=0 可关）
$restartEnabled = ($env:CFST_PROXY_WATCH_RESTART -ne '0')

# ---------------------------------------------------------------------------
# 网络身份：优先取 WLAN 的连接名（= SSID），其次取默认路由所在网卡
# ---------------------------------------------------------------------------
function Get-NetworkName {
  try {
    $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
    if ($profiles.Count -eq 0) { return $null }

    $wlan = $profiles | Where-Object { $_.InterfaceAlias -match '^(WLAN|Wi-?Fi)' } | Select-Object -First 1
    if ($wlan) {
      return [pscustomobject]@{ Name = $wlan.Name; Alias = $wlan.InterfaceAlias; Kind = 'wlan' }
    }

    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
             Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if ($route) {
      $p = $profiles | Where-Object { $_.InterfaceIndex -eq $route.ifIndex } | Select-Object -First 1
      if ($p) { return [pscustomobject]@{ Name = $p.Name; Alias = $p.InterfaceAlias; Kind = 'default-route' } }
    }

    $p2 = $profiles | Where-Object { $_.Name -notmatch 'vEthernet|VMware|Loopback|VPN' } | Select-Object -First 1
    if ($p2) { return [pscustomobject]@{ Name = $p2.Name; Alias = $p2.InterfaceAlias; Kind = 'fallback' } }
    return $null
  } catch { return $null }
}

function Test-CampusNetwork([string]$Name) {
  if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
  foreach ($s in $campusSsids) {
    if ($Name -ieq $s) { return $true }
  }
  return $false
}

# ---------------------------------------------------------------------------
# 读写用户级环境变量：**不能用 [Environment]::SetEnvironmentVariable**
# 实测（2026-11-08）：它每次都会广播 WM_SETTINGCHANGE，本机有挂起的窗口时单次调用要
# 18.3 秒，连写 7 个变量直接把脚本挂死（AutoDetect 卡在 90s 超时、残留进程不退）。
# 改成直接写 HKCU\Environment + 自己广播（100ms 超时 + SMTO_ABORTIFHUNG 跳过挂起窗口），
# 实测注册表写入 13ms、整套 < 50ms。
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

$script:envBroadcastReady = $false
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

# 当前状态：以用户级 HTTPS_PROXY 为准。
# 'Mixed' = HTTPS_PROXY 已空但还残留 NO_PROXY / ALL_PROXY 之类的脏状态（早期版本留下的），
# 也要当成"不一致"处理掉，否则清理永远跑不到。
function Get-ProxyState {
  $v = Get-UserEnv 'HTTPS_PROXY'
  if ([string]::IsNullOrWhiteSpace($v)) {
    foreach ($k in @('HTTP_PROXY', 'https_proxy', 'http_proxy', 'ALL_PROXY', 'NO_PROXY', 'no_proxy')) {
      if (-not [string]::IsNullOrWhiteSpace((Get-UserEnv $k))) { return 'Mixed' }
    }
    return 'Direct'
  }
  return 'Proxy'
}

function Test-ProxyPort {
  try {
    return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
  } catch { return $false }
}

function Set-ProxyOn {
  Set-UserEnv 'HTTPS_PROXY' $proxyUrl
  Set-UserEnv 'HTTP_PROXY' $proxyUrl
  Set-UserEnv 'https_proxy' $proxyUrl
  Set-UserEnv 'http_proxy' $proxyUrl
  Set-UserEnv 'NO_PROXY' $noProxy
  Set-UserEnv 'no_proxy' $noProxy
  # ALL_PROXY 不设：Bun 不支持 SOCKS，设了只会让内部请求报 UnsupportedProxyProtocol
  Set-UserEnv 'ALL_PROXY' $null
  Send-EnvBroadcast

  # 本进程也设一份：随后拉起的 opencode 后台服务会继承它，不必等用户重开终端
  $env:HTTPS_PROXY = $proxyUrl
  $env:HTTP_PROXY = $proxyUrl
  $env:https_proxy = $proxyUrl
  $env:http_proxy = $proxyUrl
  $env:NO_PROXY = $noProxy
  $env:no_proxy = $noProxy
  Remove-Item Env:ALL_PROXY -ErrorAction SilentlyContinue
}

function Set-ProxyOff {
  foreach ($k in $keys) { Set-UserEnv $k $null }
  Send-EnvBroadcast
  foreach ($k in $keys) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
}

function Get-OpencodeExe {
  $proc = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue |
          Where-Object { $_.CommandLine -match 'serve' } | Select-Object -First 1
  if ($proc -and $proc.ExecutablePath) { return $proc.ExecutablePath }
  $cmd = Get-Command 'opencode.exe' -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return $null
}

function Get-OpencodeServicePid {
  $p = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue |
       Where-Object { $_.CommandLine -match 'serve' } | Select-Object -First 1
  if ($p) { return [int]$p.ProcessId }
  return 0
}

# 用**分离**方式拉起重启：万一当前 opencode 会话被这次重启打断，子进程也不会跟着死。
# 启动后轮询 pid 变化（最多 20 秒），确认服务真的回来了——只"发出命令"不算成功。
function Restart-OpencodeService {
  $exe = Get-OpencodeExe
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
  return 'warn（20 秒内没等到服务重建，下次网络变化会再试）'
}

function Show-Current {
  foreach ($k in $keys) {
    $v = Get-UserEnv $k
    Write-Host ("  {0,-12} = {1}" -f $k, $(if ($v) { $v } else { '(未设置)' }))
  }
}

switch ($Action) {
  'On' {
    Set-ProxyOn
    Write-Host "[OK] 已启用：opencode 等认环境变量的程序会走 $proxyUrl"
    Write-Host "     NO_PROXY = $noProxy"
    if (-not (Test-ProxyPort)) {
      Write-Host "[WARN] 本地 $Port 没在监听：先在 v2rayN 里更新一次订阅（让新的 http 入口生效），再选中 CFST-AUTO-mux"
    }
    if ($NoRestart -or -not $restartEnabled) {
      Write-Host '[NEXT] 已跳过重启：需手动重开终端 / 重启 opencode 后台服务才生效'
    } else {
      Write-Host ("[RESTART] opencode 后台服务：{0}（新服务会带上新环境，无需重开终端）" -f (Restart-OpencodeService))
    }
  }
  'Off' {
    Set-ProxyOff
    Write-Host '[OK] 已清除用户级代理变量（opencode 恢复直连，校园网下仍会被拦）'
    if ($NoRestart -or -not $restartEnabled) {
      Write-Host '[NEXT] 已跳过重启：需手动重开终端 / 重启 opencode 后台服务才生效'
    } else {
      Write-Host ("[RESTART] opencode 后台服务：{0}（新服务会带上新环境，无需重开终端）" -f (Restart-OpencodeService))
    }
  }
  'AutoDetect' {
    $net = Get-NetworkName
    if (-not $net) {
      Write-Host '[SKIP] 读不到当前网络身份（有线/隐藏网络？），保持现状不改'
      exit 0
    }

    $target = 'Direct'
    if (Test-CampusNetwork $net.Name) { $target = 'Proxy' }
    $current = Get-ProxyState

    Write-Host ("[NET] {0}（{1}）→ 判定 {2}，当前 {3}" -f $net.Name, $net.Alias, $target, $current)
    Write-Host ("     校园名单：{0}" -f ($campusSsids -join ', '))

    if ($target -eq $current) {
      Write-Host '[OK] 状态一致，无需变更（幂等，不写变量、不重启）'
      exit 0
    }

    if ($target -eq 'Proxy') {
      if (-not (Test-ProxyPort)) {
        # 写死一个连不通的代理会把 opencode 彻底打死，宁可先不动，等 v2rayN 起来再重试
        Write-Host "[WAIT] 判定走隧道，但本地 $Port 未监听（v2rayN 内核没起？），暂不改动，稍后重试"
        exit 2
      }
      Set-ProxyOn
      Write-Host "[RUN] 已启用代理 → $proxyUrl"
    } else {
      Set-ProxyOff
      Write-Host '[RUN] 已切换为直连（清除代理变量）'
    }

    if ($NoRestart -or -not $restartEnabled) {
      Write-Host '[NEXT] 已跳过重启：需手动重开终端 / 重启 opencode 后台服务才生效'
    } else {
      Write-Host ("[RESTART] opencode 后台服务：{0}（新服务会带上新环境，无需重开终端）" -f (Restart-OpencodeService))
    }
    exit 0
  }
  'Status' {
    $net = Get-NetworkName
    Write-Host '=== 网络身份 ==='
    if ($net) {
      $target = 'Direct'
      if (Test-CampusNetwork $net.Name) { $target = 'Proxy' }
      Write-Host ("  当前网络 : {0}（{1}，判据 {2}）" -f $net.Name, $net.Alias, $net.Kind)
      Write-Host ("  校园名单 : {0}" -f ($campusSsids -join ', '))
      Write-Host ("  判定     : {0}" -f $target)
    } else {
      Write-Host '  当前网络 : 读不到（有线/隐藏网络）'
    }

    Write-Host '=== 用户级环境变量 ==='
    Show-Current

    Write-Host '=== 运行状态 ==='
    Write-Host ("  本地 http 入口 $Port : " + $(if (Test-ProxyPort) { '监听中' } else { '未监听（需在 v2rayN 更新订阅）' }))
    $svc = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'serve' })
    if ($svc.Count) {
      Write-Host ("  opencode 后台 : pid=" + ($svc | ForEach-Object { $_.ProcessId }) + " 启动于 " + $svc[0].CreationDate.ToString('HH:mm') + " —— 环境在启动时定格")
    } else {
      Write-Host '  opencode 后台 : 未运行'
    }
    $watch = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
               Where-Object { $_.CommandLine -match 'Watch-OpencodeProxy' -and $_.ProcessId -ne $PID })
    if ($watch.Count) {
      Write-Host ("  守护进程     : 运行中 pid=" + ($watch | ForEach-Object { $_.ProcessId }))
    } else {
      Write-Host '  守护进程     : 未运行（启动 Start-ProxyWatch.vbs 或开机自启）'
    }

    if ($Probe) {
      Write-Host '=== 实探测（经 http 入口）==='
      foreach ($u in @('https://api.opencode.ai/v1/session', 'https://models.opencode.ai/api.json', 'https://www.bilibili.com')) {
        $r = & curl.exe -s -o NUL -w '%{http_code}/%{time_total}s' --max-time 25 -x $proxyUrl $u 2>$null
        Write-Host ("  {0} -> {1}" -f $u, $r)
      }
    }
  }
}

exit 0
