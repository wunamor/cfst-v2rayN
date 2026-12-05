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

function Get-NextBucket([string]$Current) {
  $idx = [Array]::IndexOf($BucketOrder, $Current)
  if ($idx -lt 0) { $idx = 0 }
  return $BucketOrder[($idx + 1) % $BucketOrder.Count]
}

function Test-TunnelInUse {
  # 只有明确 direct 才不动手。读不到按"在用"处理（宁可多试一次，也别让额度守护静默失效）。
  try {
    if (-not (Test-Path $modeFile)) { return $true }
    return (([System.IO.File]::ReadAllText($modeFile)).Trim().ToLower() -ne 'direct')
  } catch { return $true }
}

# ---- 香港隧道：切换前确保实例在跑，并且跑的是最新配置 ----
function Ensure-HkTunnel {
  $script = Join-Path $PSScriptRoot 'Start-TunnelHK.ps1'
  if (-not (Test-Path $script)) {
    Write-Log '[WARN] 找不到 Start-TunnelHK.ps1，无法启动香港隧道'
    return $false
  }
  try {
    # -Restart 保证换血后的新 IP 生效（切换本身就要付这 30 次握手，不算额外开销）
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
  Write-Host ("当前桶   : {0}" -f (Get-ActiveBucket))
  Write-Host ("桶顺序   : {0}" -f ($BucketOrder -join ' -> '))
  Write-Host ("proxy模式: {0}" -f $(try { ([System.IO.File]::ReadAllText($modeFile)).Trim() } catch { '?' }))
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
Write-Log ("[START] interval=${Interval}s model=$Model probe_timeout=${ProbeTimeout}s bucket=$(Get-ActiveBucket) log=$OpenCodeLog offset=$offset")

try {
  while ($true) {
    $delta = Read-LogDelta -Path $OpenCodeLog -Offset $offset -Pending $pending
    $offset = $delta.Offset
    $pending = $delta.Pending

    if ($delta.Matched) {
      if (-not (Test-TunnelInUse)) {
        Write-Log '[SKIP] 检测到额度耗尽，但 proxy_mode=direct（热点直连，不走隧道），不切换'
      } elseif (((Get-Date) - $lastAbortAt).TotalSeconds -lt $CooldownSec) {
        Write-Log ("[SKIP] 检测到额度耗尽，但探针失败冷却中（剩余 {0}s）" -f [int]($CooldownSec - ((Get-Date) - $lastAbortAt).TotalSeconds))
      } elseif (((Get-Date) - $lastSwitchAt).TotalSeconds -lt 60) {
        Write-Log '[SKIP] 刚切换过（60s 内），忽略重复的额度错误'
      } else {
        $prev = Get-ActiveBucket
        $next = Get-NextBucket $prev
        Write-Log ("[TRIGGER] 额度耗尽：{0} -> {1}，开始切换" -f $prev, $next)

        $tunnelOk = $true
        if ($next -ne 'us') {
          $tunnelOk = Ensure-HkTunnel
          if (-not $tunnelOk) { Write-Log ("[WARN] 香港隧道不可用，仍尝试 {0}（探针会自证）" -f $next) }
        }

        Set-ActiveBucket $next
        Write-Log ("[SWITCH] data\quota_active = {0}（等待 3s 让 shim/心跳跟上）" -f $next)
        Start-Sleep -Seconds 3

        $probe = Invoke-QuotaProbe
        # 探针自身会写日志（可能包含额度错误），统一跳到文件末尾，避免自我触发
        $offset = Get-LogEnd $OpenCodeLog
        $pending = ''

        if ($probe.Ok) {
          $lastSwitchAt = Get-Date
          Write-Log ("[OK] 切到 {0} 成功（{1}）" -f $next, $probe.Reason)
        } else {
          # 回滚：探针失败不一定是额度问题（网络抖动等），回到上一个桶更保守
          Set-ActiveBucket $prev
          $lastAbortAt = Get-Date
          Write-Log ("[ABORT] 切到 {0} 失败（{1}），已回滚到 {2}，冷却 {3}s" -f $next, $probe.Reason, $prev, $CooldownSec)
        }
      }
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
