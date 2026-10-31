param (
  [string]$IpFile = "data\surviving_ips.txt",
  [string]$Ledger = "data\node_life.csv",
  [int]$Port = 443,
  [int]$TimeoutMs = 2500,
  [int]$RetainDays = 7,
  [switch]$NoRegister,
  [switch]$RegisterOnly
)

# 本脚本位于 scripts\ 子目录，项目根目录为其父级
$ProjectRoot = Split-Path -Path $PSScriptRoot -Parent

$ipPath = Join-Path -Path $ProjectRoot -ChildPath $IpFile
$ledgerPath = Join-Path -Path $ProjectRoot -ChildPath $Ledger

# 纯 TCP 探测：实测不会触发校园网的按 IP 拉黑（cfst 同样只做 TCP）
function Test-TcpPort([string]$ip, [int]$port, [int]$timeoutMs) {
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $addr = [System.Net.IPAddress]::Parse($ip)
    $ar = $client.BeginConnect($addr, $port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne($timeoutMs, $false) -and $client.Connected) {
      $client.EndConnect($ar)
      return $true
    }
    return $false
  }
  catch { return $false }
  finally { $client.Close() }
}

$fmt = 'yyyy-MM-dd HH:mm:ss'
$now = Get-Date
$nowStr = $now.ToString($fmt)

# ---------------- 读取台账 ----------------
$map = @{}
if (Test-Path $ledgerPath) {
  foreach ($line in (Get-Content $ledgerPath -ErrorAction SilentlyContinue)) {
    $l = "$line".Trim()
    if ([string]::IsNullOrWhiteSpace($l) -or $l.StartsWith('IP,')) { continue }
    $f = $l -split ','
    if ($f.Count -lt 5) { continue }
    $ip = $f[0].Trim()
    if ([string]::IsNullOrWhiteSpace($ip)) { continue }
    $misses = 0
    if ($f.Count -ge 6 -and "$($f[5])".Trim() -match '^\d+$') { $misses = [int]"$($f[5])".Trim() }
    $map[$ip] = [pscustomobject]@{
      IP        = $ip
      FirstSeen = "$($f[1])".Trim()
      LastAlive = "$($f[2])".Trim()
      FirstDead = "$($f[3])".Trim()
      Status    = "$($f[4])".Trim()
      Misses    = $misses
    }
  }
}

# ---------------- 登记本轮订阅节点 ----------------
# 已登记且仍存活的 IP 不重置计时（降级沿用旧 surviving_ips.txt 时不会污染数据）；
# 历史已判死的 IP 被重新选中时重置为新一轮记录。
$registered = 0
if (-not $NoRegister -and (Test-Path $ipPath)) {
  foreach ($ip in @(Get-Content $ipPath | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    if ($map.ContainsKey($ip) -and $map[$ip].Status -eq 'alive') { continue }
    $map[$ip] = [pscustomobject]@{
      IP        = $ip
      FirstSeen = $nowStr
      LastAlive = $nowStr
      FirstDead = ''
      Status    = 'alive'
      Misses    = 0
    }
    $registered++
  }
}

# ---------------- 探测存活 ----------------
# 连续 2 次探测失败才判定死亡，避免单次超时造成误判
$checked = 0
$died = 0
if (-not $RegisterOnly) {
  foreach ($ip in @($map.Keys)) {
    $row = $map[$ip]
    if ($row.Status -ne 'alive') { continue }
    $checked++
    if (Test-TcpPort $ip $Port $TimeoutMs) {
      $row.LastAlive = $nowStr
      $row.Misses = 0
    }
    else {
      $row.Misses = $row.Misses + 1
      if ($row.Misses -ge 2) {
        $row.Status = 'dead'
        $row.FirstDead = $nowStr
        $died++
      }
    }
  }
}

# ---------------- 清理过期记录 ----------------
$cutoff = $now.AddDays(-$RetainDays)
foreach ($ip in @($map.Keys)) {
  $ts = [datetime]::MinValue
  if ([datetime]::TryParse($map[$ip].FirstSeen, [ref]$ts) -and $ts -lt $cutoff) { $map.Remove($ip) }
}

# ---------------- 写回台账（无 BOM） ----------------
$lines = @('IP,FirstSeen,LastAlive,FirstDead,Status,Misses')
$lines += @($map.Values | Sort-Object { $_.FirstSeen } -Descending |
  ForEach-Object { "{0},{1},{2},{3},{4},{5}" -f $_.IP, $_.FirstSeen, $_.LastAlive, $_.FirstDead, $_.Status, $_.Misses })
$utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($ledgerPath, ($lines -join "`n"), $utf8NoBom)

# ---------------- 汇总输出 ----------------
$aliveRows = @($map.Values | Where-Object { $_.Status -eq 'alive' })
$deadRows = @($map.Values | Where-Object { $_.Status -eq 'dead' })

$survivals = @()
foreach ($r in $deadRows) {
  $a = [datetime]::MinValue
  $b = [datetime]::MinValue
  if ([datetime]::TryParse($r.FirstSeen, [ref]$a) -and [datetime]::TryParse($r.FirstDead, [ref]$b) -and $b -ge $a) {
    $survivals += [math]::Round(($b - $a).TotalMinutes, 1)
  }
}

Write-Host "[OK] 存活台账: 总计 $($map.Count) 个 | 存活 $($aliveRows.Count) | 已判定死亡 $($deadRows.Count) | 本轮新登记 $registered | 本次探测 $checked"
if ($survivals.Count -gt 0) {
  $sorted = @($survivals | Sort-Object)
  $avg = [math]::Round((($survivals | Measure-Object -Average).Average), 1)
  $median = $sorted[[int][math]::Floor(($sorted.Count - 1) / 2)]
  Write-Host "     已死节点存活时长(下限): 平均 $avg 分钟 | 中位 $median 分钟 | 最短 $($sorted[0]) | 最长 $($sorted[-1])"
  Write-Host "     注: 间隔探测只能给出下限；『未使用即可长期存活』会表现为存活数远多于死亡数"
}

$curIps = @()
if (Test-Path $ipPath) { $curIps = @(Get-Content $ipPath | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
if ($curIps.Count -gt 0) {
  $curAlive = @($curIps | Where-Object { $map.ContainsKey($_) -and $map[$_].Status -eq 'alive' }).Count
  Write-Host "     本批进度: $curAlive / $($curIps.Count) 仍存活（$Ledger）"
}

exit 0
