param (
  [int]$TopN = 8,
  [string]$InputFile = "data\surviving_ips.txt",
  [string]$OutSub = "data\v2rayN_sub.txt",
  [string]$MuxSubOut = "data\v2rayN_mux.txt",
  [string]$Domain = $env:CFST_VMESS_HOST,
  [string]$Uuid = $env:CFST_VMESS_UUID,
  [string]$Path = $env:CFST_VMESS_PATH,
  [string]$RawLinks = $env:CFST_RAW_LINKS
)

# 本脚本位于 scripts\ 子目录，项目根目录为其父级
$ProjectRoot = Split-Path -Path $PSScriptRoot -Parent

if ([string]::IsNullOrWhiteSpace($Path)) { $Path = "/" }

# 私密参数一律来自环境变量（或由 Main.ps1 载入的根目录 .env），禁止硬编码
if ([string]::IsNullOrWhiteSpace($Uuid)) {
  Write-Host "[FAIL] 未配置 CFST_VMESS_UUID：请设置环境变量，或复制 .env.example 为 .env 并填入真实值"
  exit 1
}
if ([string]::IsNullOrWhiteSpace($Domain)) {
  Write-Host "[FAIL] 未配置 CFST_VMESS_HOST：请设置环境变量，或在 .env 中填写伪装域名"
  exit 1
}

$InputPath = Join-Path -Path $ProjectRoot -ChildPath $InputFile
$OutPath = Join-Path -Path $ProjectRoot -ChildPath $OutSub

if (!(Test-Path $InputPath)) { Write-Host "[FAIL] 找不到输入文件: $InputPath"; exit 1 }

# 注意（2026-10-31 实测踩坑）：Get-Content 返回的字符串带 PSPath/PSDrive/Provider 等
# 附加属性（PSNoteProperty）。直接塞进 ConvertTo-Json 时，PowerShell 5.1 会把这些属性
# 连 PowerShell 自身的程序集元数据一起递归序列化 —— 单个 outbound 从 ~700 字节膨胀到
# 2.25 MB，30 个 outbound 的整份配置序列化 CPU 打满、内存涨到 10 GB 且长时间不返回，
# 最终把计划任务拖成僵尸进程。这里统一用 .Trim() 产出干净字符串（生成新实例、无附加属性），
# 拼 mux 时再用 [string] 强转兜底。
$ips = @(Get-Content $InputPath | Where-Object { ![string]::IsNullOrWhiteSpace($_) } |
  ForEach-Object { $_.Trim() } | Select-Object -First $TopN)
$vmessList = @()

# 获取简短的时间格式，例如 0912-1405 (9月12日 14:05)
$timeStr = Get-Date -Format "MMdd-HHmm"

foreach ($ip in $ips) {
  # 别名格式：CF-时间-IP (例如: CF-0912-1405-8.35.211.52)
  $alias = "CF-$timeStr-$ip"
  $json = '{"v":"2","ps":"' + $alias + '","add":"' + $ip + '","port":"443","id":"' + $Uuid + '","aid":"0","scy":"auto","net":"ws","type":"none","host":"' + $Domain + '","path":"' + $Path + '","tls":"tls","sni":"' + $Domain + '","alpn":""}'

  $base64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
  $vmessList += "vmess://$base64"
}

# ---- 合入手动维护的原始链接 (CFST_RAW_LINKS) ----
# 仅按 ; 分隔（, 会被 alpn=h3,http/1.1 之类参数占用）；只校验协议头，内容原样透传
$rawList = @()
$rawRejected = 0
if (-not [string]::IsNullOrWhiteSpace($RawLinks)) {
  $parsed = $RawLinks -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
  $rawList = @($parsed | Where-Object { $_ -match '^[a-zA-Z][a-zA-Z0-9+.\-]*://' })
  $rawRejected = @($parsed).Count - $rawList.Count
  if ($rawRejected -gt 0) {
    Write-Host "[WARN] CFST_RAW_LINKS 中有 $rawRejected 条缺少 scheme:// 前缀，已忽略"
  }
  foreach ($r in $rawList) {
    # 打码输出：scheme + 服务器地址 + 别名，UUID/密钥等凭据部分不落控制台
    $scheme = ($r -split '://', 2)[0]
    $hostpart = ''
    if ($r -match '@([^?#]+)') { $hostpart = $Matches[1] }
    $remark = ''
    if ($r -match '#(.+)$') { $remark = " [$($Matches[1])]" }
    Write-Host "[OK] 合入手动链接: ${scheme}://${hostpart}${remark}"
  }
}
# -------------------------------------------

# ---- v2rayN 策略组（自动摊薄到全部 CF 节点，默认开启）----
# 实测（2026-10-21）：单个 CF IP 一旦承载真实浏览器流量，约 30-50 条连接后即被整 /32 黑洞；
# 把流量按连接摊到 N 个出口，单个 IP 只承担 1/N，是当前唯一有效的客户端侧对策。
# 这里在订阅尾部夹一条 v2rayn://policygroup/<base64url>，v2rayN 更新订阅时会自动创建/更新该组：
#   SubChildItems = self   绑定"本订阅"（v2rayN 导入时自动替换成真实 subid）
#   Filter = ^CF-          只纳入本轮生成的 CF 节点（别名前缀）
#   MultipleLoad = N       策略类型（0 最稳定 / 1 故障转移 / 2 随机 / 3 负载均衡 / 4 最低负载）
# 已在本机 v2rayN 7.25.6 实测通过：2026-10-21 11:32 订阅更新后自动生成 CFST-LB 组，
# 组内 30 个节点、MultipleLoad=3、SubChildItems 已被解析成真实 subid。
# 注意：上游 master 的 FmtHandler 已去掉 policygroup 分支，将来升级若不再识别，改在 GUI 手动建一次
# （服务器列表右键 → 添加策略组 → 子项选本订阅 / 过滤 ^CF- / 类型 负载均衡）。
$policyEnabled = ($env:CFST_POLICY_GROUP -eq '1')
$policyLoad = 3
if (-not [int]::TryParse($env:CFST_POLICY_LOAD, [ref]$policyLoad)) { $policyLoad = 3 }
$policyFilter = $env:CFST_POLICY_FILTER
if ([string]::IsNullOrWhiteSpace($policyFilter)) { $policyFilter = '^CF-' }
$policyName = $env:CFST_POLICY_NAME
if ([string]::IsNullOrWhiteSpace($policyName)) { $policyName = 'CFST-摊薄' }

$groupList = @()
if ($policyEnabled -and $vmessList.Count -ge 2) {
  $groupJson = [ordered]@{
    ConfigType    = 101
    CoreType      = 2
    ConfigVersion = 4
    Remarks       = $policyName
    ProtoExtraObj = [ordered]@{
      SubChildItems = 'self'
      Filter        = $policyFilter
      MultipleLoad  = $policyLoad
    }
  } | ConvertTo-Json -Compress -Depth 6
  $groupB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($groupJson)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
  $groupList += "v2rayn://policygroup/$groupB64"
  Write-Host "[OK] 已追加 v2rayN 策略组: $policyName (策略 $policyLoad / 过滤 $policyFilter) —— 更新订阅后选它即可自动按连接摊薄"
}

$allList = @($vmessList) + @($rawList) + @($groupList)
$finalText = $allList -join "`n"
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($OutPath, $finalText, $utf8NoBom)

# ---- 整包 mux 订阅（v2rayN 的 ConfigType=Custom 订阅，独立文件，不动上面的链接订阅）----
# 依据（2026-10-31 实测）：校园网的判据是"每个目的 IP 的 TLS 握手次数"（约 6~15 次/短窗口，
# 延迟生效、概率性、会自愈），与 SNI、zone、端口均无关。实测同一 IP：20 次独立握手 7/20 成功，
# 而 1 次握手 + 20 个请求 20/20 成功，relay 在链路上只数到 1 条 TLS 连接。
# 因此把 30 个节点写进一份 Xray 配置、每个 outbound 开 mux，让每 IP 每轮只握手 1 次。
# v2rayN 侧导入方式：该文件是 JSON 数组，v2rayN 会整份导入成 ConfigType=Custom 的配置
# （源码 V2rayFmt.ResolveFull：只要有 inbounds + outbounds 即成立），inbound 端口必须与
# v2rayN 的本地 socks 端口一致（默认 10808），否则系统代理指不过来。
# CFST_MUX_SUB=0 可关闭；CFST_MUX_CONCURRENCY 默认 8；CFST_LOCAL_SOCKS_PORT 默认 10808。
$muxSubOn = ($env:CFST_MUX_SUB -ne '0')
$muxConcurrency = 8
if ([int]::TryParse($env:CFST_MUX_CONCURRENCY, [ref]$muxConcurrency)) { } else { $muxConcurrency = 8 }
if ($muxConcurrency -le 0) { $muxConcurrency = 8 }
$localSocksPort = 10808
if ([int]::TryParse($env:CFST_LOCAL_SOCKS_PORT, [ref]$localSocksPort)) { } else { $localSocksPort = 10808 }
if ($localSocksPort -le 0) { $localSocksPort = 10808 }

if ($muxSubOn -and $ips.Count -ge 1) {
  $muxOutbounds = @()
  foreach ($ip in $ips) {
    $muxOutbounds += [ordered]@{
      tag            = "CF-$timeStr-$ip"
      protocol       = 'vmess'
      settings       = [ordered]@{
        vnext = @([ordered]@{
          address = [string]$ip
          port    = 443
          users   = @([ordered]@{ id = $Uuid; alterId = 0; security = 'auto' })
        })
      }
      streamSettings = [ordered]@{
        network      = 'ws'
        security     = 'tls'
        tlsSettings  = [ordered]@{ serverName = $Domain; allowInsecure = $false }
        wsSettings   = [ordered]@{ path = $Path; host = $Domain }
      }
      mux            = [ordered]@{ enabled = $true; concurrency = $muxConcurrency; xudpConcurrency = 16; xudpProxyUDP443 = 'reject' }
    }
  }
  $muxOutbounds += [ordered]@{ tag = 'direct'; protocol = 'freedom' }
  $muxOutbounds += [ordered]@{ tag = 'block'; protocol = 'blackhole' }

  $muxProfile = [ordered]@{
    remarks  = 'CFST-AUTO-mux'
    log      = [ordered]@{ loglevel = 'warning' }
    inbounds = @([ordered]@{
      tag      = 'socks-in'
      listen   = '127.0.0.1'
      port     = $localSocksPort
      protocol = 'socks'
      settings = [ordered]@{ auth = 'noauth'; udp = $true }
      sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls'); routeOnly = $false }
    })
    outbounds = $muxOutbounds
    routing   = [ordered]@{
      domainStrategy = 'AsIs'
      balancers      = @([ordered]@{ tag = 'lb'; selector = @('CF-'); strategy = [ordered]@{ type = 'roundRobin' } })
      rules          = @([ordered]@{ type = 'field'; network = 'tcp,udp'; balancerTag = 'lb' })
    }
  }

  # 体积守卫：正常整份配置约 78 KB（压缩后约 29 KB）。若序列化结果异常膨胀（上面那类
  # "字符串带附加属性"的回归会把单个 outbound 撑到 MB 级），宁可立刻 [FAIL] 中止，
  # 也不要让计划任务卡在序列化里把内存吃到 10 GB、订阅停止更新却无人察觉。
  $oneProbe = ConvertTo-Json -InputObject $muxOutbounds[0] -Depth 8 -Compress
  if ($oneProbe.Length -gt 4000) {
    Write-Host "[FAIL] mux 配置序列化异常：单个 outbound 达 $($oneProbe.Length) 字符（正常 < 1000），疑似字符串带附加属性，已中止"
    exit 1
  }

  $muxText = '[' + (ConvertTo-Json -InputObject $muxProfile -Depth 12) + ']'
  if ($muxText.Length -gt 200000 -or $muxText.Contains('PSPath')) {
    Write-Host "[FAIL] mux 配置体积异常：$($muxText.Length) 字符（正常约 78 KB），已中止"
    exit 1
  }
  $muxPath = Join-Path -Path $ProjectRoot -ChildPath $MuxSubOut
  [System.IO.File]::WriteAllText($muxPath, $muxText, $utf8NoBom)
  Write-Host "[OK] 整包 mux 订阅：$($ips.Count) 个 outbound (mux 并发 $muxConcurrency, 本地 socks $localSocksPort, roundRobin) -> $muxPath"
}

Write-Host "[OK] 订阅生成完成：vmess 优选 $($vmessList.Count) 个 (上限 $TopN) + 手动链接 $($rawList.Count) 个 + 策略组 $($groupList.Count) 个，写入 $OutPath"
exit 0
