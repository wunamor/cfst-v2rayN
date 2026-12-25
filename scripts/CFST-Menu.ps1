# ============================================================================
# CFST 交互式快捷菜单（由根目录 CFST-Menu.cmd 双击启动）
# ============================================================================
# 只负责收集用户选择并调用现有脚本（子进程执行，避免子脚本的 exit 结束菜单本身）；
# 不直接改 data\*、环境变量或进程，所有动作仍走 Watch-Quota / Set-OpencodeProxy。
# ============================================================================

$ErrorActionPreference = 'Continue'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

$script:ModeFile = Join-Path $ProjectRoot 'data\proxy_mode'
$script:ManualFile = Join-Path $ProjectRoot 'data\proxy_manual'
$script:QuotaActiveFile = Join-Path $ProjectRoot 'data\quota_active'
$script:ShimLogFile = Join-Path $ProjectRoot 'data\shim_proxy.log'
$script:WatchQuotaScript = Join-Path $ProjectRoot 'scripts\Watch-Quota.ps1'
$script:SetProxyScript = Join-Path $ProjectRoot 'scripts\Set-OpencodeProxy.ps1'

function Get-TrimmedFileText([string]$Path) {
  # 读取单行状态文件；缺失或读取失败返回空串，由调用方显示占位文本。
  try {
    if (Test-Path -LiteralPath $Path) {
      return ([System.IO.File]::ReadAllText($Path)).Trim()
    }
  } catch { }
  return ''
}

function Get-LockSummary([string]$Path) {
  # 把 data\proxy_manual 汇总成“无 / 永久 / 剩余 N 分钟 / 已过期”。
  if (-not (Test-Path -LiteralPath $Path)) { return '无' }
  $raw = Get-TrimmedFileText $Path
  $until = [long]0
  if ($raw -match '^\d+$') { [void][long]::TryParse($raw, [ref]$until) }
  # 0 或旧版空文件按 Set-OpencodeProxy 的约定视为永久锁。
  if ($until -le 0) { return '永久' }
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($until -le $now) { return '已过期（待清理）' }
  $leftMin = [int][Math]::Ceiling(($until - $now) / 60)
  return ("有效（剩余 {0} 分钟）" -f $leftMin)
}

function Get-CompactStatusLine {
  # 顶部单行实时状态：当前模式、手动锁状态、当前出口桶。
  $mode = Get-TrimmedFileText $script:ModeFile
  if (-not $mode) { $mode = '(未设置)' }
  $lock = Get-LockSummary $script:ManualFile
  $bucket = Get-TrimmedFileText $script:QuotaActiveFile
  if (-not $bucket) { $bucket = '(未设置)' }
  return ("状态: 模式={0} | 手动锁={1} | 出口桶={2}" -f $mode, $lock, $bucket)
}

function Show-MenuScreen {
  # 每轮刷新屏幕：顶部状态 + 编号菜单。
  try { Clear-Host } catch { }
  Write-Host (Get-CompactStatusLine) -ForegroundColor Cyan
  Write-Host '==========================================' -ForegroundColor DarkGray
  Write-Host '  CFST / OpenCode 快捷菜单'
  Write-Host '==========================================' -ForegroundColor DarkGray
  Write-Host '  [1] 切出口 -> aliyun'
  Write-Host '  [2] 切出口 -> hk-a'
  Write-Host '  [3] 切出口 -> hk-b'
  Write-Host '  [4] 切出口 -> us（需 v2rayN 选中 CFST-AUTO-mux）'
  Write-Host '  [5] 查看完整状态'
  Write-Host '  [6] 清空冷却台账'
  Write-Host '  [7] 临时锁定模式'
  Write-Host '  [8] 解除锁定并立即自动检测'
  Write-Host '  [9] 查看最近 15 条 data\shim_proxy.log'
  Write-Host '  [0] 退出'
  Write-Host ''
}

function Wait-MenuKey {
  # 等待任意键返回菜单；无交互控制台（重定向/ISE）时退回 Read-Host。
  Write-Host ''
  Write-Host -NoNewline '按任意键返回菜单...'
  try {
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
      [void](Read-Host)
    } else {
      [void][Console]::ReadKey($true)
    }
  } catch {
    try { [void](Read-Host) } catch { }
  }
  Write-Host ''
}

function Invoke-ChildScript {
  # 用独立 powershell.exe 调子脚本，避免子脚本的 exit 终止菜单进程。
  param([string]$ScriptPath, [string[]]$Arguments = @())
  if (-not (Test-Path -LiteralPath $ScriptPath)) {
    Write-Host ("[FAIL] 找不到脚本：{0}" -f $ScriptPath) -ForegroundColor Red
    return
  }
  $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + @($Arguments)
  & $psExe @argList
  $rc = $LASTEXITCODE
  if ($null -ne $rc -and $rc -ne 0) {
    Write-Host ("[FAIL] {0} 退出码 {1}" -f (Split-Path $ScriptPath -Leaf), [int]$rc) -ForegroundColor Red
  }
}

function Invoke-SwitchBucketAction([string]$Bucket) {
  # 切出口走 Watch-Quota 统一入口：会校验身份/端口/出口并强制回收 shim 连接。
  if ($Bucket -eq 'us') {
    Write-Host '[提示] us 需 v2rayN 当前选中 CFST-AUTO-mux，否则出口身份不明。' -ForegroundColor Yellow
  }
  Invoke-ChildScript $script:WatchQuotaScript @('-SwitchBucket', $Bucket)
}

function Invoke-FullStatusAction {
  # 依次查看额度守护全景与代理模式/网络判定现状。
  Invoke-ChildScript $script:WatchQuotaScript @('-Status')
  Write-Host ''
  Invoke-ChildScript $script:SetProxyScript @('-Action', 'Status')
}

function Invoke-ClearLedgerAction {
  # 默认清空全部台账；指定成员名时只清该成员。
  $raw = Read-Host '要清空的成员名（直接回车=all）'
  $member = if ([string]::IsNullOrWhiteSpace($raw)) { 'all' } else { $raw.Trim().ToLower() }
  if ($member -notmatch '^[a-z0-9_.-]+$') {
    Write-Host '[FAIL] 成员名格式无效（只允许字母/数字/._-）' -ForegroundColor Red
    return
  }
  Invoke-ChildScript $script:WatchQuotaScript @('-Clear', $member)
}

function Invoke-LockModeAction {
  # 输入模式与 TTL 后交给 Set-OpencodeProxy 写锁并同步 proxy_mode。
  $modeRaw = Read-Host '锁定模式 proxy|quota|direct（直接回车=quota）'
  $mode = if ([string]::IsNullOrWhiteSpace($modeRaw)) { 'quota' } else { $modeRaw.Trim().ToLower() }
  if (@('proxy', 'quota', 'direct') -notcontains $mode) {
    Write-Host ("[FAIL] 非法模式：{0}" -f $mode) -ForegroundColor Red
    return
  }
  $ttlRaw = Read-Host '锁定分钟数（直接回车=120；0=永久）'
  $ttlText = if ([string]::IsNullOrWhiteSpace($ttlRaw)) { '120' } else { $ttlRaw.Trim() }
  [int]$ttl = 0
  if (-not [int]::TryParse($ttlText, [ref]$ttl) -or $ttl -lt 0) {
    Write-Host ("[FAIL] 时长必须是非负整数分钟：{0}" -f $ttlText) -ForegroundColor Red
    return
  }
  Invoke-ChildScript $script:SetProxyScript @('-Action', 'Lock', '-Mode', $mode, '-TtlMinutes', [string]$ttl)
}

function Invoke-UnlockAction {
  # 解除手动锁并立即执行 AutoDetect。
  Invoke-ChildScript $script:SetProxyScript @('-Action', 'Unlock')
}

function Show-ShimLogTail {
  # 查看 shim 最近 15 条日志，足够判断当前连接走隧道还是直连。
  if (-not (Test-Path -LiteralPath $script:ShimLogFile)) {
    Write-Host ("[INFO] 日志不存在：{0}" -f $script:ShimLogFile)
    return
  }
  Write-Host '--- data\shim_proxy.log 最近 15 条 ---' -ForegroundColor DarkGray
  try {
    $lines = @(Get-Content -LiteralPath $script:ShimLogFile -Encoding UTF8 -Tail 15 -ErrorAction Stop)
    if ($lines.Count -eq 0) { Write-Host '(日志为空)' } else { $lines | ForEach-Object { Write-Host $_ } }
  } catch {
    Write-Host ("[FAIL] 读取日志失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
  }
}

try {
  while ($true) {
    Show-MenuScreen
    $choice = Read-Host '请输入编号'
    if ($null -eq $choice) { break }
    $choice = $choice.Trim()
    switch ($choice) {
      '0' { Write-Host '已退出。'; return }
      '1' { Invoke-SwitchBucketAction 'aliyun' }
      '2' { Invoke-SwitchBucketAction 'hk-a' }
      '3' { Invoke-SwitchBucketAction 'hk-b' }
      '4' { Invoke-SwitchBucketAction 'us' }
      '5' { Invoke-FullStatusAction }
      '6' { Invoke-ClearLedgerAction }
      '7' { Invoke-LockModeAction }
      '8' { Invoke-UnlockAction }
      '9' { Show-ShimLogTail }
      default { Write-Host ("[WARN] 无效编号：{0}" -f $choice) -ForegroundColor Yellow }
    }
    Wait-MenuKey
  }
} catch {
  Write-Host ("[FAIL] 菜单异常：{0}" -f $_.Exception.Message) -ForegroundColor Red
  exit 1
}
exit 0
