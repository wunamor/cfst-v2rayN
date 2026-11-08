param([switch]$RunOnFirst)   # 注册后立刻跑一次（无漂移会静默退出）

# ============================================================================
# 一次性注册提权任务 CFST-Reload-Core
# ============================================================================
# 为什么需要它：v2rayN 由计划任务 v2rayNAutoRun_* 以 RunLevel=Highest 拉起，
# 内核 xray.exe 继承提权；普通权限的 Stop-Process 会被"拒绝访问"。而 v2rayN
# 对 ConfigType=Custom 的订阅更新**不会重载内核**（见 README「订阅更新了但内核
# 没换 IP」），必须重启 v2rayN 才能让新一批 IP 真正生效。
#
# 任务用 RunLevel=Highest + LogonType=Interactive + wscript.exe 调 VBS：
# 提权、跑在用户会话里、无控制台窗口、无 UAC 弹窗。
# Keep-Mux-Alive.ps1 检测到配置漂移时用 schtasks /run 触发它。
#
# 用法（必须管理员，一次性）：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install-ReloadTask.ps1
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent

if (-not (New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Write-Host '[FAIL] 需要管理员权限：请以管理员身份打开 PowerShell 后重跑本脚本'
  exit 1
}

$vbs = Join-Path $ProjectRoot 'Reload-Core.vbs'
if (-not (Test-Path $vbs)) {
  Write-Host "[FAIL] 找不到 $vbs"
  exit 1
}

$action    = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbs + '"')
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'CFST-Reload-Core' -Action $action -Principal $principal -Settings $settings -Force | Out-Null

$t = Get-ScheduledTask -TaskName 'CFST-Reload-Core'
Write-Host ("[OK] 已注册 CFST-Reload-Core：state={0} runLevel={1} logonType={2}" -f $t.State, $t.Principal.RunLevel, $t.Principal.LogonType)
Write-Host ("[OK] 动作：{0} {1}" -f $t.Actions[0].Execute, $t.Actions[0].Arguments)

if ($RunOnFirst) {
  Write-Host '[RUN] 立即执行一次（无漂移会静默退出）...'
  schtasks /run /tn CFST-Reload-Core | Out-Null
  Start-Sleep -Seconds 20
  $log = Join-Path $ProjectRoot 'data\core_reload.log'
  if (Test-Path $log) { Get-Content $log -Tail 10 -Encoding UTF8 }
}
exit 0
