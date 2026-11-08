' Invoked by scheduled task CFST-Reload-Core (RunLevel=Highest) to reload the v2rayN core.
' Windowless: wscript.exe is a GUI-subsystem host, so no console window flashes.
Set fso = CreateObject("Scripting.FileSystemObject")
root = fso.GetParentFolderName(WScript.ScriptFullName)
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & root & "\scripts\Reload-Core.ps1""", 0, False
