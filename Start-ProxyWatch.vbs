' CFST opencode proxy watcher: switches the user-level HTTPS_PROXY on/off automatically
' when the network changes (campus SSID -> tunnel, anything else -> direct).
' No hardcoded absolute path here: the folder is resolved from this script's own location.
' ASCII only (wscript reads ANSI).
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = fso.BuildPath(root, "scripts\Watch-OpencodeProxy.ps1")
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
