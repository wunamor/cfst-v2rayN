' CFST quota watcher launcher (silent, no window).
' Watches the opencode log for "Free usage limit reached" and switches the egress
' bucket (data\quota_active) to the next source IP, then proves it with one probe.
' Single instance is enforced by a mutex inside scripts\Watch-Quota.ps1.
' No hardcoded absolute path here: the folder is resolved from this script's own location.
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = fso.BuildPath(root, "scripts\Watch-Quota.ps1")
shell.CurrentDirectory = root
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
