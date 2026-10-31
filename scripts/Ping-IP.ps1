param (
  [int]$TargetCount = 8,
  [string]$IpFile = "data\ip.txt",
  [string]$OutCsv = "data\result.csv",
  [string]$OutRawIp = "data\surviving_ips.txt",
  [string]$ToxicPrefixes = $env:CFST_TOXIC_PREFIXES,
  [string]$BurnedFile = "data\burned_ips.txt",
  [int]$BurnedTtlHours = 0,
  [switch]$SkipClean,
  [switch]$AllowTransparentProxy
)

# 本脚本位于 scripts\ 子目录，项目根目录（含 cfst.exe 与 data\）为其父级
$ProjectRoot = Split-Path -Path $PSScriptRoot -Parent

$exePath = Join-Path -Path $ProjectRoot -ChildPath "cfst.exe"
$ipFilePath = Join-Path -Path $ProjectRoot -ChildPath $IpFile
$csvPath = Join-Path -Path $ProjectRoot -ChildPath $OutCsv
$rawIpPath = Join-Path -Path $ProjectRoot -ChildPath $OutRawIp
$pingFile = Join-Path -Path $ProjectRoot -ChildPath "data\ip.ping.txt"
$burnedPath = Join-Path -Path $ProjectRoot -ChildPath $BurnedFile

# 毒瘤网段黑名单：逗号分隔的 IP 前缀数组（CFST_TOXIC_PREFIXES），按 StartsWith("前缀.") 匹配。
# 过滤放在 Ping 阶段而非 Fetch 阶段：修改 .env 即时对既有缓存生效，不依赖拉取源可用性。
function Test-Toxic([string]$line, [string[]]$prefixes) {
  foreach ($p in $prefixes) { if ($line.StartsWith($p + '.')) { return $true } }
  return $false
}

if (!(Test-Path $exePath)) { Write-Host "[FAIL] 找不到 cfst.exe: $exePath"; exit 1 }
if (!(Test-Path $ipFilePath)) { Write-Host "[FAIL] 找不到 IP 源文件: $ipFilePath"; exit 1 }

# ---------------- 代理守卫 ----------------
# cfst.exe 为 Go 裸 TCP 直连，系统代理/PAC/HTTP_PROXY 均不影响其测速；
# 但 TUN 模式（v2rayN TUN / Clash 虚拟网卡等）在路由层劫持全部流量，
# 测速包会被送进代理隧道，优选结果失真，且无人值守时会静默产出垃圾订阅。
$defRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
  Sort-Object RouteMetric | Select-Object -First 1
if ($defRoute) {
  $adapter = Get-NetAdapter -InterfaceIndex $defRoute.ifIndex -ErrorAction SilentlyContinue
  $isTun = ($adapter.InterfaceDescription -match 'wintun|utun|tap' -or $adapter.Name -match 'tun')
  if ($isTun) {
    if ($AllowTransparentProxy) {
      Write-Host "[WARN] 默认路由经虚拟网卡 [$($adapter.Name)]，测速结果可能失真（已指定 -AllowTransparentProxy，继续执行）"
    }
    else {
      Write-Host "[ABORT] 检测到 TUN/透明代理：默认路由走虚拟网卡 [$($adapter.Name)]"
      Write-Host "        cfst 的 TCP 测速流量会被代理劫持，优选结果不真实。请任选其一："
      Write-Host "        1. 关闭 v2rayN/Clash 的 TUN 模式，改用 PAC/规则模式（裸 TCP 测速不受系统代理影响）"
      Write-Host "        2. 测速期间临时退出全局代理客户端"
      Write-Host "        3. 确知影响可接受时追加 -AllowTransparentProxy 强制继续"
      exit 1
    }
  }
}

# 系统代理仅提示（不影响 cfst），Fetch 阶段走代理下载 CIDR 属正常现象
$ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
if ($ie.ProxyEnable -eq 1) {
  Write-Host "[INFO] 系统代理已开启 ($($ie.ProxyServer))，不影响 cfst 裸 TCP 测速，继续执行"
}
# ------------------------------------------

# ---------------- 黑名单过滤 ----------------
$ipLines = @(Get-Content $ipFilePath | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ([string]::IsNullOrWhiteSpace($ToxicPrefixes)) {
  $toxicArr = @('162.159', '162.158', '108.162', '172.66')
} else {
  $toxicArr = @($ToxicPrefixes -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
$toxicCount = @($ipLines | Where-Object { Test-Toxic $_ $toxicArr }).Count

if ($SkipClean.IsPresent -or ($env:CFST_SKIP_CLEAN -eq '1')) {
  $testLines = $ipLines
  Write-Host "[WARN] 已跳过毒瘤网段过滤 (CFST_SKIP_CLEAN/-SkipClean)，放行 $toxicCount 条已知问题段，测速结果请自行把关"
}
else {
  $testLines = @($ipLines | Where-Object { -not (Test-Toxic $_ $toxicArr) })
  Write-Host "[INFO] 黑名单过滤: 前缀 [$($toxicArr -join ' | ')]，剔除 $toxicCount 条，余 $($testLines.Count) 条进入测速"
}
if (@($testLines).Count -eq 0) {
  Write-Host "[FAIL] 过滤后无可测 IP，请检查 CFST_TOXIC_PREFIXES 是否过宽"
  exit 1
}
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($pingFile, ($testLines -join "`n"), $utf8NoBom)
# --------------------------------------------

# ---------------- 已用 IP 轮换（反批量拉黑） ----------------
# 校园网出口会对"真正承载过代理流量"的目的 IP 做整 IP 黑洞（轻则数分钟，重则数小时）。
# 因此凡是进入过订阅的 IP 都在有效期内不再复用：每次重跑都是换血，而不是反复选中
# 同一批刚解封的 IP（反复触碰会让它们更快进入长封禁）。
if ($BurnedTtlHours -le 0) {
  $ttlParsed = 0
  if ([int]::TryParse($env:CFST_BURNED_TTL_HOURS, [ref]$ttlParsed) -and $ttlParsed -gt 0) { $BurnedTtlHours = $ttlParsed }
  # 2026-10-21 实测：昨日被判死的 9 个 IP 次日全部自愈（黑洞只持续数小时，非永久）。
  # 冷却期按"单轮消耗量"设定：历史上可长期连续使用的配置是 30 个 / 6 小时 = 120 个/天，
  # 24h 冷却需要同时压住 120 个候选（池子约 200 个，勉强），6h 冷却只需压住 30 个，留足余量。
  # 曾出现"换不来新 IP"是因为轮换被改成 20 分钟一轮（8 个/20 分钟 = 576 个/天 > 池容量）。
  else { $BurnedTtlHours = 6 }
}

function Read-BurnedMap([string]$path, [int]$ttlHours) {
  $map = @{}
  if (!(Test-Path $path)) { return $map }
  $now = Get-Date
  foreach ($line in (Get-Content $path -ErrorAction SilentlyContinue)) {
    $l = "$line".Trim()
    if ([string]::IsNullOrWhiteSpace($l) -or $l.StartsWith('#')) { continue }
    $parts = $l -split '[|\t]', 2
    $ip = $parts[0].Trim()
    if ([string]::IsNullOrWhiteSpace($ip)) { continue }
    $ts = [datetime]::MinValue
    if ($parts.Count -ge 2 -and [datetime]::TryParse($parts[1].Trim(), [ref]$ts)) {
      if (($now - $ts).TotalHours -lt $ttlHours) { $map[$ip] = $ts }
    }
    else {
      # 无时间戳的历史条目：视为刚写入，避免旧格式被一次性丢弃
      $map[$ip] = $now
    }
  }
  return $map
}

function Save-BurnedMap([string]$path, $map, [System.Text.Encoding]$enc) {
  $lines = @($map.GetEnumerator() | Sort-Object { $_.Value } -Descending |
    ForEach-Object { "{0}|{1}" -f $_.Key, $_.Value.ToString('yyyy-MM-dd HH:mm:ss') })
  [System.IO.File]::WriteAllText($path, ($lines -join "`n"), $enc)
}

$burnedMap = Read-BurnedMap $burnedPath $BurnedTtlHours
Write-Host "[INFO] 已用 IP 轮换: 历史记录 $($burnedMap.Count) 个（有效期 $BurnedTtlHours 小时，配置项 CFST_BURNED_TTL_HOURS），本轮不再选用"
# ------------------------------------------------------------

# 注意：故意不预删 surviving_ips.txt——测速失败时 Main.ps1 需要降级沿用旧存活列表；
# 成功路径由 WriteAllLines 整体覆盖，不存在脏数据残留
if (Test-Path $csvPath) { Remove-Item $csvPath -Force }

# 通过管道向 stdin 喂入空行，自动满足 cfst.exe 结尾的“按下回车键退出”，无需人工干预
# & 调用为同步串行：本行结束后才会继续往下执行
# -n 32：把并发 SYN 从默认 200 降到 32，避免一次扫测就在出口设备上形成"批量探测"特征
#        （纯 TCP 探测不会触发拉黑，但畸形的高并发突发仍可能被限速/标记）
'' | & $exePath -f $pingFile -tp 443 -dd -tl 300 -n 32 -dn $TargetCount -o $csvPath

if (!(Test-Path $csvPath)) {
  Write-Host "[FAIL] 测速执行失败，未生成 $OutCsv (cfst 退出码: $LASTEXITCODE)"
  exit 1
}

$csvData = Get-Content $csvPath | Select-Object -Skip 1 | Where-Object { $_.Trim() } | ConvertFrom-Csv -Header "IP", "Sent", "Recv", "Loss", "Ping", "Speed"
$currentTime = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

if ($csvData) {
  # 排除历史已用 IP（CFST_BURNED_TTL_HOURS 小时内），再按延迟升序取前 $TargetCount 个
  $candidates = @(@($csvData) | Where-Object { -not $burnedMap.ContainsKey(("$($_.IP)").Trim()) })
  $skipped = @($csvData).Count - $candidates.Count

  # 冷却池凑不满 $TargetCount 时按"最久未用优先"回补：本 csvData 里的 IP 刚通过 TCP 探测，
  # 说明黑洞已解除（自愈）。不回补会让流水线在池子耗尽时直接失败（历史现象：换不来新 IP）。
  $refilled = 0
  if (@($candidates).Count -lt $TargetCount) {
    $need = $TargetCount - @($candidates).Count
    $healed = @(@($csvData) |
      Where-Object { $burnedMap.ContainsKey(("$($_.IP)").Trim()) } |
      Sort-Object { $burnedMap[("$($_.IP)").Trim()] } |
      Select-Object -First $need)
    if (@($healed).Count -gt 0) {
      $candidates = @($candidates) + @($healed)
      $refilled = @($healed).Count
    }
  }

  $topNodes = $candidates | Sort-Object { [double]$_.Ping } | Select-Object -First $TargetCount

  if (-not $topNodes) {
    Write-Host "[FAIL] [$currentTime] 候选 IP 全部处于已用冷却期（$BurnedTtlHours 小时内用过），无可用新 IP。"
    Write-Host "        可降低 CFST_BURNED_TTL_HOURS、扩大 CIDR 源，或等待冷却到期后重跑。"
    exit 1
  }

  [System.IO.File]::WriteAllLines($rawIpPath, @($topNodes | ForEach-Object { $_.IP }), $utf8NoBom)

  # 本轮入选的 IP 立刻记为已用：下一次重跑必然换血，不会反复触碰同一批 IP
  $stamp = Get-Date
  foreach ($node in $topNodes) { $burnedMap[("$($node.IP)").Trim()] = $stamp }
  Save-BurnedMap $burnedPath $burnedMap $utf8NoBom

  Write-Host "[OK] [$currentTime] 测速完成，按延迟排序后保留前 $(@($topNodes).Count) 个优选节点 (上限 $TargetCount)："
  Write-Host "     已用 IP 轮换: 排除冷却期内旧 IP $skipped 个，池中剩余候选 $($candidates.Count) 个$(if ($refilled -gt 0) { " (含 $refilled 个自愈回补)" })"
  foreach ($node in $topNodes) {
    Write-Host "  -> IP: $($node.IP) | 延迟: $($node.Ping) ms"
  }
}
else {
  Write-Host "[FAIL] [$currentTime] 没有测出任何符合条件的 IP。"
  exit 1
}

exit 0
