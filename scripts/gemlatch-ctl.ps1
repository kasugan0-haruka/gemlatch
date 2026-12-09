#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position=0)]
    [ValidateSet('status', 'switch', 'ensure-cdp', 'dashboard')][string]$Command,
    [string]$Workspace,
    [ValidateRange(1,65535)][int]$Port = 3006,
    [ValidateRange(1,65535)][int]$CdpPort = 9222,
    [string]$OutputPath,
    [ValidateSet('auto','http2','quic')][string]$TunnelProtocol = 'auto',
    [switch]$AllowPartialPrecheck,
    [string]$PublicHostname,
    [string]$TunnelTokenFile,
    [switch]$QuickTunnel
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$installation = Split-Path -Parent $PSScriptRoot
$defaultTools = 'workspace_snapshot','code_outline','code_search','batch_read','git_diff','safe_patch','scoped_exec','rollback_last'

function Test-LocalPort([int]$TargetPort, [int]$TimeoutMs = 300) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect('127.0.0.1', $TargetPort, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $client.EndConnect($ar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Get-RemoteCdpConfig {
    $cfgFile = Join-Path $installation '.runtime\remote-cdp.json'
    if (-not [IO.File]::Exists($cfgFile)) { return $null }
    try {
        return ([IO.File]::ReadAllText($cfgFile, [Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Ensure-CdpTunnel([int]$TargetCdpPort) {
    if (Test-LocalPort $TargetCdpPort 300) {
        return "Ready on 127.0.0.1:$TargetCdpPort"
    }
    $cfg = Get-RemoteCdpConfig
    if ($null -eq $cfg -or [string]::IsNullOrWhiteSpace([string]$cfg.sshHost)) {
        throw "127.0.0.1:$TargetCdpPort is offline and .runtime\remote-cdp.json is not configured."
    }
    $remotePort = if ($cfg.PSObject.Properties['remoteCdpPort'] -and $cfg.remoteCdpPort) { [int]$cfg.remoteCdpPort } else { 9222 }
    $sshArgs = @()
    if ($cfg.PSObject.Properties['sshConfig'] -and -not [string]::IsNullOrWhiteSpace([string]$cfg.sshConfig)) {
        $sshArgs += @('-F', ('"{0}"' -f [string]$cfg.sshConfig))
    }
    $sshArgs += @(
        '-o', 'ClearAllForwardings=no',
        '-N',
        '-o', 'BatchMode=yes',
        '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3',
        '-L', ("127.0.0.1:{0}:127.0.0.1:{1}" -f $TargetCdpPort, $remotePort),
        [string]$cfg.sshHost
    )
    $cmdLine = 'ssh.exe ' + ($sshArgs -join ' ')
    $spawned = $false
    try {
        $wmi = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine } -ErrorAction Stop
        if ($wmi.ReturnValue -eq 0) { $spawned = $true }
    } catch { }
    if (-not $spawned) {
        Start-Process -FilePath 'ssh.exe' -WindowStyle Hidden -ArgumentList $sshArgs | Out-Null
    }
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 200
        if (Test-LocalPort $TargetCdpPort 250) {
            return "Tunnel established (127.0.0.1:$TargetCdpPort -> $($cfg.sshHost):127.0.0.1:$remotePort)"
        }
    }
    throw "Timed out establishing SSH CDP tunnel to $($cfg.sshHost):$remotePort on 127.0.0.1:$TargetCdpPort."
}

function Get-OptionPath([string]$Line, [string]$Name) {
    $match = [regex]::Match($Line, ('(?:^|\s)--' + $Name + '(?:=|\s+)(?:"([^"]+)"|(\S+))'))
    if ($match.Success) { return ($match.Groups[1].Value + $match.Groups[2].Value) }
}

function Resolve-GatewayBinary {
    $release = Join-Path $installation 'target\release\gemlatch.exe'
    if ([IO.File]::Exists($release)) { return $release }
    $portable = Join-Path $installation 'gemlatch.exe'
    if ([IO.File]::Exists($portable)) { return $portable }
    return $release
}

function Get-Gateway {
    $listener = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object {
        $_.LocalPort -eq $Port -and $_.LocalAddress -eq '127.0.0.1'
    } | Select-Object -First 1
    $gateway = [ordered]@{ State='Stopped'; Executable=''; Workspace=''; KeyFile=''; Allowlist='' }
    if ($listener) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($listener.OwningProcess)"
        if ($process -and $process.Name -ieq 'gemlatch.exe') {
            $gateway.State = "Running (PID $($process.ProcessId))"
            $gateway.Executable = $process.ExecutablePath
            $gateway.Workspace = Get-OptionPath $process.CommandLine 'root'
            $gateway.KeyFile = Get-OptionPath $process.CommandLine 'key-file'
            $gateway.Allowlist = Get-OptionPath $process.CommandLine 'allowlist'
            if (!$gateway.Allowlist -and $gateway.Executable) {
                $gateway.Allowlist = Join-Path (Split-Path -Parent $gateway.Executable) 'allowlist.toml'
            }
        } else {
            $gateway.State = "Other listener (PID $($listener.OwningProcess))"
        }
    }
    [pscustomobject]$gateway
}

function Get-HealthInfo {
    try {
        return (Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 3 -Proxy $null -MaximumRedirection 0)
    } catch {
        return $null
    }
}

function Format-HealthSummary($HealthObj) {
    if ($null -eq $HealthObj) { return 'Health request failed' }
    $expected = 8 + $(if ($HealthObj.PSObject.Properties['shell_exec'] -and $HealthObj.shell_exec) { 1 } else { 0 }) +
        $(if ($HealthObj.PSObject.Properties['delegate'] -and $HealthObj.delegate) { 2 } else { 0 }) +
        $(if ($HealthObj.PSObject.Properties['read_image'] -and $HealthObj.read_image) { 1 } else { 0 })
    if ($HealthObj.status -eq 'ok' -and $HealthObj.tools -eq $expected) {
        $del = if ($HealthObj.PSObject.Properties['delegate'] -and $HealthObj.delegate) { 'delegate=on' } else { 'delegate=off' }
        $fs = if ($HealthObj.PSObject.Properties['fs_mode'] -and $HealthObj.fs_mode) { "fs=$($HealthObj.fs_mode)" } else { 'fs=sandbox' }
        return "Ready ($($HealthObj.tools) tools, $del, $fs)"
    }
    return 'Unexpected health response'
}

function Get-CheckerRows([string]$Allowlist) {
    $programs = @{}
    $configured = $Allowlist -and [IO.Path]::IsPathRooted($Allowlist) -and [IO.File]::Exists($Allowlist)
    if ($configured) {
        $inPreset = $false
        foreach ($line in [IO.File]::ReadLines($Allowlist)) {
            if ($line -match '^\s*\[') { $inPreset = $line -match '^\s*\[presets\.' }
            if ($inPreset -and $line -cmatch '^\s*program\s*=\s*("([^"\\]|\\.)*"|''[^'']*'')\s*(?:#.*)?$') {
                $literal = $Matches[1]
                $program = if ($literal.StartsWith('"')) { ConvertFrom-Json $literal } else { $literal.Trim("'") }
                $programs[[IO.Path]::GetFileNameWithoutExtension($program)] = $program
            }
        }
    }
    $paths = @([Environment]::GetEnvironmentVariable('Path','Machine'),
        [Environment]::GetEnvironmentVariable('Path','User'), $env:Path)
    $dirs = @(($paths -join ';') -split ';' | Where-Object { $_ } |
        ForEach-Object { [Environment]::ExpandEnvironmentVariables($_.Trim('"')) } |
        Where-Object { [IO.Path]::IsPathRooted($_) } | Select-Object -Unique)
    foreach ($name in 'cargo','git','ruff','pytest','node','tsc','go') {
        $program = $programs[$name]
        $exe = $null
        $arguments = if ($name -eq 'go') { 'version' } else { '--version' }
        $result = if ($configured) { 'Not configured' } else { 'Allowlist unavailable' }
        if ($program) {
            $result = 'Missing executable'
            if ([IO.Path]::IsPathRooted($program)) {
                if ([IO.File]::Exists($program)) { $exe = $program }
            } else {
                foreach ($dir in $dirs) {
                    $candidate = Join-Path $dir "$name.exe"
                    if ([IO.File]::Exists($candidate)) { $exe = $candidate; break }
                    if ($name -eq 'tsc' -and [IO.File]::Exists((Join-Path $dir 'tsc.cmd'))) {
                        $cli = Join-Path $dir 'node_modules\typescript\bin\tsc'
                        if ([IO.File]::Exists($cli)) {
                            $exe = $dirs | ForEach-Object { Join-Path $_ 'node.exe' } |
                                Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
                            $arguments = '"{0}" --version' -f $cli
                        }
                        break
                    }
                }
            }
        }
        if ($exe) {
            $info = New-Object Diagnostics.ProcessStartInfo($exe, $arguments)
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.WorkingDirectory = $PSScriptRoot
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $info.EnvironmentVariables['Path'] = $dirs -join ';'
            foreach ($key in 'CARGO_HOME','RUSTUP_HOME') {
                $value = [Environment]::GetEnvironmentVariable($key,'User')
                if ($value) { $info.EnvironmentVariables[$key] = $value }
            }
            $probe = New-Object Diagnostics.Process
            try {
                $probe.StartInfo = $info
                [void]$probe.Start()
                $stdout = $probe.StandardOutput.ReadToEndAsync()
                $stderr = $probe.StandardError.ReadToEndAsync()
                $probe.WaitForExit()
                [void]$stdout.GetAwaiter().GetResult()
                [void]$stderr.GetAwaiter().GetResult()
                $result = if ($probe.ExitCode -eq 0) { 'Ready' } else { "Exit $($probe.ExitCode)" }
            } catch { $result = 'Could not execute' }
            finally { $probe.Dispose() }
        }
        [pscustomobject]@{ Checker=$name; Result=$result }
    }
}

function Get-LocalStatus {
    $gateway = Get-Gateway
    $runtime = Join-Path $installation '.runtime'
    $allowlist = Join-Path $installation 'allowlist.toml'
    $keyFile = Join-Path $runtime 'secret.key'
    $health = 'Offline'
    $healthObj = $null
    if ($gateway.Executable) {
        $keyFile = $gateway.KeyFile
        if ($keyFile -and [IO.Path]::IsPathRooted($keyFile)) { $runtime = Split-Path -Parent $keyFile }
        $repoAllow = Join-Path $installation 'allowlist.toml'
        $allowlist = if ([IO.File]::Exists($repoAllow)) { $repoAllow } else { $gateway.Allowlist }
        $healthObj = Get-HealthInfo
        $health = Format-HealthSummary $healthObj
    }
    $tunnels = @(Get-Process -Name cloudflared,ngrok -ErrorAction SilentlyContinue)
    $tunnel = if ($tunnels.Count) { "$($tunnels.Count) running (association unverified)" } else { 'Stopped' }
    $hostname = 'Unknown'
    $endpoint = 'Not configured'
    $keyState = 'Not configured'
    $tokenState = 'Not configured'
    $key = $null
    if ($keyFile -and [IO.File]::Exists($keyFile)) {
        $key = [IO.File]::ReadAllText($keyFile).TrimEnd([char[]](13,10))
        $keyState = if ($key -cmatch '\A[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\z') {
            "Configured ($($key.Length) characters)"
        } else { "Invalid ($($key.Length) characters)" }
    }
    if ($runtime) {
        $stateFile = Join-Path $runtime 'processes.json'
        if ([IO.File]::Exists($stateFile)) {
            $record = ([IO.File]::ReadAllText($stateFile) | ConvertFrom-Json).Tunnel
            if ($record) {
                $owned = $tunnels | Where-Object { $_.Id -eq $record.Id -and $_.Path -ieq $record.Executable -and
                    $_.StartTime.ToUniversalTime().Ticks -eq [long]$record.StartTimeUtcTicks }
                $tunnel = if ($owned) { "Running (PID $($owned.Id))" } else { 'Managed process stopped' }
            }
        }
        $dns = '(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
        $urlFile = Join-Path $runtime 'current-mcp-url.txt'
        $hostFile = Join-Path $runtime 'public-hostname.txt'
        if ([IO.File]::Exists($urlFile)) {
            $url = [IO.File]::ReadAllText($urlFile).Trim()
            $parsed = [regex]::Match($url, "\Ahttps://(?<domain>$dns)/mcp/(?<key>[A-Za-z0-9_-]{43})\z", 'IgnoreCase')
            $endpoint = 'Invalid saved endpoint'
            if ($parsed.Success) {
                $hostname = $parsed.Groups['domain'].Value
                $endpoint = if ($key -ceq $parsed.Groups['key'].Value) { 'Configured (key matches)' } else { 'Saved key mismatch' }
            }
        } elseif ([IO.File]::Exists($hostFile) -and [IO.File]::ReadAllText($hostFile).Trim() -match "\A(?:https://)?($dns)/?\z") {
            $hostname = "$($Matches[1]) (configured)"
        }
        $tokenFile = Join-Path $runtime 'tunnel.token'
        if ([IO.File]::Exists($tokenFile)) { $tokenState = "Present ($((Get-Item -LiteralPath $tokenFile).Length) bytes)" }
    }
    $mounted = if ($healthObj -and $healthObj.PSObject.Properties['root'] -and $healthObj.root) {
        [string]$healthObj.root
    } elseif ($gateway.Workspace) {
        $gateway.Workspace
    } else {
        'Unknown'
    }
    $cdpCfg = Get-RemoteCdpConfig
    $cdpListening = Test-LocalPort $CdpPort 250
    $cdpState = if ($cdpListening -and $cdpCfg) {
        "Listening on 127.0.0.1:$CdpPort (remote=$($cdpCfg.sshHost))"
    } elseif ($cdpListening) {
        "Listening on 127.0.0.1:$CdpPort (local)"
    } elseif ($cdpCfg) {
        "Idle (auto-tunnel configured -> $($cdpCfg.sshHost):$($cdpCfg.remoteCdpPort))"
    } else {
        "Offline on 127.0.0.1:$CdpPort"
    }
    [pscustomobject]@{
        Service = [pscustomobject][ordered]@{
            Listener="127.0.0.1:$Port"; Gateway=$gateway.State; Health=$health; Tunnel=$tunnel; Workspace=$mounted
            PublicHostname=$hostname; PathKey=$keyState; SavedEndpoint=$endpoint; TokenFile=$tokenState; CdpEndpoint=$cdpState
        }
        Checkers = @(Get-CheckerRows $allowlist)
    }
}

if ($Command -eq 'ensure-cdp') {
    Ensure-CdpTunnel $CdpPort
    return
}

if ($Command -eq 'switch') {
    if (!$Workspace -or !(Test-Path -LiteralPath $Workspace -PathType Container)) { throw 'Specify an existing -Workspace directory.' }
    $target = (Resolve-Path -LiteralPath $Workspace).ProviderPath
    if (!$PSCmdlet.ShouldProcess($target, "Switch gateway on 127.0.0.1:$Port and verify workspace_snapshot")) { return }
    $expectedExe = Resolve-GatewayBinary
    $before = Get-Gateway
    if ($before.State -ne 'Stopped' -and $before.Executable -ine $expectedExe) {
        throw "Port $Port belongs to another installation or application."
    }
    $hotSwitched = $false
    if ($before.State -like 'Running*' -and (Format-HealthSummary (Get-HealthInfo)) -like 'Ready*') {
        & $expectedExe workspace set $target --port $Port | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $runtime = Join-Path $installation '.runtime'
            if (Test-Path -LiteralPath $runtime -PathType Container) {
                [IO.File]::WriteAllText((Join-Path $runtime 'last-workspace.txt'), "$target`r`n", (New-Object Text.UTF8Encoding($false)))
            }
            $hotSwitched = $true
        }
    }
    if (-not $hotSwitched) {
        & (Join-Path $PSScriptRoot 'start.ps1') -Workspace $target -Port $Port -EnableDelegate -RedactUrl -TunnelProtocol $TunnelProtocol -AllowPartialPrecheck:$AllowPartialPrecheck -PublicHostname $PublicHostname -TunnelTokenFile $TunnelTokenFile -QuickTunnel:$QuickTunnel
    }
    $active = Get-Gateway
    $healthNow = Get-HealthInfo
    $activeRoot = if ($healthNow -and $healthNow.PSObject.Properties['root'] -and $healthNow.root) {
        (Resolve-Path -LiteralPath ([string]$healthNow.root)).ProviderPath
    } else {
        $active.Workspace
    }
    if ($active.Executable -ine $expectedExe -or $activeRoot -ine $target -or (Format-HealthSummary $healthNow) -notlike 'Ready*') {
        throw 'Gateway listener, mounted root or health verification failed.'
    }
    $key = [IO.File]::ReadAllText($active.KeyFile).Trim()
    if ($key -cnotmatch '\A[A-Za-z0-9_-]{43}\z') { throw 'Invalid gateway key configuration.' }
    $body = '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"workspace_snapshot","arguments":{"depth":0,"max_entries":1}}}'
    try {
        $headers = @{ Accept='application/json, text/event-stream'; 'MCP-Protocol-Version'='2025-11-25' }
        $reply = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/mcp/$key" -Method Post -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 22 -Proxy $null -MaximumRedirection 0 -Verbose:$false -Debug:$false
        if ($reply.id -ne 1 -or ($reply.result.PSObject.Properties['isError'] -and $reply.result.isError) -or
            $reply.result.content[0].text -notmatch '\[WORKSPACE TREE\]' -or $reply.result.content[0].text -notmatch '\[WORKSPACE LEDGER\]') {
            throw 'Unexpected snapshot result'
        }
    } catch { throw 'Authenticated local workspace_snapshot verification failed.' }
    $modeLabel = if ($hotSwitched) { 'hot-switched' } else { 'started' }
    "Verified 127.0.0.1:$Port ($modeLabel) and workspace_snapshot for $target"
    return
}

$status = Get-LocalStatus
if ($Command -eq 'status') {
    $status.Service | Format-List
    $status.Checkers | Format-Table -AutoSize
    return
}
if (!$OutputPath) { $OutputPath = Join-Path ([IO.Path]::GetTempPath()) ("gemlatch-{0}.html" -f [guid]::NewGuid()) }
$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
if (!$PSCmdlet.ShouldProcess($destination, 'Write local HTML dashboard')) { return }
function Encode([string]$Text) { [Net.WebUtility]::HtmlEncode($Text) }
$serviceRows = foreach ($field in $status.Service.PSObject.Properties) {
    '<tr><th scope="row">{0}</th><td>{1}</td></tr>' -f (Encode $field.Name),(Encode $field.Value)
}
$checkerRows = foreach ($row in $status.Checkers) {
    $style = if ($row.Result -eq 'Ready') { 'ready' } else { 'unavailable' }
    '<tr><th scope="row">{0}</th><td class="{1}">{2}</td></tr>' -f (Encode $row.Checker),$style,(Encode $row.Result)
}
$toolList = foreach ($name in ($defaultTools + 'get_pending_task','report_task_done')) { '<li><code>{0}</code></li>' -f (Encode $name) }
$html = @"
<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>GemLatch local status</title><style>
*{box-sizing:border-box}body{max-width:60rem;margin:3rem auto;padding:0 1.25rem;background:#f4f6f8;color:#16283d;font:1rem/1.5 Inter,"Segoe UI",sans-serif}
main{display:grid;grid-template-columns:3fr 2fr;gap:1rem}section{background:white;border:1px solid #d3dce4;border-radius:.5rem;padding:1rem;min-width:0}
h1,h2{margin:0 0 .75rem;line-height:1.2}header{margin-bottom:1.5rem}time{color:#455a70}h2{font-size:1.1rem}table{border-collapse:collapse;width:100%}
th,td{text-align:left;vertical-align:top;padding:.4rem;border-bottom:1px solid #e2e7eb;overflow-wrap:anywhere}th{font-weight:600}
section:last-child{grid-column:1/-1}ul{padding:0;list-style:none;display:flex;flex-wrap:wrap;gap:.5rem 1.25rem}.ready{color:#14623f}.unavailable{color:#864b08}
@media(max-width:42rem){main{grid-template-columns:1fr}body{margin:1.5rem auto}}</style>
<header><h1>GemLatch local status</h1><time>$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')</time></header><main>
<section><h2>Gateway and tunnel</h2><table>$($serviceRows -join '')</table></section>
<section><h2>Language checkers</h2><table><tr><th>Program</th><th>Version probe</th></tr>$($checkerRows -join '')</table></section>
<section><h2>Built-in MCP tools</h2><ul>$($toolList -join '')</ul></section></main></html>
"@
[IO.File]::WriteAllText($destination, $html, (New-Object Text.UTF8Encoding($false)))
$destination
