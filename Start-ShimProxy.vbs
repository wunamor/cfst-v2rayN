' CFST Proxy-Shim launcher (silent, no window).
' HTTPS_PROXY points permanently at this shim; the shim picks direct-vs-tunnel
' per connection by reading data\proxy_mode, so switching networks no longer
' requires changing environment variables or restarting opencode.
' Double-launch is harmless: binding the port is the single-instance guard,
' the second copy logs [SKIP] and exits.
' No hardcoded absolute path: the folder is resolved from this script's own location.
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
shim = fso.BuildPath(root, "scripts\Proxy-Shim.py")
shell.CurrentDirectory = root
shell.Run "python.exe -u """ & shim & """", 0, False
