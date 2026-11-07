' CFST mux keep-alive daemon: keeps the 30 mux sessions of the CFST-AUTO-mux config alive,
' so every Cloudflare IP only performs ONE TLS handshake (the campus firewall counts handshakes).
' No hardcoded absolute path here: the folder is resolved from this script's own location.
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = fso.BuildPath(root, "scripts\Keep-Mux-Alive.ps1")
shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & ps1 & """", 0, False
