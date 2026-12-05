' CFST Hong Kong quota-bucket tunnel launcher (silent, no window).
' Starts scripts\Start-TunnelHK.ps1, which runs a dedicated xray instance bound to
' data\xray_hk_config.json (mixed 10818 = hk-a / 10828 = hk-b). Kept separate from
' v2rayN so a subscription refresh in v2rayN can never disturb these two buckets.
' Double-launch is harmless: the script skips when both ports are already listening.
' No hardcoded absolute path here: the folder is resolved from this script's own location.
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = fso.BuildPath(root, "scripts\Start-TunnelHK.ps1")
shell.CurrentDirectory = root
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
