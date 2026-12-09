@echo off
setlocal
set "REPO_DIR=%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ^
  "$ErrorActionPreference = 'Stop'; " ^
  "$cfgPath = Join-Path '%REPO_DIR%' '.runtime\remote-cdp.json'; " ^
  "if (-not (Test-Path -LiteralPath $cfgPath)) { throw ('Missing ' + $cfgPath) }; " ^
  "$cfg = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json; " ^
  "$lPort = if ($cfg.localVncPort) { [int]$cfg.localVncPort } else { 16080 }; " ^
  "$rPort = if ($cfg.remoteVncPort) { [int]$cfg.remoteVncPort } else { 6080 }; " ^
  "$ok = $false; " ^
  "try { $c = [Net.Sockets.TcpClient]::new(); $ar = $c.BeginConnect('127.0.0.1', $lPort, $null, $null); if ($ar.AsyncWaitHandle.WaitOne(300)) { $c.EndConnect($ar); $ok = $true }; $c.Close() } catch {}; " ^
  "if (-not $ok) { " ^
  "  $sshArgs = @(); " ^
  "  if ($cfg.sshConfig) { $sshArgs += @('-F', [string]$cfg.sshConfig) }; " ^
  "  $sshArgs += @('-o', 'ClearAllForwardings=no', '-N', '-o', 'BatchMode=yes', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3', '-L', ('127.0.0.1:{0}:127.0.0.1:{1}' -f $lPort, $rPort), [string]$cfg.sshHost); " ^
  "  Start-Process -FilePath 'ssh.exe' -WindowStyle Hidden -ArgumentList $sshArgs; " ^
  "  for ($i = 0; $i -lt 25; $i++) { Start-Sleep -Milliseconds 200; try { $c = [Net.Sockets.TcpClient]::new(); $ar = $c.BeginConnect('127.0.0.1', $lPort, $null, $null); if ($ar.AsyncWaitHandle.WaitOne(200)) { $c.EndConnect($ar); $c.Close(); $ok = $true; break }; $c.Close() } catch {} } " ^
  "}; " ^
  "if (-not $ok) { throw ('Failed to open SSH tunnel on 127.0.0.1:' + $lPort) }; " ^
  "Start-Process ('http://127.0.0.1:{0}/vnc.html?autoconnect=true&resize=scale' -f $lPort)"
if errorlevel 1 pause
