param(
  [ValidateSet('On', 'Off', 'Status')]
  [string]$Action = 'Status',
  [int]$Port = 0,
  [switch]$Probe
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
# 只在"用户环境变量"层面开关，不动系统级、不写注册表以外的地方，随时可 Off 还原。
# 注意：环境变量只对新启动的进程生效。opencode 的后台服务（opencode serve --service）
# 是常驻的，改完要重开终端 / 让服务重建，否则仍旧拿着旧环境。脚本会在 Status 里提醒。
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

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

function Show-Current {
  foreach ($k in $keys) {
    $v = [Environment]::GetEnvironmentVariable($k, 'User')
    Write-Host ("  {0,-12} = {1}" -f $k, $(if ($v) { $v } else { '(未设置)' }))
  }
}

switch ($Action) {
  'On' {
    [Environment]::SetEnvironmentVariable('HTTPS_PROXY', $proxyUrl, 'User')
    [Environment]::SetEnvironmentVariable('HTTP_PROXY', $proxyUrl, 'User')
    [Environment]::SetEnvironmentVariable('https_proxy', $proxyUrl, 'User')
    [Environment]::SetEnvironmentVariable('http_proxy', $proxyUrl, 'User')
    [Environment]::SetEnvironmentVariable('NO_PROXY', $noProxy, 'User')
    [Environment]::SetEnvironmentVariable('no_proxy', $noProxy, 'User')
    # ALL_PROXY 不设：Bun 不支持 SOCKS，设了只会让内部请求报 UnsupportedProxyProtocol
    [Environment]::SetEnvironmentVariable('ALL_PROXY', $null, 'User')
    Write-Host "[OK] 已启用：opencode 等认环境变量的程序会走 $proxyUrl"
    Write-Host "     NO_PROXY = $noProxy"
    if (-not (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)) {
      Write-Host "[WARN] 本地 $Port 没在监听：先在 v2rayN 里更新一次订阅（让新的 http 入口生效），再选中 CFST-AUTO-mux"
    }
    Write-Host "[NEXT] 环境变量只对新进程生效。请重开终端；opencode 的常驻后台服务需要退出重开"
    Write-Host "       （opencode 里 Ctrl+C 退出，或结束 opencode.exe 的 serve --service 进程，下次调用会自动重建）"
  }
  'Off' {
    foreach ($k in $keys) { [Environment]::SetEnvironmentVariable($k, $null, 'User') }
    Write-Host '[OK] 已清除用户级代理变量（opencode 恢复直连，校园网下仍会被拦）'
    Write-Host '[NEXT] 同样需要重开终端 / 重启 opencode 后台服务才生效'
  }
  'Status' {
    Write-Host '=== 用户级环境变量 ==='
    Show-Current
    Write-Host ("  本地 http 入口 $Port : " + $(if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { '监听中' } else { '未监听（需在 v2rayN 更新订阅）' }))
    $svc = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" | Where-Object { $_.CommandLine -match 'serve' })
    if ($svc.Count) {
      Write-Host ("  后台服务 pid=" + ($svc | ForEach-Object { $_.ProcessId }) + " 启动于 " + $svc[0].CreationDate.ToString('HH:mm') + " —— 它的环境是启动时定格的，改过变量就要重启它")
    } else {
      Write-Host '  后台服务：未运行'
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
