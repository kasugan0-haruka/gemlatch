Option Explicit
Dim fso, shell, repoDir, psExe, scriptPath, wsArg, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
repoDir = fso.GetParentFolderName(WScript.ScriptFullName)
psExe = "powershell.exe"
scriptPath = repoDir & "\scripts\start.ps1"

If WScript.Arguments.Count > 0 Then
    wsArg = WScript.Arguments(0)
ElseIf fso.FileExists(repoDir & "\.runtime\last-workspace.txt") Then
    wsArg = Trim(Replace(Replace(fso.OpenTextFile(repoDir & "\.runtime\last-workspace.txt", 1).ReadAll(), vbCr, ""), vbLf, ""))
Else
    MsgBox "请先传入目标工作区目录，或执行 scripts\start.ps1 -Workspace <目录>", vbExclamation, "GemLatch"
    WScript.Quit 1
End If

cmd = psExe & " -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & scriptPath & """ -Workspace """ & wsArg & """ -EnableDelegate -RedactUrl"
shell.Run cmd, 0, False
