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

# ---- 额外一个 HTTP 代理入口（给只认 HTTP 代理、不认 SOCKS 的程序用）----
# 2026-11-07 实测：opencode 是 Bun 编译的原生二进制，fetch 认 HTTPS_PROXY/NO_PROXY，
# 但 SOCKS 直接报 UnsupportedProxyProtocol —— 想让它走隧道只能给 HTTP 代理口。
# 走法：opencode -> 127.0.0.1:10809(http) -> 下面同一套分流规则 -> 均衡器/直连。
# 实测该入口下 api.opencode.ai 404/1.3s（= 到达）、bilibili 直连 0.14s（分流照常生效）。
# CFST_LOCAL_HTTP_PORT=0 关闭这个入口。
$localHttpPort = 10809
if ([int]::TryParse($env:CFST_LOCAL_HTTP_PORT, [ref]$localHttpPort)) { } else { $localHttpPort = 10809 }
if ($localHttpPort -eq $localSocksPort -and $localHttpPort -gt 0) {
  Write-Host "[WARN] CFST_LOCAL_HTTP_PORT 与 socks 端口相同（$localSocksPort），HTTP 入口自动改为 $($localSocksPort + 1)"
  $localHttpPort = $localSocksPort + 1
}

# ---- mux 配置的分流规则（复用 v2rayN 的路由预设）----
# 2026-11-01 实测：v2rayN 对 ConfigType=Custom 的整包配置**不会注入任何路由**
# （binConfigs\config.json 里只有我们写的那条兜底规则），所以在 GUI 里改"路由规则"
# 对 mux 订阅完全无效——国内站点会全部绕道 CF 节点，又慢又浪费握手额度。
# 这里直接读 v2rayN 的预设（guiNDB.db → RoutingItem.RuleSet）转成 Xray 规则写进配置：
# 单一维护口径，以后在 GUI 里增删规则，下一轮生成自动带上。
# CFST_MUX_ROUTE=0 关闭分流（退回"全部走均衡器"）；CFST_V2RAYN_DB 指向 guiNDB.db；
# CFST_V2RAYN_ROUTING 指定预设名（默认 V4-绕过大陆(Whitelist)）。
$muxRouteOn = ($env:CFST_MUX_ROUTE -ne '0')
$v2rayNDb = $env:CFST_V2RAYN_DB
$v2rayNRouting = $env:CFST_V2RAYN_ROUTING
if ([string]::IsNullOrWhiteSpace($v2rayNRouting)) { $v2rayNRouting = 'V4-绕过大陆(Whitelist)' }

# 用 python 只读打开 guiNDB.db（实测可与运行中的 v2rayN 共存，不加锁不复制），
# 输出经过裁剪的规则 JSON（只保留条件字段与 outbound，去掉中文 Remarks 以免编码问题）。
function Get-V2rayNRoutingRules {
  param([string]$DbPath, [string]$Preset)
  $py = @'
import sqlite3, json, sys
sys.stdout.reconfigure(encoding="utf-8")
db, preset = sys.argv[1], sys.argv[2]
con = sqlite3.connect("file:" + db + "?mode=ro", uri=True)
cur = con.cursor()
cur.execute("select RuleSet from RoutingItem where Remarks = ?", (preset,))
row = cur.fetchone()
if row is None:
    cur.execute("select Remarks, RuleSet from RoutingItem")
    for remarks, ruleset in cur.fetchall():
        if preset.lower() in str(remarks).lower():
            row = (ruleset,)
            break
con.close()
if row is None:
    sys.exit(3)
out = []
for r in json.loads(row[0]):
    if not r.get("Enabled", True):
        continue
    item = {"outbound": str(r.get("OutboundTag") or "")}
    for src, dst in (("Domain", "domain"), ("Ip", "ip"), ("Protocol", "protocol")):
        v = r.get(src)
        if isinstance(v, str):
            v = [v]
        if isinstance(v, list):
            v = [str(x).strip() for x in v if str(x).strip() != ""]
            if v:
                item[dst] = v
    for src, dst in (("Port", "port"), ("Network", "network")):
        v = str(r.get(src) or "").strip()
        if v:
            item[dst] = v
    out.append(item)
print(json.dumps(out, ensure_ascii=True))
'@
  $raw = @($py | & python - $DbPath $Preset 2>&1 | ForEach-Object { "$_" })
  if ($LASTEXITCODE -ne 0) { return $null }
  $text = ($raw | Where-Object { $_.TrimStart().StartsWith('[') } | Select-Object -Last 1)
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  try { return @($text | ConvertFrom-Json) } catch { return $null }
}

$routeRules = @()
$routeSource = 'none'
if ($muxRouteOn) {
  $rawRules = $null
  if (-not [string]::IsNullOrWhiteSpace($v2rayNDb) -and (Test-Path $v2rayNDb)) {
    $rawRules = Get-V2rayNRoutingRules -DbPath $v2rayNDb -Preset $v2rayNRouting
  }
  if ($rawRules -and @($rawRules).Count -ge 3) {
    $nDirect = 0; $nProxy = 0; $nBlock = 0
    foreach ($r in $rawRules) {
      # v2rayN 的规则语义是「(Domain 或 IP 或 进程名) 与 Port 与 Protocol」
      # （GUI 原话见规则编辑窗口右上角），而 Xray 单条规则内 domain 与 ip 是**与**关系。
      # 实测：XShell 那条同时写了 domain:774822.xyz 与 ip:<源站IP>，目标域名解析到该 IP
      # 仍不匹配、被丢给均衡器走了 CF 节点。所以这里按「或」拆成两条（domain 一条、ip 一条），
      # Port/Network/Protocol 作为公共条件各自保留。
      # 注意：局部变量名不能叫 $ips —— 那是主流程的存活 IP 列表（PowerShell 变量不分大小写），
      # 遮蔽后 mux 块会被静默跳过（踩过：只生成了链接订阅，mux 文件停在上一轮）。
      $ruleDomains = $null; $ruleIps = $null; $ruleProtocols = $null
      if ($r.PSObject.Properties.Name -contains 'domain') { $ruleDomains = @($r.domain) }
      if ($r.PSObject.Properties.Name -contains 'ip') { $ruleIps = @($r.ip) }
      if ($r.PSObject.Properties.Name -contains 'protocol') { $ruleProtocols = @($r.protocol) }
      $extra = [ordered]@{}
      if ($r.PSObject.Properties.Name -contains 'port') { $extra['port'] = [string]$r.port }
      if ($r.PSObject.Properties.Name -contains 'network') { $extra['network'] = [string]$r.network }
      if ($ruleProtocols -and $ruleProtocols.Count -gt 0) { $extra['protocol'] = $ruleProtocols }

      $branches = @()
      if ($ruleDomains -and $ruleDomains.Count -gt 0) { $branches += @{ Field = 'domain'; Values = $ruleDomains } }
      if ($ruleIps -and $ruleIps.Count -gt 0) { $branches += @{ Field = 'ip'; Values = $ruleIps } }
      if ($branches.Count -eq 0 -and $extra.Count -gt 0) { $branches += @{ Field = $null; Values = $null } }
      if ($branches.Count -eq 0) { continue }

      foreach ($b in $branches) {
        $rule = [ordered]@{ type = 'field' }
        if ($b.Field) { $rule[$b.Field] = $b.Values }
        foreach ($k in $extra.Keys) { $rule[$k] = $extra[$k] }
        switch ([string]$r.outbound) {
          'direct' { $rule['outboundTag'] = 'direct'; $nDirect++ }
          'block' { $rule['outboundTag'] = 'block'; $nBlock++ }
          default { $rule['balancerTag'] = 'lb'; $nProxy++ }
        }
        $routeRules += $rule
      }
    }
    $routeSource = "v2rayN:$v2rayNRouting"
    Write-Host "[OK] mux 分流: 复用 v2rayN 预设 '$v2rayNRouting' 的 $($routeRules.Count) 条规则（直连 $nDirect / 走节点 $nProxy / 拦截 $nBlock）"
  }
  else {
    # 降级：读不到预设也不能让订阅挂掉，用最小分流（内网 + 中国 IP/域名直连）
    $routeRules = @(
      [ordered]@{ type = 'field'; ip = @('geoip:private'); outboundTag = 'direct' },
      [ordered]@{ type = 'field'; ip = @('geoip:cn'); outboundTag = 'direct' },
      [ordered]@{ type = 'field'; domain = @('geosite:cn'); outboundTag = 'direct' }
    )
    $routeSource = 'builtin-fallback'
    Write-Host "[WARN] 读不到 v2rayN 路由预设（CFST_V2RAYN_DB 未配置 / DB 不存在 / python 不可用），已回退内置最小分流：内网 + 中国 IP/域名直连"
  }
}
# 兜底：其余全部走 30 节点负载均衡（Whitelist 语义：只有明确列出的才直连）
$routeRules += [ordered]@{ type = 'field'; network = 'tcp,udp'; balancerTag = 'lb' }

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

  # 主入口用 mixed 而不是 socks（2026-11-07 定案）。
  # 依据：v2rayN 自己生成的所有 inbound 都是 mixed（源码
  # ServiceLib/Services/CoreConfig/V2ray/V2rayInboundService.cs：
  # `inbound.protocol = nameof(EInboundProtocol.mixed)`），即"同一个端口同时说 SOCKS 和 HTTP"。
  # 我们这份整包配置覆盖了它的 inbounds，若这里写 socks，就变成"只有 mux 配置不认 HTTP"，
  # opencode 这类只认 HTTP 代理的程序一换节点就废。写成 mixed 后：选 mux 配置是 mixed（隧道），
  # 选任意普通节点是 v2rayN 的 mixed（那个节点），两边都是 127.0.0.1:10808，一个端口通吃。
  $muxInbounds = @([ordered]@{
    tag      = 'socks-in'
    listen   = '127.0.0.1'
    port     = $localSocksPort
    protocol = 'mixed'
    settings = [ordered]@{ auth = 'noauth'; udp = $true }
    sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls'); routeOnly = $false }
  })
  if ($localHttpPort -gt 0) {
    $muxInbounds += [ordered]@{
      tag      = 'http-in'
      listen   = '127.0.0.1'
      port     = $localHttpPort
      protocol = 'http'
      settings = [ordered]@{ timeout = 360 }
      sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls'); routeOnly = $false }
    }
  }

  $muxProfile = [ordered]@{
    remarks  = 'CFST-AUTO-mux'
    log      = [ordered]@{ loglevel = 'warning' }
    inbounds = $muxInbounds
    outbounds = $muxOutbounds
    routing   = [ordered]@{
      # IPIfNonMatch：让 geoip:cn / 预设里的 IP 规则对"域名目标"也生效（先解析再匹配 IP 段）
      domainStrategy = 'IPIfNonMatch'
      balancers      = @([ordered]@{ tag = 'lb'; selector = @('CF-'); strategy = [ordered]@{ type = 'roundRobin' } })
      rules          = @($routeRules)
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
  $httpDesc = if ($localHttpPort -gt 0) { "http $localHttpPort" } else { 'http 关闭' }
  Write-Host "[OK] 整包 mux 订阅：$($ips.Count) 个 outbound (mux 并发 $muxConcurrency, 本地 socks $localSocksPort / $httpDesc, roundRobin, 分流 $routeSource) -> $muxPath"
}

# ---- 额度桶本地 xray 整包配置（香港双源 IP + 阿里云单源 IP）----
# 为什么需要它：opencode 免费额度按"源 IP / 桶"计算，一个桶用完后换出口 IP 可以继续用。
# 香港那台机器上绑了两个 IPv4（同一域名、两条不同 WS path，源站各自 inet4_bind_address），
# 所以是两份桶（hk-a / hk-b）；阿里云机器只有一个公网出口，直接走 443 上的 VLESS-WS，
# 是第三份额外桶（aliyun）。这里生成的是**自己跑的 xray 配置**（对象，不是 v2rayN 的
# JSON 数组订阅），由 Start-TunnelHK.vbs 拉起，监听 10818 / 10828 / 10838 三个 mixed 入口。
# 与 v2rayN（10808，美国桶）完全隔离：v2rayN 怎么重载都不影响这些入口。
# CFST_TUNNEL_HK=0 关闭香港桶；缺配置时只 [WARN] 跳过，不影响主订阅。
$hkOn = ($env:CFST_TUNNEL_HK -ne '0')
$hkHost = $env:CFST_HK_HOST
$hkPathA = $env:CFST_HK_PATH_A
$hkPathB = $env:CFST_HK_PATH_B
$hkPortA = 10818
if ([int]::TryParse($env:CFST_TUNNEL_PORT_HK_A, [ref]$hkPortA)) { } else { $hkPortA = 10818 }
$hkPortB = 10828
if ([int]::TryParse($env:CFST_TUNNEL_PORT_HK_B, [ref]$hkPortB)) { } else { $hkPortB = 10828 }
if ($hkPortA -le 0) { $hkPortA = 10818 }
if ($hkPortB -le 0) { $hkPortB = 10828 }

if ($hkOn -and ([string]::IsNullOrWhiteSpace($hkHost) -or [string]::IsNullOrWhiteSpace($hkPathA) -or [string]::IsNullOrWhiteSpace($hkPathB))) {
  Write-Host '[WARN] 香港额度桶缺少配置（CFST_HK_HOST / CFST_HK_PATH_A / CFST_HK_PATH_B），本轮跳过 hk-a / hk-b'
  $hkOn = $false
}

# 阿里云桶：单一出口 IP，不经过 Cloudflare 边缘，直接连源站 443 上的 VLESS-WS。
# CFST_TUNNEL_ALIYUN=1 才启用；缺 host/path 时只告警跳过，不影响其他桶。
$aliOn = ($env:CFST_TUNNEL_ALIYUN -eq '1')
$aliHost = $env:CFST_ALIYUN_HOST
$aliPath = $env:CFST_ALIYUN_PATH
$aliUuid = $env:CFST_ALIYUN_UUID
if ([string]::IsNullOrWhiteSpace($aliUuid)) { $aliUuid = $Uuid }
$aliAddr = $env:CFST_ALIYUN_ADDR
$aliPort = 10838
if ([int]::TryParse($env:CFST_TUNNEL_PORT_ALIYUN, [ref]$aliPort)) { } else { $aliPort = 10838 }
if ($aliPort -le 0) { $aliPort = 10838 }
if ($aliOn -and ([string]::IsNullOrWhiteSpace($aliHost) -or [string]::IsNullOrWhiteSpace($aliPath) -or [string]::IsNullOrWhiteSpace($aliAddr))) {
  Write-Host '[WARN] 阿里云额度桶缺少配置（CFST_ALIYUN_HOST / CFST_ALIYUN_ADDR / CFST_ALIYUN_PATH），本轮跳过 aliyun'
  $aliOn = $false
}

$buildXray = ($aliOn -or ($hkOn -and $ips.Count -ge 1))
if ($buildXray) {
  $xrayOutbounds = @()
  $xrayInbounds = @()
  $xrayBalancers = @()
  $xrayRules = @()

  # 香港：每条 PATH 一套 30 个 outbound（一个 CF 边缘 IP 一条，tag 前缀区分桶）。
  if ($hkOn -and $ips.Count -ge 1) {
    foreach ($ip in $ips) {
      foreach ($pair in @(
          @{ Tag = 'HK-A'; Path = $hkPathA },
          @{ Tag = 'HK-B'; Path = $hkPathB })) {
        $xrayOutbounds += [ordered]@{
          tag            = "$($pair.Tag)-$ip"
          protocol       = 'vless'
          settings       = [ordered]@{
            vnext = @([ordered]@{
              address = [string]$ip
              port    = 443
              users   = @([ordered]@{ id = $Uuid; encryption = 'none' })
            })
          }
          streamSettings = [ordered]@{
            network      = 'ws'
            security     = 'tls'
            tlsSettings  = [ordered]@{ serverName = [string]$hkHost; allowInsecure = $false }
            wsSettings   = [ordered]@{ path = [string]$pair.Path; host = [string]$hkHost }
          }
          mux            = [ordered]@{ enabled = $true; concurrency = $muxConcurrency; xudpConcurrency = 16; xudpProxyUDP443 = 'reject' }
        }
      }
    }
    foreach ($hkIn in @(
        @{ Tag = 'hk-a-in'; Port = $hkPortA },
        @{ Tag = 'hk-b-in'; Port = $hkPortB })) {
      $xrayInbounds += [ordered]@{
        tag = $hkIn.Tag; listen = '127.0.0.1'; port = [int]$hkIn.Port; protocol = 'mixed'
        settings = [ordered]@{ auth = 'noauth'; udp = $true }
        sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls'); routeOnly = $false }
      }
    }
    $xrayBalancers += [ordered]@{ tag = 'lb-a'; selector = @('HK-A-'); strategy = [ordered]@{ type = 'roundRobin' } }
    $xrayBalancers += [ordered]@{ tag = 'lb-b'; selector = @('HK-B-'); strategy = [ordered]@{ type = 'roundRobin' } }
  }

  # 阿里云：单个直连出口 + 单个 mixed 入口，tag 前缀 ALIYUN- 供心跳识别节点 IP。
  if ($aliOn) {
    $xrayOutbounds += [ordered]@{
      tag            = "ALIYUN-$aliAddr"
      protocol       = 'vless'
      settings       = [ordered]@{
        vnext = @([ordered]@{
          address = [string]$aliAddr
          port    = 443
          users   = @([ordered]@{ id = $aliUuid; encryption = 'none' })
        })
      }
      streamSettings = [ordered]@{
        network      = 'ws'
        security     = 'tls'
        tlsSettings  = [ordered]@{ serverName = [string]$aliHost; allowInsecure = $false }
        wsSettings   = [ordered]@{ path = [string]$aliPath; host = [string]$aliHost }
      }
      mux            = [ordered]@{ enabled = $true; concurrency = $muxConcurrency; xudpConcurrency = 16; xudpProxyUDP443 = 'reject' }
    }
    $xrayInbounds += [ordered]@{
      tag = 'aliyun-in'; listen = '127.0.0.1'; port = $aliPort; protocol = 'mixed'
      settings = [ordered]@{ auth = 'noauth'; udp = $true }
      sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls'); routeOnly = $false }
    }
    $xrayBalancers += [ordered]@{ tag = 'lb-aliyun'; selector = @('ALIYUN-'); strategy = [ordered]@{ type = 'roundRobin' } }
  }

  # 分流规则按入口复制一份：direct/block 原样保留，原本走 'lb' 的改成各自入口的均衡器。
  # 这样从 10818/10828 进来的流量只落到各自 HK 的 30 个 IP，从 10838 进来的只落到阿里云出口。
  foreach ($pair in @(
      @{ In = 'hk-a-in'; Lb = 'lb-a'; On = ($hkOn -and $ips.Count -ge 1) },
      @{ In = 'hk-b-in'; Lb = 'lb-b'; On = ($hkOn -and $ips.Count -ge 1) },
      @{ In = 'aliyun-in'; Lb = 'lb-aliyun'; On = $aliOn })) {
    if (-not $pair.On) { continue }
    foreach ($r in $routeRules) {
      $copy = [ordered]@{}
      foreach ($k in $r.Keys) {
        if ($k -eq 'balancerTag') { $copy['balancerTag'] = $pair.Lb } else { $copy[$k] = $r[$k] }
      }
      if (-not $copy.Contains('inboundTag')) { $copy['inboundTag'] = @($pair.In) }
      $xrayRules += $copy
    }
  }

  $xrayOutbounds += [ordered]@{ tag = 'direct'; protocol = 'freedom' }
  $xrayOutbounds += [ordered]@{ tag = 'block'; protocol = 'blackhole' }

  $xrayProfile = [ordered]@{
    # 日志写进项目 data\ 下，便于事后判断"隧道是不是根本没起来"；绝对路径避免工作目录歧义
    log      = [ordered]@{
      loglevel  = 'warning'
      output    = (Join-Path $ProjectRoot 'data\xray_hk.log')
      timestamp = $true
    }
    inbounds  = @($xrayInbounds)
    outbounds = $xrayOutbounds
    routing   = [ordered]@{
      domainStrategy = 'IPIfNonMatch'
      balancers      = @($xrayBalancers)
      rules          = @($xrayRules)
    }
  }

  # 体积守卫：60 个 outbound 正常约 150 KB；异常膨胀（字符串带附加属性）时立刻失败。
  $xrayOneProbe = ConvertTo-Json -InputObject $xrayOutbounds[0] -Depth 8 -Compress
  if ($xrayOneProbe.Length -gt 4000) {
    Write-Host "[FAIL] 额度桶 xray 配置序列化异常：单个 outbound 达 $($xrayOneProbe.Length) 字符，已中止"
    exit 1
  }
  $xrayText = ConvertTo-Json -InputObject $xrayProfile -Depth 12
  if ($xrayText.Length -gt 400000 -or $xrayText.Contains('PSPath')) {
    Write-Host "[FAIL] 额度桶 xray 配置体积异常：$($xrayText.Length) 字符，已中止"
    exit 1
  }
  $xrayOutPath = Join-Path -Path $ProjectRoot -ChildPath 'data\xray_hk_config.json'
  [System.IO.File]::WriteAllText($xrayOutPath, $xrayText, $utf8NoBom)
  # 只打印桶的数量与端口，不回显域名/path/UUID 等凭据
  $hkDesc = if ($hkOn -and $ips.Count -ge 1) { "hk-a/hk-b 2 条 WS path x $($ips.Count) 个边缘 IP（mixed $hkPortA / $hkPortB）" } else { '香港桶未启用' }
  $aliDesc = if ($aliOn) { "aliyun 1 个直连出口（mixed $aliPort）" } else { '阿里云桶未启用' }
  Write-Host "[OK] 额度桶 xray 配置：$hkDesc；$aliDesc（mux 并发 $muxConcurrency，roundRobin，分流 $routeSource）-> $xrayOutPath"
}

# ============================================================================
# ---- 出口池快照 data\egress_pool.json ----
# 为什么需要：额度按【源站出口 IP】计，CF 边缘 IP 只是传输细节。此前出口清单散在三处
# （shim 的 BUCKET_PORTS、Watch-Quota 的 $BucketOrder、心跳的端口表），加一个出口要改三处；
# 更要命的是"消费者手里的配置有没有跟上换血"没有统一判据，于是发生过 HK xray 用着
# 5 小时前那批已烧掉的边缘 IP 长达 9 小时（docs\bugs.md #17）。
# 现在每次刷新产出一份带 generation 的池快照：任何消费方比对 gen 就知道自己拿的是不是旧的。
# 注意：这里只"生产快照"，不改变订阅产物；任何失败都只打 [WARN]，绝不影响订阅生成。
# ============================================================================
try {
  $poolPath = Join-Path -Path $ProjectRoot -ChildPath 'data\egress_pool.json'
  $poolGen  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

  # 探测单个成员的出口：走它的隧道口问一次 cloudflare trace，拿 egress IP 与机房码。
  # 返回 @{ ip=..; colo=..; err=.. }；拿不到不算失败（这是观测数据，不是运行判据）。
  function Get-PoolEgress([int]$Port) {
    $res = @{ ip = ''; colo = ''; err = '' }
    try {
      $listening = [bool](Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1)
      if (-not $listening) { $res.err = "port $Port not listening"; return $res }
      $raw = & curl.exe -sS --max-time 6 --proxy "socks5h://127.0.0.1:$Port" https://challenges.cloudflare.com/cdn-cgi/trace 2>&1
      $ipLine   = @($raw | Select-String -Pattern '^ip='   | Select-Object -First 1)
      $coloLine = @($raw | Select-String -Pattern '^colo=' | Select-Object -First 1)
      if ($ipLine)   { $res.ip   = ([string]$ipLine[0].Line   -replace '^ip=',   '').Trim() }
      if ($coloLine) { $res.colo = ([string]$coloLine[0].Line -replace '^colo=', '').Trim() }
      if (-not $res.ip) { $res.err = 'no trace reply' }
    } catch { $res.err = $_.Exception.GetType().Name }
    return $res
  }

  # us 桶的"事实"采集（2026-12-24，docs\bugs.md #22）：10808 的出口由 v2rayN **当时跑的配置**
  # 决定，池里必须把这份证据留下来 —— 今天事后排查时完全无从判断"那 6 小时的 us 究竟是谁"。
  # 这里只记事实、不做判定：合格与否统一由 scripts\Watch-Quota.ps1 的 Test-BucketIdentity 判。
  # 判据写两处迟早给出两个答案（docs\bugs.md #17 就是这么来的）。
  function Get-V2rayNKernelFacts {
    $f = @{ remarks = ''; nodes = -1 }
    try {
      $cfgPath = $env:CFST_V2RAYN_CONFIG
      if ([string]::IsNullOrWhiteSpace($cfgPath) -and -not [string]::IsNullOrWhiteSpace($v2rayNDb) -and (Test-Path $v2rayNDb)) {
        # <root>\guiConfigs\guiNDB.db -> <root>\binConfigs\config.json
        $cfgPath = Join-Path (Split-Path (Split-Path $v2rayNDb -Parent) -Parent) 'binConfigs\config.json'
      }
      if ([string]::IsNullOrWhiteSpace($cfgPath) -or -not (Test-Path $cfgPath)) { return $f }
      $raw = [System.IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8)
      $m = [regex]::Match($raw, '"remarks"\s*:\s*"([^"]*)"')
      if ($m.Success) { $f.remarks = $m.Groups[1].Value }
      # 只数 IPv4 节点：我们那份整包配置的 30 个节点地址就是 CF 边缘 IPv4
      $f.nodes = ([regex]::Matches($raw, '"address"\s*:\s*"\d{1,3}(\.\d{1,3}){3}"')).Count
    } catch { }
    return $f
  }

  # 成员定义：id / 隧道口 / 谁在跑这个隧道 / 它的配置文件（供漂移检测）/ 优先级。
  # us 桶由 v2rayN 自身托管（内核重载靠提权任务 CFST-Reload-Core），
  # hk-a/hk-b 由 data\xray_hk_config.json + 独立 xray 实例托管（靠 Start-TunnelHK -Ensure）。
  $poolMembers = @()
  $usPort = 10808
  if (-not [int]::TryParse($env:CFST_TUNNEL_PORT, [ref]$usPort)) { $usPort = 10808 }
  if ($usPort -le 0) { $usPort = 10808 }
  $usEgress = Get-PoolEgress $usPort
  $usFacts = Get-V2rayNKernelFacts
  $poolMembers += [pscustomobject]@{
    id        = [string]'us'
    priority  = 10
    port      = [int]$usPort
    owner     = [string]'v2rayN'
    config    = [string]'v2rayN:binConfigs\config.json'
    edge_count = [int]@($ips).Count
    egress_ip = [string]$usEgress.ip
    colo      = [string]$usEgress.colo
    probe_err = [string]$usEgress.err
    # 事实字段（判定见 Watch-Quota 的 Test-BucketIdentity）：remarks 不是 CFST-AUTO-mux
    # 就说明此刻 10808 根本不是我们的美国源站
    kernel_remarks = [string]$usFacts.remarks
    kernel_nodes   = [int]$usFacts.nodes
  }
  if ($hkOn) {
    # 用 $hkOn 而不是只看 CFST_TUNNEL_HK：缺 HK 域名/path 时上面已把 $hkOn 置 false，
    # 池里就不该出现一个"配置根本没生成"的成员。
    foreach ($m in @(
      @{ id='hk-a'; port=$hkPortA; prio=20 },
      @{ id='hk-b'; port=$hkPortB; prio=30 }
    )) {
      $eg = Get-PoolEgress ([int]$m.port)
      $poolMembers += [pscustomobject]@{
        id        = [string]$m.id
        priority  = [int]$m.prio
        port      = [int]$m.port
        owner     = [string]'xray_hk'
        config    = [string]'data\xray_hk_config.json'
        edge_count = [int]@($ips).Count
        egress_ip = [string]$eg.ip
        colo      = [string]$eg.colo
        probe_err = [string]$eg.err
      }
    }
  }

  if ($aliOn) {
    # 阿里云桶与 hk-a/hk-b 共用 data\xray_hk_config.json，但只有一个直连出口 IP。
    $eg = Get-PoolEgress ([int]$aliPort)
    $poolMembers += [pscustomobject]@{
      id        = [string]'aliyun'
      priority  = 40
      port      = [int]$aliPort
      owner     = [string]'xray_hk'
      config    = [string]'data\xray_hk_config.json'
      edge_count = 1
      egress_ip = [string]$eg.ip
      colo      = [string]$eg.colo
      probe_err = [string]$eg.err
    }
  }

  # 直连腿：校园网常常只有一条 IPv4（CGNAT 整池共用，额度按出口 IP 计时它是"共享额度"，
  # 且它耗尽不代表我们的隧道出口耗尽）。IPv6 腿要"有全局地址 + 有 ::/0 路由"才算存在，
  # 运行时由消费方自己再判一次——这里只留刷新时刻的快照，避免对着不存在的腿反复超时。
  $v6Addr  = @(Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
               Where-Object { $_.IPAddress -notlike 'fe80*' -and $_.IPAddress -ne '::1' })
  $v6Route = @(Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -ErrorAction SilentlyContinue)
  $directV6 = ($v6Addr.Count -gt 0 -and $v6Route.Count -gt 0)

  $pool = [pscustomobject]@{
    schema       = 1
    generation   = [int]$poolGen
    generated_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    # 说明：PS 5.1 的 ConvertTo-Json 对"单元素数组"会塌成对象，消费方（Python）必须兼容
    # dict / list 两种形状；正常配置下隧道成员有 3 个，不会触发。
    note         = 'egress quota is counted by ORIGIN source IP; edge IPs are transport only. Consumers must compare generation before trusting cached state.'
    members      = $poolMembers
    direct       = [pscustomobject]@{
      v4_present = $true
      v4_shared  = $true
      v6_present = [bool]$directV6
      v6_reason  = [string]$(if ($directV6) { '' } else { "global_v6=$($v6Addr.Count) default_route=$($v6Route.Count)" })
    }
  }
  $poolText = ConvertTo-Json -InputObject $pool -Depth 6
  if ($poolText.Contains('PSPath')) { throw 'pool json polluted by PSNoteProperty' }
  [System.IO.File]::WriteAllText($poolPath, $poolText, $utf8NoBom)
  Write-Host "[OK] 出口池快照：$($poolMembers.Count) 个隧道成员 + direct(v6=$directV6)，generation=$poolGen -> $poolPath"
} catch {
  Write-Host "[WARN] 出口池快照生成失败（不影响订阅）：$($_.Exception.Message)"
}

Write-Host "[OK] 订阅生成完成：vmess 优选 $($vmessList.Count) 个 (上限 $TopN) + 手动链接 $($rawList.Count) 个 + 策略组 $($groupList.Count) 个，写入 $OutPath"
exit 0
