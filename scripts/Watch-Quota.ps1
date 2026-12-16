param(
  [switch]$Once,           # 只扫描一次就退出（调试用）
  [switch]$Status          # 只打印当前状态，不进入循环
)

# ============================================================================
# 额度守护：opencode 免费额度用完后，自动把出口切到下一个"额度桶"
# ============================================================================
# 背景：opencode 免费模型按源 IP 计量。一个桶（源 IP）用完后，换一个出口 IP
# 可以继续免费用（不伪造客户端标识、不买 OpenCode Go）。
# 三个桶（data\quota_active）：
#   us   -> v2rayN mux 整包配置（本地 10808，CF 边缘 IP）
#   hk-a -> 香港机器 IPv4 #1（本地 xray 10818）
#   hk-b -> 香港机器 IPv4 #2（本地 xray 10828）
# 杭州节点已备案，跳过。
#
# 触发判据：opencode 日志里出现 "Free usage limit reached"（也兼容
# AI.Error.QuotaExceeded）。只读日志尾部增量，启动时把偏移置到文件末尾，
# 历史错误不会误触发。
#
# 动作链（只在 proxy_mode=proxy 时执行）：
#   1. 按 us -> hk-a -> hk-b -> us 找下一个桶，写 data\quota_active
#   2. 若目标桶是香港：确保/重启本地香港隧道（scripts\Start-TunnelHK.ps1 -Restart）
#   3. 发 1 条 `opencode run` 最小请求自证（走 shim，自然走新桶）
#   4. 探针失败 -> 回滚到上一个桶，记 [ABORT]，冷却 10 分钟；
#   5. 无论成败，把 data\shim_recycle 序号 +1（10 分钟最多 3 次）：shim 会断开
#      所有已建立连接，客户端重连后才会用上新的出口——老连接不会自己迁移。
#      成功 -> 记 [SWITCH]，清空偏移到文件末尾（探针自身产生的日志不重复触发）
#
# 单实例：互斥量 Local\CFST-QuotaWatch，重复启动直接退出。
# 日志：data\quota_watch.log（>2MB 轮转 .1）。
# 由根目录 Start-QuotaWatch.vbs 静默启动（已挂用户启动目录）。
# CFST_QUOTA_WATCH=0 可关闭。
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

$logFile = Join-Path $ProjectRoot 'data\quota_watch.log'
$quotaFile = Join-Path $ProjectRoot 'data\quota_active'
$modeFile = Join-Path $ProjectRoot 'data\proxy_mode'
$healthFile = Join-Path $ProjectRoot 'data\tunnel_health'
$recycleFile = Join-Path $ProjectRoot 'data\shim_recycle'
$recycleHistFile = Join-Path $ProjectRoot 'data\shim_recycle.hist'
$RecycleEnabled = ($env:CFST_SHIM_RECYCLE -ne '0')
$RecycleMaxPer10Min = 3
$shimLogFile = Join-Path $ProjectRoot 'data\shim_proxy.log'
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

function Get-IntEnv([string]$Name, [int]$Default) {
  $v = 0
  $raw = [Environment]::GetEnvironmentVariable($Name)
  if ([int]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
  return $Default
}

# ---- 参数 ----
$Interval = Get-IntEnv 'CFST_QUOTA_WATCH_INTERVAL' 30
$ProbeTimeout = Get-IntEnv 'CFST_QUOTA_PROBE_TIMEOUT' 120
$Model = $env:CFST_QUOTA_MODEL
if ([string]::IsNullOrWhiteSpace($Model)) { $Model = 'opencode/deepseek-v4.1-flash-free' }
$HkEnabled = ($env:CFST_TUNNEL_HK -ne '0')
$CooldownSec = 600   # 探针失败后的冷却，避免来回折腾

# ---- opencode 日志路径 ----
$OpenCodeLog = $env:CFST_OPENCODE_LOG
if ([string]::IsNullOrWhiteSpace($OpenCodeLog)) {
  $OpenCodeLog = Join-Path $env:USERPROFILE '.local\share\opencode\log\opencode.log'
}

# 桶顺序：us -> hk-a -> hk-b -> us（CFST_TUNNEL_HK=0 时跳过香港）
$BucketOrder = @('us')
if ($HkEnabled) { $BucketOrder += @('hk-a', 'hk-b') }

# 明确排除的桶（2026-12-16 新增）：免费额度按出口 IP 计，us 桶用完后要等到次日才刷新，
# 但每次额度错误都会白白拿它做一轮"探针 + 连接回收"——实测 19:03:52 就是这样（[ABORT] 切到
# us 失败），既浪费一次切换窗口，又多烧约 30 次 TLS 握手。把确认已耗尽的桶填进
# CFST_QUOTA_SKIP_BUCKETS（逗号分隔），轮换时直接跳过；额度刷新后把它删掉即可恢复。
$SkipBuckets = @()
if (-not [string]::IsNullOrWhiteSpace($env:CFST_QUOTA_SKIP_BUCKETS)) {
  $SkipBuckets = @($env:CFST_QUOTA_SKIP_BUCKETS -split ',' |
    ForEach-Object { $_.Trim().ToLower() } |
    Where-Object { $_ } |
    Where-Object { $BucketOrder -contains $_ })
}

# 每个桶的本地隧道口（必须与 Proxy-Shim.py 的 BUCKET_PORTS 一致）。
# 有了它，"这个桶到底通不通、出口是谁"就能直接问，不再靠心跳日志间接推断。
$BucketPorts = @{
  'us'   = Get-IntEnv 'CFST_TUNNEL_PORT' 10808
  'hk-a' = Get-IntEnv 'CFST_TUNNEL_PORT_HK_A' 10818
  'hk-b' = Get-IntEnv 'CFST_TUNNEL_PORT_HK_B' 10828
}

function Get-ActiveBucket {
  try {
    if (Test-Path $quotaFile) {
      $v = ([System.IO.File]::ReadAllText($quotaFile)).Trim().ToLower()
      if ($BucketOrder -contains $v) { return $v }
    }
  } catch { }
  return 'us'
}

function Set-ActiveBucket([string]$Bucket) {
  [System.IO.File]::WriteAllText($quotaFile, $Bucket, $utf8NoBom)
}

# 把 data\shim_recycle 的序号 +1，通知 shim 断开所有已建立连接（客户端会自动重连）。
# 为什么需要：shim 逐连接决定出口，切桶后老连接不会自己迁移——探针是新进程所以
# 看起来"切换成功"，而用户窗口的老连接还钉在旧出口上，继续复用同一个 429。
# 防抖：10 分钟内最多 3 次，避免真·日额度用完后无限重连。
function Invoke-ShimRecycle([string]$Reason) {
  if (-not $RecycleEnabled) {
    Write-Log '[RECYCLE] 已禁用（CFST_SHIM_RECYCLE=0），跳过回收'
    return $false
  }
  try {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hist = @()
    if (Test-Path $recycleHistFile) {
      $hist = @(([System.IO.File]::ReadAllText($recycleHistFile)) -split "`n" |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^\d+$' } |
        ForEach-Object { [long]$_ } |
        Where-Object { ($now - $_) -le 600 -and ($now - $_) -ge 0 })
    }
    if ($hist.Count -ge $RecycleMaxPer10Min) {
      Write-Log ("[RECYCLE] 10 分钟内已回收 {0} 次，跳过（{1}）" -f $hist.Count, $Reason)
      return $false
    }
    $seq = 0
    if (Test-Path $recycleFile) {
      $raw = ([System.IO.File]::ReadAllText($recycleFile)).Trim()
      if ($raw -match '^\d+$') { $seq = [int]$raw }
    }
    $seq++
    [System.IO.File]::WriteAllText($recycleFile, [string]$seq, $utf8NoBom)
    $hist += $now
    [System.IO.File]::WriteAllText($recycleHistFile, ($hist -join "`n"), $utf8NoBom)
    Write-Log ("[RECYCLE] 序号 -> {0}（{1}），shim 将在 5s 内断开已建立连接" -f $seq, $Reason)
    return $true
  } catch {
    Write-Log ("[WARN] 写回收序号失败：{0}" -f $_.Exception.Message)
    return $false
  }
}

# 取下一个可用桶：跳过本轮探针已失败的（$Skip）、以及 CFST_QUOTA_SKIP_BUCKETS 里确认耗尽的。
# 没有候选时返回 $null（调用方进长冷却等额度刷新）。
# 为什么需要跳过：失败后会回滚到 prev，若不跳过，下次又从上一次的位置算出同一个桶，
# 表现为「永远只试 hk-a」，hk-b 永远轮不到（2026-12-13 实测日志）。
# 2026-12-16 补一处：**绝不返回 $Current 自己**。其余桶都在失败表里时，回绕会算出当前桶，
# 于是打出 [TRIGGER] 额度耗尽：hk-a -> hk-a 并"切换"到同一个出口——既不会带来新额度，
# 又白做一轮回收（约 30 次握手）+ 一次探针，还把 lastSwitchAt 刷新了。
function Get-NextBucket([string]$Current, [hashtable]$Skip) {
  $idx = [Array]::IndexOf($BucketOrder, $Current)
  if ($idx -lt 0) { $idx = -1 }
  for ($i = 1; $i -le $BucketOrder.Count; $i++) {
    $cand = $BucketOrder[($idx + $i) % $BucketOrder.Count]
    if ($cand -eq $Current) { continue }
    if ($SkipBuckets -contains $cand) { continue }
    if (-not $Skip -or -not $Skip.ContainsKey($cand)) { return $cand }
  }
  return $null
}

# 冷却时长：本轮还有没试过的桶 -> 30s 短冷却尽快轮到它；全试过了 -> 600s 长冷却等额度刷新。
# 只统计"还能用"的桶（排除跳过名单），否则 us 被排除后会误以为还有候选、一直用 30s 短冷却空转。
function Get-AbortCooldown {
  $untried = @($BucketOrder | Where-Object { ($script:failedBuckets -eq $null) -or (-not $script:failedBuckets.ContainsKey($_)) }).Count
  $usable = @($BucketOrder | Where-Object { $SkipBuckets -notcontains $_ }).Count
  if ($untried -gt 1 -and $usable -gt 1) { return 30 }
  return $CooldownSec
}

function Test-TunnelInUse {
  # 只有明确 direct 才不动手。读不到按"在用"处理（宁可多试一次，也别让额度守护静默失效）。
  try {
    if (-not (Test-Path $modeFile)) { return $true }
    return (([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower() -ne 'direct')
  } catch { return $true }
}

# 以下三个函数取代了 2026-12-11 的 Test-HealthTracking 硬跳过：那个守卫在心跳因
# 切网抖动暂停时会把唯一的自救路径关掉（20:22 / 20:23 两次额度错误都只回收没切桶）。
# 现在的判据是"隧道口在不在监听 + 出口 IP 是谁 + 探针期间请求实际走了哪条路"。

# 该桶的本地隧道口在监听吗 —— 这是"能不能切过去"的硬判据（便宜且稳定）。
function Test-PortListening([int]$Port) {
  if (-not $Port) { return $false }
  try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) }
  catch { return $false }
}

# 该桶的出口 IP 是谁。直接 curl 走那个隧道口问 cloudflare，不依赖心跳、也不依赖
# opencode 额度。**两次各 10 秒**：一次抖动就否掉整个候选是错的——2026-12-13 20:41:59
# 就这么把当时其实可用的 hk-a 误判成"取不到出口 IP"而 [ABORT]。
# 取不到只降级成警告，真正的判定交给探针之后的 shim 日志归因。
function Get-BucketEgress([string]$Bucket) {
  $port = $BucketPorts[$Bucket]
  if (-not $port) { return '' }
  for ($try = 1; $try -le 2; $try++) {
    try {
      $txt = & curl.exe --proxy ('http://127.0.0.1:{0}' -f $port) --max-time 10 -s `
            https://www.cloudflare.com/cdn-cgi/trace 2>$null
      $line = @($txt | Where-Object { $_ -like 'ip=*' } | Select-Object -First 1)
      if ($line) { return (([string]$line) -replace '^ip=', '').Trim() }
    } catch { }
  }
  return ''
}

# 窗口内 opencode.ai 的连接实际走了哪条路（读 shim 日志，不猜）。
# 用于判断探针结果能不能归因到目标桶：闸门/熔断把连接推去直连时，
# 429 是直连出口的额度，不能算到目标桶头上。
function Get-ShimPathSince([datetime]$Since, [string]$Bucket) {
  $r = @{ tunnel = 0; direct = 0 }
  try {
    if (-not (Test-Path $shimLogFile)) { return $r }
    $lines = Get-Content $shimLogFile -Encoding UTF8 -Tail 400 -ErrorAction SilentlyContinue
    foreach ($l in $lines) {
      if ($l -notmatch 'opencode\.ai:443') { continue }
      $m = [regex]::Match($l, '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})')
      if (-not $m.Success) { continue }
      try { $ts = [datetime]::ParseExact($m.Groups[1].Value, 'yyyy-MM-dd HH:mm:ss', $null) }
      catch { continue }
      if ($ts -lt $Since) { continue }
      if ($l -notmatch ('bucket=' + [regex]::Escape($Bucket))) { continue }
      if ($l -match '\[proxy\]|\[direct->proxy\]') { $r.tunnel += 1 }
      elseif ($l -match '\[gate->direct\]|\[break->direct\]|\[direct\]|\[fallback->direct\]') { $r.direct += 1 }
    }
  } catch { }
  return $r
}

# 心跳是否正在「测这个桶」（只用来打警告，不再当跳过切换的理由）
function Test-HealthTracking([string]$Bucket) {
  try {
    if (-not (Test-Path $healthFile)) { return $false }
    $parts = ([System.IO.File]::ReadAllText($healthFile)).Trim() -split '\s+'
    if ($parts.Count -lt 6) { return $false }
    $epoch = [long]$parts[0]
    $state = $parts[4]
    $hbucket = $parts[5]
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $epoch) -gt 600) { return $false }
    return ($state -eq 'running' -and $hbucket -eq $Bucket)
  } catch { return $false }
}

# ---- 香港隧道：切换前确保实例在跑，并且跑的是最新配置 ----
function Ensure-HkTunnel([string]$Bucket) {
  $script = Join-Path $PSScriptRoot 'Start-TunnelHK.ps1'
  if (-not (Test-Path $script)) {
    Write-Log '[WARN] 找不到 Start-TunnelHK.ps1，无法启动香港隧道'
    return $false
  }
  # 已经在监听就别重启。重启会把会话全部推倒重来，紧跟其后的探针撞上冷启动的
  # 首字节超时 —— 2026-12-13 20:45:37 切到 hk-a 后日志连着三条
  # `[FIRSTBYTE] 隧道 5s 无响应 → 直连重试`，探针因此报"新桶仍然额度耗尽"，
  # 把好桶误判成死亡。换血后的新 IP 由 Keep-Mux-Alive 的漂移检测负责重启，
  # 不在这里顺手做。
  $port = $BucketPorts[$Bucket]
  if (Test-PortListening $port) {
    Write-Log ("[INFO] 桶 {0} 的隧道口 {1} 已在监听，不重启" -f $Bucket, $port)
    return $true
  }
  try {
    $p = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $script + '" -Restart') `
      -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(60000)) {
      try { $p.Kill() } catch { }
      Write-Log '[WARN] 香港隧道启动超时（60s）'
      return $false
    }
    return ($p.ExitCode -eq 0)
  } catch {
    Write-Log ("[WARN] 启动香港隧道失败：{0}" -f $_.Exception.Message)
    return $false
  }
}

# ---- 探针：一条真实的最小模型请求。走 shim，因此自然使用刚切过去的桶 ----
# 定位 opencode 启动器：npm 装的是 opencode.cmd / opencode.ps1 两个 shim，
# PATH 里没有 opencode.exe。允许 CFST_OPENCODE_EXE 显式覆盖。
function Resolve-OpenCodeLauncher {
  if ($env:CFST_OPENCODE_EXE -and (Test-Path $env:CFST_OPENCODE_EXE)) { return $env:CFST_OPENCODE_EXE }
  $g = Get-Command 'opencode' -ErrorAction SilentlyContinue
  if ($g -and $g.Source) {
    $base = $g.Source -replace '\.(ps1|cmd|bat|exe)$', ''
    foreach ($ext in @('.exe', '.cmd', '.bat', '.ps1')) {
      if (Test-Path ($base + $ext)) { return ($base + $ext) }
    }
  }
  $w = $null
  try { $w = (where.exe opencode.cmd 2>$null | Select-Object -First 1) } catch { }
  if ($w -and (Test-Path $w)) { return $w }
  return ''
}

function Invoke-QuotaProbe {
  $launcher = Resolve-OpenCodeLauncher
  if (-not $launcher) {
    return @{ Ok = $false; Reason = '找不到 opencode 启动器（可设 CFST_OPENCODE_EXE）' }
  }
  $tag = [guid]::NewGuid().ToString('N')
  $outFile = Join-Path ([System.IO.Path]::GetTempPath()) "cfst_quota_probe_$tag.out"
  $errFile = "$outFile.err"
  # 提示词只有一个词，参数里没有空格，避免 PS 5.1 的 ArgumentList 引号坑
  $probeArgs = "run --standalone -m $Model OK"
  $ext = [System.IO.Path]::GetExtension($launcher).ToLower()
  try {
    if ($ext -eq '.ps1') {
      $p = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList ("-NoProfile -ExecutionPolicy Bypass -File `"$launcher`" $probeArgs") `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    } else {
      $p = Start-Process -FilePath $launcher -ArgumentList $probeArgs `
        -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    }
    if (-not $p.WaitForExit($ProbeTimeout * 1000)) {
      try { $p.Kill() } catch { }
      return @{ Ok = $false; Reason = "探针超时 ${ProbeTimeout}s" }
    }
    # PS 5.1 下 Start-Process 启动 .cmd shim 时 ExitCode 常常取不到（实测为 $null），
    # 所以判据以**输出内容**为准：stdout 有模型回复且没有额度错误 = 成功。
    $stdout = ''
    $stderr = ''
    try { $stdout = (Get-Content $outFile -Raw -ErrorAction SilentlyContinue) } catch { }
    try { $stderr = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue) } catch { }
    $text = "$stdout $stderr"
    if ($text -match 'Free usage limit reached|AI\.Error\.QuotaExceeded') {
      return @{ Ok = $false; Reason = '新桶仍然报额度耗尽' }
    }
    $reply = ($stdout -replace '\s+', ' ').Trim()
    if ($reply.Length -eq 0) {
      $snip = ($text -replace '\s+', ' ').Trim()
      if ($snip.Length -gt 200) { $snip = $snip.Substring(0, 200) }
      return @{ Ok = $false; Reason = "无模型回复（exit=$($p.ExitCode)）：$snip" }
    }
    return @{ Ok = $true; Reason = '探针成功' }
  } catch {
    return @{ Ok = $false; Reason = $_.Exception.Message }
  } finally {
    Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
  }
}

# ---- 日志增量读取 ----
# 返回 @{ Matched=bool; Offset=int; Pending=string }
function Read-LogDelta {
  param([string]$Path, [long]$Offset, [string]$Pending)
  if (-not (Test-Path $Path)) { return @{ Matched = $false; Offset = 0; Pending = '' } }
  $len = (Get-Item $Path).Length
  if ($len -lt $Offset) {
    # 文件被轮转/截断：从头读，并丢弃半行
    $Offset = 0
    $Pending = ''
  }
  if ($len -eq $Offset) { return @{ Matched = $false; Offset = $Offset; Pending = $Pending } }

  $matched = $false
  $fs = $null
  try {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    [void]$fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ($len - $Offset)
    $read = $fs.Read($buf, 0, $buf.Length)
    if ($read -gt 0) {
      $text = $Pending + [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
      $lines = $text -split "`n"
      # 最后一段可能是不完整的行，留到下次
      $Pending = $lines[$lines.Count - 1]
      if ($lines.Count -gt 1) {
        $complete = ($lines[0..($lines.Count - 2)] -join "`n")
        if ($complete -match 'Free usage limit reached|AI\.Error\.QuotaExceeded') { $matched = $true }
      }
    }
    $Offset = $len
  } catch {
    # 读失败时不动 offset，下轮再试
  } finally {
    if ($fs) { try { $fs.Dispose() } catch { } }
  }
  return @{ Matched = $matched; Offset = $Offset; Pending = $Pending }
}

function Get-LogEnd([string]$Path) {
  if (Test-Path $Path) { return (Get-Item $Path).Length }
  return 0
}

# ---- 状态输出 ----
if ($Status) {
  Write-Host ''
  Write-Host ("日志     : {0}  exists={1}  size={2}" -f $OpenCodeLog, (Test-Path $OpenCodeLog), (Get-LogEnd $OpenCodeLog))
  $cur = Get-ActiveBucket
  Write-Host ("当前桶   : {0}  出口={1}  隧道口={2}" -f $cur, (Get-BucketEgress $cur), $BucketPorts[$cur])
  Write-Host ("桶顺序   : {0}" -f ($BucketOrder -join ' -> '))
  Write-Host ("跳过名单 : {0}" -f $(if ($SkipBuckets.Count) { $SkipBuckets -join ', ' } else { '(无，CFST_QUOTA_SKIP_BUCKETS 未配置)' }))
  Write-Host ("proxy模式: {0}" -f $(try { ([System.IO.File]::ReadAllText($modeFile)).Trim() } catch { '?' }))
  Write-Host ("回收序号 : {0}" -f $(if (Test-Path $recycleFile) { ([System.IO.File]::ReadAllText($recycleFile)).Trim() } else { '(未创建)' }))
  Write-Host ("探针模型 : {0}（超时 {1}s）" -f $Model, $ProbeTimeout)
  Write-Host ("间隔     : {0}s  香港隧道启用: {1}" -f $Interval, $HkEnabled)
  exit 0
}

# ---- 功能开关 ----
if ($env:CFST_QUOTA_WATCH -eq '0') {
  Write-Host '[OK] CFST_QUOTA_WATCH=0，额度守护未启用'
  exit 0
}

# ---- 单实例 ----
$mutex = New-Object System.Threading.Mutex($false, 'Local\CFST-QuotaWatch')
$hasHandle = $false
try {
  $hasHandle = $mutex.WaitOne(0, $false)
} catch [System.Threading.AbandonedMutexException] {
  $hasHandle = $true
}
if (-not $hasHandle) {
  Write-Log '[SKIP] 已有额度守护实例在运行'
  exit 0
}

# 启动时把偏移置到文件末尾：历史额度错误（可能是几天前的）不该立刻触发切换
$offset = Get-LogEnd $OpenCodeLog
$pending = ''
$lastSwitchAt = [datetime]::MinValue
$lastAbortAt = [datetime]::MinValue

# 本轮探针失败过的桶。切到别的桶成功、或有人手动改 quota_active 时清空，重新给每个桶机会。
$failedBuckets = @{}
$lastBucketObserved = Get-ActiveBucket
Write-Log ("[START] interval=${Interval}s model=$Model probe_timeout=${ProbeTimeout}s bucket=$(Get-ActiveBucket) skip=$(if ($SkipBuckets.Count) { $SkipBuckets -join ',' } else { '-' }) log=$OpenCodeLog offset=$offset")

try {
  while ($true) {
    $delta = Read-LogDelta -Path $OpenCodeLog -Offset $offset -Pending $pending
    $offset = $delta.Offset
    $pending = $delta.Pending

    # 外部（手动）改了 quota_active：当作一次新的尝试，清空本轮失败记录
    $observed = Get-ActiveBucket
    if ($observed -ne $lastBucketObserved) {
      $failedBuckets.Clear()
      $lastBucketObserved = $observed
    }

    if ($delta.Matched) {
      # 本轮的回收理由；分支里赋值，链尾统一执行一次（避免重复回收）
      $recycleReason = $null
      if (-not (Test-TunnelInUse)) {
        Write-Log '[SKIP] 检测到额度耗尽，但 proxy_mode=direct（热点直连，不走隧道），不切换'
        $recycleReason = '直连模式下的额度错误'
      } elseif (((Get-Date) - $lastAbortAt).TotalSeconds -lt (Get-AbortCooldown)) {
        Write-Log ("[SKIP] 检测到额度耗尽，但探针失败冷却中（剩余 {0}s）" -f [int]((Get-AbortCooldown) - ((Get-Date) - $lastAbortAt).TotalSeconds))
      } elseif (((Get-Date) - $lastSwitchAt).TotalSeconds -lt 60) {
        Write-Log '[SKIP] 刚切换过（60s 内），忽略重复的额度错误'
      } else {
        $prev = Get-ActiveBucket
        $next = Get-NextBucket $prev $failedBuckets

        # 2026-12-13：这里原来直接 [SKIP]（心跳暂停时不切桶），结果把唯一的自救路径
        # 关掉了——切网抖动让心跳停在 paused，之后每次额度错误都只回收不切桶。
        # 现在照切，只是把归因从"看心跳"改成"看出口 IP + 核对 shim 日志"。
        if (-not (Test-HealthTracking $prev)) {
          Write-Log ("[WARN] 心跳未在测当前桶 {0}（配置不是 CFST-AUTO-mux 或心跳暂停），仍继续切换；探针结果按 shim 日志归因" -f $prev)
        }

        if (-not $next) {
          # 没有可切的桶：要么都被 CFST_QUOTA_SKIP_BUCKETS 排除，要么本轮都探针失败。
          # 清空失败记录并进长冷却（额度可能按天刷新，过会儿从头再试）。
          # 这里**不再触发连接回收**（2026-12-16）：出口没发生任何变化，断开重连只是把约 30 次
          # TLS 握手再烧一遍——而"回收"的意义只在于让老连接离开旧出口。
          $skipped = @($BucketOrder | Where-Object { $SkipBuckets -contains $_ })
          $failed  = @($BucketOrder | Where-Object { $failedBuckets.ContainsKey($_) -and $SkipBuckets -notcontains $_ })
          $failedBuckets.Clear()
          $lastAbortAt = Get-Date
          Write-Log ("[ABORT] 没有可切的桶（跳过名单={0} 本轮失败={1} 当前={2}），清空失败记录，冷却 {3}s 后从头再试；出口未变，不做连接回收" -f `
            $(if ($skipped.Count) { $skipped -join ',' } else { '-' }), $(if ($failed.Count) { $failed -join ',' } else { '-' }), $prev, $CooldownSec)
          $recycleReason = $null
        } else {
          Write-Log ("[TRIGGER] 额度耗尽：{0} -> {1}，开始切换" -f $prev, $next)
          # 硬判据：目标桶的隧道口必须在监听。出口 IP 拿不到只降级为警告
          # （Get-BucketEgress 已重试 2 次），最终由探针之后的 shim 日志归因定生死。
          $nextPort = $BucketPorts[$next]
          if (-not (Test-PortListening $nextPort)) {
            $failedBuckets[$next] = Get-Date
            $lastAbortAt = Get-Date
            Write-Log ("[ABORT] 桶 {0} 的隧道口 {1} 没在监听，跳过这个候选，冷却 {2}s" -f $next, $nextPort, (Get-AbortCooldown))
            $recycleReason = "目标桶 $next 隧道口未监听"
          } else {
            $nextEgress = Get-BucketEgress $next
            if ($nextEgress) {
              Write-Log ("[EGRESS] 桶 {0} 出口 = {1}（隧道口 {2}）" -f $next, $nextEgress, $nextPort)
            } else {
              Write-Log ("[WARN] 桶 {0} 取不到出口 IP（隧道口 {1} 在监听），仍继续切换，靠 shim 日志归因" -f $next, $nextPort)
            }

            if ($next -ne 'us') {
              $tunnelOk = Ensure-HkTunnel $next
              if (-not $tunnelOk) { Write-Log ("[WARN] 香港隧道不可用，仍尝试 {0}（探针会自证）" -f $next) }
            }

            Set-ActiveBucket $next
            $lastBucketObserved = $next
            Write-Log ("[SWITCH] data\quota_active = {0}（等待 3s 让 shim/心跳跟上）" -f $next)
            Start-Sleep -Seconds 3

            $probeStarted = Get-Date
            $probe = Invoke-QuotaProbe
            # 探针自身会写日志（可能包含额度错误），统一跳到文件末尾，避免自我触发
            $offset = Get-LogEnd $OpenCodeLog
            $pending = ''
            # 归因核对：探针期间 opencode.ai 到底走没走目标桶的隧道
            $path = Get-ShimPathSince $probeStarted $next
            $attributed = ($path.tunnel -gt 0)
            Write-Log ("[PATH] 探针期间 bucket={0} 经隧道 {1} 条 / 走直连 {2} 条" -f $next, $path.tunnel, $path.direct)

            if ($probe.Ok) {
              $lastSwitchAt = Get-Date
              $failedBuckets.Clear()
              Write-Log ("[OK] 切到 {0} 成功（{1}，出口 {2}）" -f $next, $probe.Reason, (Get-BucketEgress $next))
              $recycleReason = "已切到 $next，断开旧连接让它生效"
            } elseif (-not $attributed) {
              # 探针失败但请求根本没走到目标桶（闸门推了直连 / 熔断中）：
              # 这个 429 是直连出口的，**不能判目标桶死亡**，否则好桶会被永久拉黑。
              Set-ActiveBucket $prev
              $lastBucketObserved = $prev
              $lastAbortAt = Get-Date
              Write-Log ("[WARN] 切到 {0} 失败但不可归因（探针没走成隧道），不拉黑该桶，回滚到 {1}，冷却 {2}s" -f $next, $prev, (Get-AbortCooldown))
              $recycleReason = "不可归因的额度错误，回滚到 $prev"
            } else {
              # 回滚到上一个桶（探针失败也可能是网络抖动），同时把失败桶记进本轮黑名单，
              # 下一次轮换才会跳过它去试下一个候选（hk-a 废 -> hk-b），不再原地重试同一个。
              Set-ActiveBucket $prev
              $lastBucketObserved = $prev
              $failedBuckets[$next] = Get-Date
              $lastAbortAt = Get-Date
              Write-Log ("[ABORT] 切到 {0} 失败（{1}），已回滚到 {2}，冷却 {3}s" -f $next, $probe.Reason, $prev, (Get-AbortCooldown))
              $recycleReason = "切桶失败已回滚到 $prev，换个出口重连"
            }
          }
        }
      }

      if ($recycleReason) { Invoke-ShimRecycle $recycleReason | Out-Null }
    }

    if ($Once) { break }
    Start-Sleep -Seconds $Interval
  }
} finally {
  if ($hasHandle) {
    try { $mutex.ReleaseMutex() } catch { }
  }
  $mutex.Dispose()
  Write-Log '[STOP] 额度守护退出'
}
exit 0
