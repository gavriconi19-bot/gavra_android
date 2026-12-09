' Pokrece .ps1 potpuno bez prozora (wscript je GUI subsystem, nema konzole).
' Upotreba: wscript.exe run_hidden.vbs "C:\put\do\skripte.ps1"
If WScript.Arguments.Count < 1 Then WScript.Quit 1
Dim shell, ps1, cmd
ps1 = WScript.Arguments(0)
Set shell = CreateObject("Wscript.Shell")
cmd = "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File """ & ps1 & """"
shell.Run cmd, 0, False
