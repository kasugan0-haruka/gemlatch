<#
.SYNOPSIS
Single-turn dispatch helper for `gemlatch delegate` on Windows PowerShell 5.1+.
#>
[CmdletBinding()]
param(
    [string]$TaskFile = '',

    [string]$TaskText = '',

    [string]$TargetDir = (Get-Location).Path,

    [ValidateSet('new', 'continue')]
    [string]$Mode = 'new',

    [ValidateSet('', 'recon', 'build', 'test', 'review')]
    [string]$Template = '',

    [string[]]$Acceptance = @(),

    [string[]]$AcceptanceNote = @(),

    [string[]]$Attach = @(),

    [switch]$AttachAny,

    [string]$AcceptanceCwd = '',

    [int]$AcceptanceTimeoutSec = 180,

    [int]$MaxAcceptanceRetries = 3,

    [int]$MaxStdoutBytes = 3072,

    [string]$ReportPath = '',

    [switch]$CrossReview,

    [string]$ReviewModel = '',

    [int]$ReviewTimeoutSec = 300,

    [switch]$FailOnReviewBlocker,

    [string]$BatchFile = '',

    [switch]$StopOnError,

    [string]$Mention = $(if ($env:GEMLATCH_MENTION) { $env:GEMLATCH_MENTION } else { 'gemlatch' }),

    [string]$UiMode = $env:GEMLATCH_UI_MODE,

    [string]$WebModel = $env:GEMLATCH_WEB_MODEL,

    [string]$GemlatchBin = $env:GEMLATCH_BIN,

    [int]$TimeoutSec = 600,

    [int]$ApprovalTimeoutSec = 180,

    [int]$Port = 3006,

    [int]$CdpPort = 9222,

    [switch]$Force,

    [switch]$AllowCrossRoot,

    [switch]$AutoSwitchWorkspace,

    [switch]$AutoStartGateway,

    [switch]$CheckOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding = $utf8NoBom

function Write-ErrorJson([string]$ErrorCode, [string]$Message, [hashtable]$Extra = @{}, [int]$ExitCode = 1) {
    $payload = @{
        ok        = $false
        exit_code = $ExitCode
        error     = $ErrorCode
        message   = $Message
    }
    foreach ($k in $Extra.Keys) {
        $payload[$k] = $Extra[$k]
    }
    Write-Output ($payload | ConvertTo-Json -Compress -Depth 6)
}

function Resolve-GemlatchBinary([string]$Explicit) {
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (Test-Path -LiteralPath $Explicit) {
            return (Resolve-Path -LiteralPath $Explicit).Path
        }
        return $null
    }
    $fromPath = Get-Command gemlatch -ErrorAction SilentlyContinue
    if ($fromPath) {
        return $fromPath.Source
    }
    $portable = Join-Path $PSScriptRoot '..\gemlatch.exe'
    if (Test-Path -LiteralPath $portable) {
        return (Resolve-Path -LiteralPath $portable).Path
    }
    $fallback = Join-Path $PSScriptRoot '..\target\release\gemlatch.exe'
    if (Test-Path -LiteralPath $fallback) {
        return (Resolve-Path -LiteralPath $fallback).Path
    }
    return $null
}

$binPath = Resolve-GemlatchBinary $GemlatchBin
if (-not $binPath) {
    Write-ErrorJson 'gemlatch_not_found' 'Cannot locate gemlatch binary via -GemlatchBin, $env:GEMLATCH_BIN, PATH, ..\gemlatch.exe, or ..\target\release\gemlatch.exe.'
    exit 1
}
$repoRootDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$remoteCdpCfgPath = Join-Path $repoRootDir '.runtime\remote-cdp.json'
$remoteCdpCfg = $null
if (Test-Path -LiteralPath $remoteCdpCfgPath -PathType Leaf) {
    try { $remoteCdpCfg = [IO.File]::ReadAllText($remoteCdpCfgPath, $utf8NoBom) | ConvertFrom-Json } catch { $remoteCdpCfg = $null }
}

function Test-LocalTcpPort([int]$TargetPort, [int]$TimeoutMs = 300) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect('127.0.0.1', $TargetPort, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $client.EndConnect($ar)
            return $true
        }
        return $false
    } catch { return $false } finally { $client.Close() }
}

$isBatch = -not [string]::IsNullOrWhiteSpace($BatchFile)
$resolvedBatchFile = ''
$resolvedTaskFile = ''
$tempTaskFile = ''

if (-not $CheckOnly) {
    if ($isBatch) {
        if (-not (Test-Path -LiteralPath $BatchFile)) {
            Write-ErrorJson 'batch_file_missing' "Batch file not found: $BatchFile" @{} 1
            exit 1
        }
        $resolvedBatchFile = (Resolve-Path -LiteralPath $BatchFile).Path
    } else {
        if ([string]::IsNullOrWhiteSpace($TaskFile)) {
            if ([string]::IsNullOrWhiteSpace($TaskText)) {
                Write-ErrorJson 'missing_task_input' 'Provide -TaskFile, -TaskText, or -BatchFile.' @{} 1
                exit 1
            }
            $tempTaskFile = Join-Path ([System.IO.Path]::GetTempPath()) ("gemlatch-task-" + [System.Guid]::NewGuid().ToString('N') + ".md")
            [System.IO.File]::WriteAllText($tempTaskFile, $TaskText, $utf8NoBom)
            $resolvedTaskFile = $tempTaskFile
        } else {
            if (-not (Test-Path -LiteralPath $TaskFile)) {
                Write-ErrorJson 'task_file_missing' "Task file not found: $TaskFile" @{} 1
                exit 1
            }
            $resolvedTaskFile = (Resolve-Path -LiteralPath $TaskFile).Path
        }
    }
}

try {
if (-not (Test-Path -LiteralPath $TargetDir)) {
    Write-ErrorJson 'target_dir_missing' "Target directory not found: $TargetDir" @{} 1
    exit 1
}
$resolvedTargetDir = (Resolve-Path -LiteralPath $TargetDir).Path.TrimEnd('\', '/')

# Bypass system HTTP proxies for loopback /health check.
$healthUrl = "http://127.0.0.1:$Port/health"
$healthRaw = $null
try {
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        $healthRaw = & curl.exe --noproxy '*' -fsS --max-time 3 $healthUrl 2>$null
    } else {
        $healthRaw = (Invoke-WebRequest -UseBasicParsing -Proxy $null -Uri $healthUrl -TimeoutSec 3).Content
    }
} catch {
    $healthRaw = $null
}

if ([string]::IsNullOrWhiteSpace($healthRaw) -and $AutoStartGateway) {
    $startScript = Join-Path $repoRootDir 'scripts\start.ps1'
    if (Test-Path -LiteralPath $startScript -PathType Leaf) {
        try {
            $psArgs = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Workspace "{1}" -Port {2} -EnableDelegate -RedactUrl' -f $startScript, $resolvedTargetDir, $Port)
            $detachedOk = $false
            try {
                $shellApp = New-Object -ComObject Shell.Application
                $shellApp.ShellExecute('powershell.exe', $psArgs, $repoRootDir, 'open', 0)
                $detachedOk = $true
            } catch {
                try {
                    $wmi = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = ('powershell.exe ' + $psArgs); CurrentDirectory = $repoRootDir } -ErrorAction Stop
                    if ($wmi.ReturnValue -eq 0) { $detachedOk = $true }
                } catch { }
            }
            if (-not $detachedOk) {
                & $startScript -Workspace $resolvedTargetDir -Port $Port -EnableDelegate -RedactUrl *> $null
            } else {
                for ($w = 0; $w -lt 90; $w++) {
                    Start-Sleep -Milliseconds 500
                    try {
                        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
                            $probe = & curl.exe --noproxy '*' -fsS --max-time 2 $healthUrl 2>$null
                        } else {
                            $probe = (Invoke-WebRequest -UseBasicParsing -Proxy $null -Uri $healthUrl -TimeoutSec 2).Content
                        }
                        if (-not [string]::IsNullOrWhiteSpace($probe)) { $healthRaw = $probe; break }
                    } catch { }
                }
            }
        } catch {
            $healthRaw = $null
        }
    }
}

if ([string]::IsNullOrWhiteSpace($healthRaw)) {
    Write-ErrorJson 'gateway_unreachable' "Cannot reach gemlatch gateway at $healthUrl" @{} 10
    exit 10
}

try {
    $health = $healthRaw | ConvertFrom-Json
} catch {
    Write-ErrorJson 'gateway_invalid_health' "Invalid JSON returned from $healthUrl" @{} 10
    exit 10
}

if ($health.status -ne 'ok') {
    Write-ErrorJson 'gateway_unhealthy' "Gateway status is '$($health.status)'" @{} 10
    exit 10
}
if (-not $health.delegate) {
    Write-ErrorJson 'delegate_disabled' 'Gateway has delegate disabled; restart with --enable-delegate.' @{} 10
    exit 10
}

$unrestrictedFs = [bool]($health.PSObject.Properties['unrestricted_fs'] -and $health.unrestricted_fs)
$fsMode = if ($health.PSObject.Properties['fs_mode'] -and -not [string]::IsNullOrWhiteSpace([string]$health.fs_mode)) {
    [string]$health.fs_mode
} elseif ($unrestrictedFs) {
    'unrestricted'
} else {
    'sandbox'
}

$gatewayRoot = [string]$health.root
$needsWorkspaceSwitch = $false
$isSubdirOfRoot = $false
if (-not [string]::IsNullOrWhiteSpace($gatewayRoot)) {
    $resolvedRoot = $gatewayRoot
    if (Test-Path -LiteralPath $gatewayRoot) {
        $resolvedRoot = (Resolve-Path -LiteralPath $gatewayRoot).Path
    }
    $resolvedRootNorm = $resolvedRoot.TrimEnd('\', '/')
    $isSubdirOfRoot = $resolvedTargetDir.StartsWith("$resolvedRootNorm\", [System.StringComparison]::OrdinalIgnoreCase) -or
        $resolvedTargetDir.StartsWith("$resolvedRootNorm/", [System.StringComparison]::OrdinalIgnoreCase)
    $isInside = $resolvedTargetDir.Equals($resolvedRootNorm, [System.StringComparison]::OrdinalIgnoreCase) -or $isSubdirOfRoot

    if (-not $isInside -and -not $unrestrictedFs) {
        if ($AutoSwitchWorkspace) {
            $needsWorkspaceSwitch = $true
        } elseif (-not $AllowCrossRoot) {
            Write-ErrorJson 'outside_gateway_root' "TargetDir '$resolvedTargetDir' is outside gateway root '$resolvedRootNorm'. Pass -AutoSwitchWorkspace or -AllowCrossRoot to override." @{
                target_dir   = $resolvedTargetDir
                gateway_root = $resolvedRootNorm
                fs_mode      = $fsMode
            } 11
            exit 11
        }
    }
}

if ($CheckOnly) {
    $okPayload = @{
        ok              = $true
        binary          = $binPath
        gateway_root    = $gatewayRoot
        target_dir      = $resolvedTargetDir
        fs_mode         = $fsMode
        unrestricted_fs = $unrestrictedFs
        will_switch     = $needsWorkspaceSwitch
        is_batch        = $isBatch
        mode            = $Mode
        template        = $Template
        ui_mode         = $UiMode
        web_model       = $WebModel
    }
    Write-Output ($okPayload | ConvertTo-Json -Compress -Depth 4)
    exit 0
}

if ($isBatch) {
    $baseArgs = @(
        'delegate-batch',
        '--batch-file', $resolvedBatchFile,
        '--port', $Port.ToString(),
        '--cdp-port', $CdpPort.ToString(),
        '--max-stdout-bytes', $MaxStdoutBytes.ToString(),
        '--format', 'json'
    )
    if (-not [string]::IsNullOrWhiteSpace($Mention)) {
        $baseArgs += @('--mention', $Mention)
    }
    if (-not [string]::IsNullOrWhiteSpace($UiMode)) {
        $baseArgs += @('--ui-mode', $UiMode.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($WebModel)) {
        $baseArgs += @('--web-model', $WebModel.Trim())
    }
    if ($StopOnError) {
        $baseArgs += '--stop-on-error'
    }
    if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
        $baseArgs += @('--report-path', $ReportPath.Trim())
    }
} else {
    $baseArgs = @(
        'delegate',
        '--task-file', $resolvedTaskFile,
        '--port', $Port.ToString(),
        '--cdp-port', $CdpPort.ToString(),
        '--timeout-sec', $TimeoutSec.ToString(),
        '--approval-timeout-sec', $ApprovalTimeoutSec.ToString(),
        '--max-stdout-bytes', $MaxStdoutBytes.ToString(),
        '--format', 'json'
    )

    if ($Mode -eq 'continue') {
        $baseArgs += '--continue'
    } else {
        $baseArgs += '--new-chat'
        if (-not [string]::IsNullOrWhiteSpace($Mention)) {
            $baseArgs += @('--mention', $Mention)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($Template)) {
        $baseArgs += @('--template', $Template)
    }
    foreach ($cmd in $Acceptance) {
        if (-not [string]::IsNullOrWhiteSpace($cmd)) {
            $baseArgs += @('--acceptance', $cmd)
        }
    }
    foreach ($note in $AcceptanceNote) {
        if (-not [string]::IsNullOrWhiteSpace($note)) {
            $baseArgs += @('--acceptance-note', $note)
        }
    }
    foreach ($file in $Attach) {
        if (-not [string]::IsNullOrWhiteSpace($file)) {
            $baseArgs += @('--attach', $file)
        }
    }
    if ($AttachAny) {
        $baseArgs += '--attach-any'
    }
    $effectiveAcceptanceCwd = $AcceptanceCwd.Trim()
    if ([string]::IsNullOrWhiteSpace($effectiveAcceptanceCwd) -and $Acceptance.Count -gt 0 -and $isSubdirOfRoot) {
        $effectiveAcceptanceCwd = $resolvedTargetDir
    }
    if (-not [string]::IsNullOrWhiteSpace($effectiveAcceptanceCwd)) {
        $baseArgs += @('--acceptance-cwd', $effectiveAcceptanceCwd)
    }
    if ($Acceptance.Count -gt 0 -or $AcceptanceTimeoutSec -ne 180) {
        $baseArgs += @('--acceptance-timeout-sec', $AcceptanceTimeoutSec.ToString())
    }
    if ($Acceptance.Count -gt 0 -or $MaxAcceptanceRetries -ne 3) {
        $baseArgs += @('--max-acceptance-retries', $MaxAcceptanceRetries.ToString())
    }
    if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
        $baseArgs += @('--report-path', $ReportPath.Trim())
    }
    if ($CrossReview) {
        $baseArgs += '--cross-review'
    }
    if (-not [string]::IsNullOrWhiteSpace($ReviewModel)) {
        $baseArgs += @('--review-model', $ReviewModel.Trim())
    }
    if ($CrossReview -or $ReviewTimeoutSec -ne 300) {
        $baseArgs += @('--review-timeout-sec', $ReviewTimeoutSec.ToString())
    }
    if ($FailOnReviewBlocker) {
        $baseArgs += '--fail-on-review-blocker'
    }
    if (-not [string]::IsNullOrWhiteSpace($UiMode)) {
        $baseArgs += @('--ui-mode', $UiMode.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($WebModel)) {
        $baseArgs += @('--web-model', $WebModel.Trim())
    }
    if ($Force) {
        $baseArgs += '--force'
    }
    if ($needsWorkspaceSwitch) {
        $baseArgs += @('--workspace', $resolvedTargetDir)
    }
}

function Format-WindowsArg([string]$Arg) {
    if ($null -eq $Arg -or $Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes * 2)
                $backslashes = 0
            }
            [void]$sb.Append('\"')
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes)
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append('\', $backslashes * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-DelegateOnce([string[]]$CmdArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $binPath
    $psi.Arguments = (($CmdArgs | ForEach-Object { Format-WindowsArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    if ($null -ne $remoteCdpCfg -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshHost)) {
        if ([string]::IsNullOrWhiteSpace($env:GEMLATCH_REMOTE_ATTACH_SSH)) {
            $psi.EnvironmentVariables['GEMLATCH_REMOTE_ATTACH_SSH'] = [string]$remoteCdpCfg.sshHost
        }
        if ([string]::IsNullOrWhiteSpace($env:GEMLATCH_REMOTE_ATTACH_SSH_CONFIG) -and $remoteCdpCfg.PSObject.Properties['sshConfig'] -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshConfig)) {
            $psi.EnvironmentVariables['GEMLATCH_REMOTE_ATTACH_SSH_CONFIG'] = [string]$remoteCdpCfg.sshConfig
        }
        if ([string]::IsNullOrWhiteSpace($env:GEMLATCH_REMOTE_ATTACH_DIR) -and $remoteCdpCfg.PSObject.Properties['remoteAttachDir'] -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.remoteAttachDir)) {
            $psi.EnvironmentVariables['GEMLATCH_REMOTE_ATTACH_DIR'] = [string]$remoteCdpCfg.remoteAttachDir
        }
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $code = $proc.ExitCode
    $proc.Dispose()

    return @{
        Code   = $code
        Stdout = $stdout
        Stderr = $stderr
    }
}

if ($isBatch -and $needsWorkspaceSwitch) {
    $wsRes = Invoke-DelegateOnce @('workspace', 'set', $resolvedTargetDir, '--port', $Port.ToString())
    if ($wsRes.Code -ne 0) {
        $wsDetail = if (-not [string]::IsNullOrWhiteSpace($wsRes.Stderr)) { $wsRes.Stderr.Trim() } else { $wsRes.Stdout.Trim() }
        Write-ErrorJson 'workspace_switch_failed' "Failed to switch workspace to '$resolvedTargetDir': $wsDetail" @{
            target_dir = $resolvedTargetDir
        } 11
        exit 11
    }
}

if (-not (Test-LocalTcpPort $CdpPort 300) -and $null -ne $remoteCdpCfg -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshHost)) {
    $remotePort = if ($remoteCdpCfg.PSObject.Properties['remoteCdpPort'] -and $remoteCdpCfg.remoteCdpPort) { [int]$remoteCdpCfg.remoteCdpPort } else { 9222 }
    $sshArgs = @()
    if ($remoteCdpCfg.PSObject.Properties['sshConfig'] -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshConfig)) {
        $sshArgs += @('-F', ('"{0}"' -f [string]$remoteCdpCfg.sshConfig))
    }
    $sshArgs += @('-o', 'ClearAllForwardings=no', '-N', '-o', 'BatchMode=yes', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3', '-L', ("127.0.0.1:{0}:127.0.0.1:{1}" -f $CdpPort, $remotePort), [string]$remoteCdpCfg.sshHost)
    try {
        $sshCmdLine = 'ssh.exe ' + ($sshArgs -join ' ')
        $spawned = $false
        try {
            $wmi = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $sshCmdLine } -ErrorAction Stop
            if ($wmi.ReturnValue -eq 0) { $spawned = $true }
        } catch { }
        if (-not $spawned) {
            Start-Process -FilePath 'ssh.exe' -WindowStyle Hidden -ArgumentList $sshArgs | Out-Null
        }
        for ($i = 0; $i -lt 25; $i++) {
            Start-Sleep -Milliseconds 200
            if (Test-LocalTcpPort $CdpPort 250) { break }
        }
    } catch { }
}

$res = Invoke-DelegateOnce $baseArgs
# Retry once on new-chat cold-start input box timeout.
if (-not $isBatch -and ($res.Code -eq 1 -or $res.Code -eq 12) -and $Mode -eq 'new' -and $res.Stderr -match 'input box did not become ready within \d+s') {
    Start-Sleep -Seconds 2
    if (-not (Test-LocalTcpPort $CdpPort 300) -and $null -ne $remoteCdpCfg -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshHost)) {
    $remotePort = if ($remoteCdpCfg.PSObject.Properties['remoteCdpPort'] -and $remoteCdpCfg.remoteCdpPort) { [int]$remoteCdpCfg.remoteCdpPort } else { 9222 }
    $sshArgs = @()
    if ($remoteCdpCfg.PSObject.Properties['sshConfig'] -and -not [string]::IsNullOrWhiteSpace([string]$remoteCdpCfg.sshConfig)) {
        $sshArgs += @('-F', ('"{0}"' -f [string]$remoteCdpCfg.sshConfig))
    }
    $sshArgs += @('-o', 'ClearAllForwardings=no', '-N', '-o', 'BatchMode=yes', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30', '-o', 'ServerAliveCountMax=3', '-L', ("127.0.0.1:{0}:127.0.0.1:{1}" -f $CdpPort, $remotePort), [string]$remoteCdpCfg.sshHost)
    try {
        $sshCmdLine = 'ssh.exe ' + ($sshArgs -join ' ')
        $spawned = $false
        try {
            $wmi = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $sshCmdLine } -ErrorAction Stop
            if ($wmi.ReturnValue -eq 0) { $spawned = $true }
        } catch { }
        if (-not $spawned) {
            Start-Process -FilePath 'ssh.exe' -WindowStyle Hidden -ArgumentList $sshArgs | Out-Null
        }
        for ($i = 0; $i -lt 25; $i++) {
            Start-Sleep -Milliseconds 200
            if (Test-LocalTcpPort $CdpPort 250) { break }
        }
    } catch { }
}

$res = Invoke-DelegateOnce $baseArgs
}

if (-not [string]::IsNullOrWhiteSpace($res.Stderr)) {
    [Console]::Error.WriteLine($res.Stderr.TrimEnd())
}
if (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
    Write-Output $res.Stdout.TrimEnd()
}
exit $res.Code
} finally {
    if (-not [string]::IsNullOrWhiteSpace($tempTaskFile) -and (Test-Path -LiteralPath $tempTaskFile)) {
        Remove-Item -LiteralPath $tempTaskFile -Force -ErrorAction SilentlyContinue
    }
}