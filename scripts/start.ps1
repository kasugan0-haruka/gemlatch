#requires -Version 5.1
[CmdletBinding()]
param(
    # Path to the workspace directory exposed through the MCP sandbox.
    [string]$Workspace = $env:GEMINI_MCP_WORKSPACE,
    [int]$Port = 3006,
    # Used by rotate-key.ps1. The gateway rotates atomically during startup.
    [switch]$RotateKey,
    # For automated diagnostics only; normal interactive use prints the full URL.
    [switch]$RedactUrl,
    [ValidateSet('cloudflared', 'ngrok', 'auto')]
    [string]$Tunnel = 'auto',
    [string]$NgrokDomain = $env:GEMLATCH_NGROK_DOMAIN,
    [ValidateSet('auto', 'http2', 'quic')]
    [string]$TunnelProtocol = 'auto',
    # Keep precheck verification enabled by default; set this only if one
    # region fails precheck while another edge connection is registered.
    [switch]$AllowPartialPrecheck,
    # Opt into the unrestricted shell_exec tool (9 tools). Off by default:
    # the gateway then runs in safe mode with 8 tools and rejects shell_exec.
    [switch]$EnableShellExec,
    # Opt into delegation task bus tools (get_pending_task, report_task_done).
    [switch]$EnableDelegate,
    # Optional Cloudflare Named Tunnel overrides (otherwise auto-detected from .runtime\tunnel.token + public-hostname.txt).
    [string]$PublicHostname,
    [string]$TunnelTokenFile,
    [switch]$QuickTunnel
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$runtimeDir = Join-Path $repoRoot '.runtime'
# Resolve the gateway from either a source build (target\release) or a portable
# unzipped release where gemlatch.exe sits in the extraction root. The actual
# path is chosen below, after argument validation.
$sourceBuildExe = Join-Path $repoRoot 'target\release\gemlatch.exe'
$portableExe = Join-Path $repoRoot 'gemlatch.exe'
$gatewayExe = $null
$repoAllowlist = Join-Path $repoRoot 'allowlist.toml'
$keyFile = Join-Path $runtimeDir 'secret.key'
$urlFile = Join-Path $runtimeDir 'current-mcp-url.txt'
$stateFile = Join-Path $runtimeDir 'processes.json'
$lastWorkspaceFile = Join-Path $runtimeDir 'last-workspace.txt'
$ngrokDomainFile = Join-Path $runtimeDir 'ngrok-domain.txt'
$gatewayLog = Join-Path $runtimeDir 'gateway.log'
$tunnelLog = Join-Path $runtimeDir 'tunnel.log'
$tunnelStderrLog = Join-Path $runtimeDir 'tunnel.stderr.log'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$mutex = New-Object System.Threading.Mutex($false, 'Local\GemLatchGateway')
$locked = $false
$gatewayProcess = $null
$tunnelProcess = $null
$cleanupNeeded = $false
$state = [ordered]@{ Gateway = $null; Tunnel = $null }

function Update-ToolEnvironment {
    foreach ($name in 'CARGO_HOME', 'RUSTUP_HOME') {
        $value = [Environment]::GetEnvironmentVariable($name, 'User')
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
    }
    $paths = @([Environment]::GetEnvironmentVariable('Path', 'Machine'),
               [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path)
    $env:Path = ((($paths -join ';') -split ';') | Where-Object { $_ } |
        ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) } | Select-Object -Unique) -join ';'
}

function Start-HiddenDetached {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$WorkingDirectory,
        [string]$ExtraEnvPair = ''
    )
    $cmdLine = ('"{0}" {1}' -f $FilePath, ($ArgumentList -join ' '))
    try {
        $startupClass = [CimClass](Get-CimClass -ClassName Win32_ProcessStartup)
        $startup = New-CimInstance -CimClass $startupClass -ClientOnly
        $startup.ShowWindow = [uint16]0
        if (-not [string]::IsNullOrWhiteSpace($ExtraEnvPair)) {
            $envList = New-Object System.Collections.Generic.List[string]
            foreach ($de in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
                if (-not [string]::IsNullOrWhiteSpace([string]$de.Key)) {
                    $envList.Add(("{0}={1}" -f $de.Key, $de.Value))
                }
            }
            $envList.Add($ExtraEnvPair)
            $startup.EnvironmentVariables = [string[]]$envList.ToArray()
        }
        $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine = $cmdLine
            CurrentDirectory = $WorkingDirectory
            ProcessStartupInformation = $startup
        } -ErrorAction Stop
        if ($res.ReturnValue -eq 0 -and $res.ProcessId) {
            return (Get-Process -Id ([int]$res.ProcessId) -ErrorAction Stop)
        }
    } catch { }
    return (Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory -WindowStyle Hidden -PassThru)
}

function Save-ProcessState {
    param(
        [string]$Role,
        [System.Diagnostics.Process]$Process,
        [string]$Provider = '',
        [string]$Domain = ''
    )
    $Process.Refresh()
    $entry = [ordered]@{
        Id = $Process.Id
        Executable = $Process.Path
        StartTimeUtcTicks = $Process.StartTime.ToUniversalTime().Ticks
    }
    if (-not [string]::IsNullOrWhiteSpace($Provider)) {$entry['Provider'] = $Provider}
    if (-not [string]::IsNullOrWhiteSpace($Domain)) {$entry['Domain'] = $Domain}
    $state[$Role] = $entry
    $temporary = "$stateFile.tmp"
    [IO.File]::WriteAllText($temporary, ($state | ConvertTo-Json -Depth 4), $utf8)
    Move-Item -LiteralPath $temporary -Destination $stateFile -Force
}

function Get-PrivateKey {
    $value = [IO.File]::ReadAllText($keyFile).TrimEnd([char[]]"`r`n")
    if ($value -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'secret.key is not a valid 256-bit base64url key.' }
    $bytes = [Convert]::FromBase64String($value.Replace('-', '+').Replace('_', '/') + '=')
    $canonical = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    if ($bytes.Length -ne 32 -or $canonical -cne $value) { throw 'secret.key is not canonical base64url.' }
    return $value
}

function Read-LogSafe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object IO.StreamReader($stream)
        try { return $reader.ReadToEnd() }
        finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Read-TunnelLog {
    $outText = Read-LogSafe $tunnelLog
    $errText = Read-LogSafe $tunnelStderrLog
    if ([string]::IsNullOrEmpty($errText)) { return $outText }
    if ([string]::IsNullOrEmpty($outText)) { return $errText }
    return ($outText + "`n" + $errText)
}

function Get-TailLines {
    param([string]$Text, [int]$Count = 12)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $lines = @($Text -split '\r?\n' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -le $Count) { return ($lines -join "`n") }
    return (($lines[($lines.Count - $Count)..($lines.Count - 1)]) -join "`n")
}

function Find-TunnelBinary {
    param([string]$Name)
    $portable = Join-Path $repoRoot "$Name.exe"
    if (Test-Path -LiteralPath $portable -PathType Leaf) { return $portable }
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) { return $cmd.Source }
    return $null
}

function Validate-NgrokDomain {
    param([string]$Domain)
    if ([string]::IsNullOrWhiteSpace($Domain)) { return $null }
    if ($Domain -match '[\s\x00-\x1F\x7F]') { throw 'Invalid -NgrokDomain: whitespace and control characters are not allowed.' }
    if ($Domain.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)) {
        $hostPart = $Domain.Substring(8)
        if ([string]::IsNullOrWhiteSpace($hostPart) -or $hostPart -match '[/?#@\\]') { throw "Invalid -NgrokDomain '$Domain': expected 'https://<domain>' without path or query." }
        return @{ Flag = "--url=$Domain"; Value = $Domain }
    }
    if ($Domain -match '[/?#@\\:]') { throw "Invalid -NgrokDomain '$Domain': pass a bare domain (e.g. my-app.ngrok-free.app) or https://<domain>." }
    return @{ Flag = "--domain=$Domain"; Value = $Domain }
}

try {
    try { $locked = $mutex.WaitOne(1000) }
    catch [System.Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Another gateway operation is running. Try again when it finishes.' }

    if ([string]::IsNullOrWhiteSpace($Workspace)) {
        throw 'Specify -Workspace <path> or set $env:GEMINI_MCP_WORKSPACE. Example: .\scripts\start.ps1 -Workspace "D:\path\to\your\project"'
    }
    if (-not (Test-Path -LiteralPath $Workspace -PathType Container)) {
        throw "Workspace directory does not exist: $Workspace"
    }
    $resolvedWorkspace = (Resolve-Path -LiteralPath $Workspace -ErrorAction Stop).ProviderPath
    # Prefer the source build output, then fall back to the portable layout
    # (gemlatch.exe next to this script's parent folder).
    if (Test-Path -LiteralPath $sourceBuildExe -PathType Leaf) {
        $gatewayExe = $sourceBuildExe
    } elseif (Test-Path -LiteralPath $portableExe -PathType Leaf) {
        $gatewayExe = $portableExe
    } else {
        throw ("Could not find the gemlatch executable. Looked for:`n" +
            "  - $sourceBuildExe (source build)`n" +
            "  - $portableExe (portable / unzipped release)`n" +
            "Build it with: cargo build --release`n" +
            "Or download a prebuilt release from https://github.com/DicSeek/gemlatch/releases/latest and unzip it here.")
    }
    if (-not (Test-Path -LiteralPath $repoAllowlist -PathType Leaf)) {
        throw "Missing allowlist.toml in repository root: $repoAllowlist"
    }

    Update-ToolEnvironment
    $namedOrigin = $null
    $named = $false
    if (-not $QuickTunnel -and $Tunnel -ne 'ngrok') {
        $explicitNamed = (-not [string]::IsNullOrWhiteSpace($PublicHostname)) -or (-not [string]::IsNullOrWhiteSpace($TunnelTokenFile))
        $effTokenFile = if (-not [string]::IsNullOrWhiteSpace($TunnelTokenFile)) { $TunnelTokenFile } else { Join-Path $runtimeDir 'tunnel.token' }
        $hostnameFile = Join-Path $runtimeDir 'public-hostname.txt'
        if (Test-Path -LiteralPath $effTokenFile -PathType Leaf) {
            $effHost = $PublicHostname
            if ([string]::IsNullOrWhiteSpace($effHost) -and (Test-Path -LiteralPath $hostnameFile -PathType Leaf)) {
                $effHost = [IO.File]::ReadAllText($hostnameFile).Trim()
                if ([string]::IsNullOrWhiteSpace($effHost)) { throw 'Named Tunnel hostname file is empty.' }
            }
            if (-not [string]::IsNullOrWhiteSpace($effHost)) {
                if ($effHost.Trim() -notmatch '\A(?:https://)?(?<host>(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)/?\z') {
                    throw 'PublicHostname must be an HTTPS DNS hostname without a path, credentials, query or fragment.'
                }
                $namedOrigin = 'https://' + $Matches['host'].ToLowerInvariant()
                $TunnelTokenFile = (Resolve-Path -LiteralPath $effTokenFile).ProviderPath
                $named = $true
            }
        }
        if ($explicitNamed -and -not $named) { throw 'Named Tunnel requires both a public hostname and a token file.' }
    }

    if ([string]::IsNullOrWhiteSpace($NgrokDomain) -and (Test-Path -LiteralPath $ngrokDomainFile -PathType Leaf)) {
        $savedDomain = ([IO.File]::ReadAllText($ngrokDomainFile)).Trim()
        if (-not [string]::IsNullOrWhiteSpace($savedDomain)) {
            $NgrokDomain = $savedDomain
        }
    }
    $ngrokSpec = Validate-NgrokDomain $NgrokDomain
    $resolvedTunnel = $Tunnel
    $ngrokExe = Find-TunnelBinary 'ngrok'
    $cloudflaredExe = Find-TunnelBinary 'cloudflared'
    if ($resolvedTunnel -eq 'auto') {
        if ($named -and $null -ne $cloudflaredExe) { $resolvedTunnel = 'cloudflared' }
        elseif ($null -ne $ngrokExe) { $resolvedTunnel = 'ngrok' }
        elseif ($null -ne $cloudflaredExe) { $resolvedTunnel = 'cloudflared' }
        else {
            throw ("Neither ngrok nor cloudflared was found in PATH or $repoRoot.`n" +
                "Choose one of two setup paths:`n" +
                "  - Quick 30s tryout (no signup): winget install Cloudflare.cloudflared`n" +
                "  - Long-term static URL (recommended): winget install Ngrok.Ngrok, then run 'ngrok config add-authtoken <your-token>' (free accounts include 1 permanent static domain; pass -NgrokDomain <domain> once and it is saved automatically).")
        }
    }
    if ($resolvedTunnel -eq 'ngrok') {
        if ($null -eq $ngrokExe) {
            throw ("ngrok was not found in PATH or the GemLatch root folder ($repoRoot).`n" +
                "Install it with: winget install Ngrok.Ngrok`n" +
                "Then configure your token: ngrok config add-authtoken <your-token>`n" +
                "Or place ngrok.exe in the GemLatch root folder and retry.")
        }
    } else {
        if ($null -eq $cloudflaredExe) {
            throw ("cloudflared was not found in PATH or the GemLatch root folder ($repoRoot).`n" +
                "On Windows, install it with: winget install Cloudflare.cloudflared`n" +
                "Or place cloudflared.exe in the GemLatch root folder and retry.")
        }
        if (-not $named -and ((Test-Path "$env:USERPROFILE\.cloudflared\config.yml") -or (Test-Path "$env:USERPROFILE\.cloudflared\config.yaml"))) {
            throw 'Quick Tunnel conflicts with a user .cloudflared/config.yml or config.yaml. Do not delete it; use a Named Tunnel or move it explicitly.'
        }
    }

    New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null
    if ($PSBoundParameters.ContainsKey('NgrokDomain') -and $null -ne $ngrokSpec) {
        $cleanDomain = $NgrokDomain.Trim()
        [IO.File]::WriteAllText($ngrokDomainFile, "$cleanDomain`r`n", $utf8)
        Write-Host "Saved static ngrok domain ($cleanDomain) to $ngrokDomainFile for future start.bat / start-delegate.bat runs." -ForegroundColor Cyan
    }
    $previousKey = if (Test-Path -LiteralPath $keyFile -PathType Leaf) { Get-PrivateKey } else { $null }

    # Stop only this gateway/tunnel pair, never unrelated processes.
    & (Join-Path $PSScriptRoot 'stop.ps1') -Port $Port
    $cleanupNeeded = $true

    # Never load allowlist.toml from inside the sandboxed workspace itself.
    $resolvedRepoRoot = (Resolve-Path -LiteralPath $repoRoot).ProviderPath.TrimEnd('\')
    $workspacePrefix = $resolvedWorkspace.TrimEnd('\') + '\'
    $allowlistArg = $repoAllowlist
    if ($resolvedRepoRoot -ieq $resolvedWorkspace.TrimEnd('\') -or $repoAllowlist.StartsWith($workspacePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        # Copy allowlist.toml to $env:TEMP so it stays strictly outside --root.
        $runtimeAllowlist = Join-Path $env:TEMP 'gemlatch-allowlist.toml'
        Copy-Item -LiteralPath $repoAllowlist -Destination $runtimeAllowlist -Force
        $allowlistArg = $runtimeAllowlist
    }

    [IO.File]::WriteAllText($lastWorkspaceFile, "$resolvedWorkspace`r`n", $utf8)
    $arguments = @(
        '--root', ('"{0}"' -f $resolvedWorkspace),
        '--host', '127.0.0.1',
        '--port', "$Port",
        '--allowlist', ('"{0}"' -f $allowlistArg),
        '--key-file', ('"{0}"' -f $keyFile)
    )
    if ($EnableShellExec) { $arguments += '--enable-shell-exec' }
    if ($EnableDelegate) { $arguments += '--enable-delegate' }
    if ($RotateKey) { $arguments += '--rotate-key' }

    $env:TUNNEL_TOKEN = $null
    $gatewayProcess = Start-HiddenDetached -FilePath $gatewayExe -ArgumentList $arguments -WorkingDirectory $repoRoot
    Save-ProcessState 'Gateway' $gatewayProcess

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $ready = $false
    while ($timer.Elapsed.TotalSeconds -lt 5) {
        if ($gatewayProcess.HasExited) { throw "Gateway exited early. See $gatewayLog" }
        try {
            $health = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 1 -Proxy $null
            $expectedTools = 8 + $(if ([bool]$health.shell_exec) { 1 } else { 0 }) + $(if ([bool]$health.delegate) { 2 } else { 0 }) + $(if ($health.PSObject.Properties['read_image'] -and [bool]$health.read_image) { 1 } else { 0 })
            if ($health.status -eq 'ok' -and $health.tools -eq $expectedTools) { $ready = $true; break }
        } catch { }
        Start-Sleep -Milliseconds 100
    }
    if (-not $ready) { throw "Gateway health was not ready within 5 seconds. See $gatewayLog" }
    $key = Get-PrivateKey
    if ($RotateKey -and $null -ne $previousKey -and $key -ceq $previousKey) { throw 'Key rotation did not change the key.' }
    Write-Host "Gateway ready on 127.0.0.1:$Port (PID $($gatewayProcess.Id))." -ForegroundColor Green

    $origin = $null
    if ($resolvedTunnel -eq 'ngrok') {
        $existingApi = $null
        try { $existingApi = Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 1 -Proxy $null } catch { }
        if ($null -ne $existingApi) { throw 'Port 4040 is already serving an ngrok local API. Stop the other ngrok instance before running start.ps1, or pass -Tunnel cloudflared.' }
        $ngrokArgs = @('http', "127.0.0.1:$Port", '--log=stdout', '--log-format=logfmt')
        if ($null -ne $ngrokSpec) { $ngrokArgs += $ngrokSpec.Flag }
        $domainVal = if ($null -ne $ngrokSpec) { $ngrokSpec.Value } else { '' }
        $tunnelProcess = Start-Process -FilePath $ngrokExe -ArgumentList $ngrokArgs -WorkingDirectory $repoRoot -WindowStyle Hidden -RedirectStandardOutput $tunnelLog -RedirectStandardError $tunnelStderrLog -PassThru
        Save-ProcessState 'Tunnel' $tunnelProcess 'ngrok' $domainVal
        $timer.Restart()
        while ($timer.Elapsed.TotalSeconds -lt 15) {
            if ($gatewayProcess.HasExited) { throw "Gateway stopped while starting ngrok. See $gatewayLog" }
            if ($tunnelProcess.HasExited) {
                $tail = Get-TailLines (Read-TunnelLog)
                $hint = ''
                if ($tail -match 'ERR_NGROK_4018|authtoken') { $hint = ' Run: ngrok config add-authtoken <your-token> (or pass -Tunnel cloudflared to use cloudflared instead).' }
                elseif ($tail -match 'ERR_NGROK_3200|ERR_NGROK_15013|domain') { $hint = ' Verify -NgrokDomain in your ngrok dashboard.' }
                elseif ($tail -match '4040|address already in use') { $hint = ' Port 4040 is in use by another ngrok process (or pass -Tunnel cloudflared).' }
                else { $hint = ' Check your ngrok setup (e.g. ngrok config add-authtoken <your-token>) or pass -Tunnel cloudflared.' }
                throw "ngrok exited early.$hint`nTunnel log tail:`n$tail"
            }
            try {
                $resp = Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 2 -Proxy $null
                if ($null -ne $resp -and $null -ne $resp.tunnels) {
                    $hit = @($resp.tunnels | Where-Object {
                        $_.proto -eq 'https' -and [string]$_.public_url -match '^https://' -and
                        ($null -eq $_.config -or [string]::IsNullOrWhiteSpace([string]$_.config.addr) -or [string]$_.config.addr -match "(?:127\.0\.0\.1|localhost):$Port/?$")
                    })
                    if ($hit.Count -gt 0) { $origin = ([string]$hit[0].public_url).TrimEnd('/'); break }
                }
            } catch { }
            Start-Sleep -Milliseconds 200
        }
        if ([string]::IsNullOrWhiteSpace($origin)) {
            $tail = Get-TailLines (Read-TunnelLog)
            throw "ngrok did not expose an HTTPS tunnel on 127.0.0.1:4040/api/tunnels within 15 seconds. Check your ngrok setup (e.g. ngrok config add-authtoken <your-token>) or pass -Tunnel cloudflared.`nTunnel log tail:`n$tail"
        }
        $gatewayProcess.Refresh(); $tunnelProcess.Refresh()
        if ($gatewayProcess.HasExited -or $tunnelProcess.HasExited) { throw 'A gateway/tunnel process exited before startup completed.' }
        Write-Host "ngrok tunnel ready ($origin)." -ForegroundColor Green
    } else {
        if (Test-Path -LiteralPath $tunnelLog -PathType Leaf) { Remove-Item -LiteralPath $tunnelLog -Force -ErrorAction SilentlyContinue }
        $cfArgs = @('tunnel', '--url', "http://127.0.0.1:$Port", '--no-autoupdate', '--protocol', $TunnelProtocol, '--logfile', ('"{0}"' -f $tunnelLog))
        $tokenEnvPair = ''
        if ($named) {
            $origin = $namedOrigin
            $cfArgs = @('tunnel', '--no-autoupdate', '--protocol', $TunnelProtocol, '--logfile', ('"{0}"' -f $tunnelLog), 'run')
            $rawTok = [IO.File]::ReadAllText($TunnelTokenFile).Trim()
            if ([string]::IsNullOrWhiteSpace($rawTok)) { throw 'Named Tunnel token file is empty.' }
            $tokenEnvPair = "TUNNEL_TOKEN=$rawTok"
        }
        $tunnelProcess = Start-HiddenDetached -FilePath $cloudflaredExe -ArgumentList $cfArgs -WorkingDirectory $repoRoot -ExtraEnvPair $tokenEnvPair
        Save-ProcessState 'Tunnel' $tunnelProcess 'cloudflared' $(if ($named) { $origin } else { '' })
        $timer.Restart()
        while (-not $named -and $timer.Elapsed.TotalSeconds -lt 15) {
            if ($gatewayProcess.HasExited) { throw "Gateway stopped while starting the tunnel. See $gatewayLog" }
            if ($tunnelProcess.HasExited) { throw "cloudflared exited early. See $tunnelLog" }
            if (Test-Path -LiteralPath $tunnelLog) {
                $text = Read-TunnelLog
                if ($text -match 'status 429') { throw 'Cloudflare refused to provision a Quick Tunnel (HTTP 429 rate limit). Wait before retrying; repeated restarts consume the quota. No usable URL was saved.' }
                $match = [regex]::Match($text, 'https://(?!api\.)[a-z0-9]+(?:-[a-z0-9]+)*\.trycloudflare\.com\b')
                if ($match.Success) { $origin = $match.Value; break }
            }
            Start-Sleep -Milliseconds 150
        }
        if ([string]::IsNullOrWhiteSpace($origin)) { throw "No Quick Tunnel URL was allocated within 15 seconds. See $tunnelLog" }
        $gatewayProcess.Refresh(); $tunnelProcess.Refresh()
        if ($gatewayProcess.HasExited -or $tunnelProcess.HasExited) { throw 'A gateway/tunnel process exited before startup completed.' }
        $timer.Restart(); $connected = $false; $precheckHardFail = $false
        while ($timer.Elapsed.TotalSeconds -lt 30) {
            if ($gatewayProcess.HasExited -or $tunnelProcess.HasExited) { throw 'A gateway/tunnel process exited before edge registration. See .runtime/tunnel.log and .runtime/gateway.log.' }
            $text = Read-TunnelLog
            if ($text -match 'precheck complete hard_fail=true') { $precheckHardFail = $true }
            if ($text -match 'Registered tunnel connection') { $connected = $true; break }
            Start-Sleep -Milliseconds 200
        }
        if (-not $connected) { throw "Cloudflare edge did not register within 30 seconds (protocol=$TunnelProtocol). Check outbound port 7844 and $tunnelLog. No usable URL was saved." }
        if ($precheckHardFail) {
            if (-not $AllowPartialPrecheck) { throw 'Cloudflare precheck reported hard_fail and partial-precheck override is off. No usable URL was saved. See .runtime/tunnel.log.' }
            Write-Warning 'Cloudflare precheck reported hard_fail for a region, but an edge connection registered; verifying public HTTPS next.'
        }
        Write-Host "Cloudflare edge connection registered (protocol=$TunnelProtocol)." -ForegroundColor Green
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # Probe the actual HTTPS MCP endpoint without logging its secret.
    $endpoint = "$origin/mcp/$key"
    $initialize = @{
        jsonrpc = '2.0'; id = 1; method = 'initialize'
        params = @{
            protocolVersion = '2025-11-25'; capabilities = @{}
            clientInfo = @{ name = 'mcp-connectivity-check'; version = '1.0' }
        }
    } | ConvertTo-Json -Depth 5 -Compress
    $probeProxies = @($null)
    if (-not [string]::IsNullOrWhiteSpace($env:HTTPS_PROXY)) { $probeProxies += $env:HTTPS_PROXY }
    try {
        $c7892 = New-Object System.Net.Sockets.TcpClient
        $ar7892 = $c7892.BeginConnect('127.0.0.1', 7892, $null, $null)
        if ($ar7892.AsyncWaitHandle.WaitOne(150)) { $c7892.EndConnect($ar7892); if ($probeProxies -notcontains 'http://127.0.0.1:7892') { $probeProxies += 'http://127.0.0.1:7892' } }
        $c7892.Close()
    } catch { }
    $timer.Restart()
    $httpsReady = $false
    while ($timer.Elapsed.TotalSeconds -lt 30 -and -not $httpsReady) {
        if ($gatewayProcess.HasExited -or $tunnelProcess.HasExited) { throw 'A gateway/tunnel process exited during HTTPS verification.' }
        foreach ($px in $probeProxies) {
            try {
                $irmParams = @{
                    Uri         = $endpoint
                    Method      = 'Post'
                    ContentType = 'application/json'
                    Headers     = @{ Accept = 'application/json, text/event-stream' }
                    Body        = $initialize
                    TimeoutSec  = 5
                }
                if ($null -ne $px) { $irmParams['Proxy'] = $px }
                $reply = Invoke-RestMethod @irmParams
                if ($reply.jsonrpc -eq '2.0' -and $reply.id -eq 1 -and
                    $reply.result.protocolVersion -eq '2025-11-25') { $httpsReady = $true; break }
            } catch { }
        }
        if (-not $httpsReady) { Start-Sleep -Milliseconds 250 }
    }
    if (-not $httpsReady) {
        $tail = Read-TunnelLog
        if ($tail -match 'status 429') {
            throw 'Cloudflare refused to provision a Quick Tunnel (HTTP 429 rate limit). Wait before retrying; repeated restarts consume the quota. No usable URL was saved.'
        }
        throw 'Public HTTPS MCP initialize did not pass within 30 seconds. Private endpoint redacted; no usable URL was saved.'
    }
    Write-Host 'Public HTTPS MCP initialize -> 200; negotiated 2025-11-25.' -ForegroundColor Green

    $temporary = "$urlFile.tmp"
    [IO.File]::WriteAllText($temporary, "$endpoint`r`n", $utf8)
    Move-Item -LiteralPath $temporary -Destination $urlFile -Force
    Write-Host ''
    Write-Host '=== Private MCP endpoint (treat the complete URL as a password) ===' -ForegroundColor Cyan
    if ($RedactUrl) {
        Write-Host "$origin/mcp/<redacted>" -ForegroundColor Yellow
    } else {
        Write-Host $endpoint -ForegroundColor Yellow
        try {
            Set-Clipboard -Value $endpoint -ErrorAction Stop
            Write-Host 'Copied to the Windows clipboard.' -ForegroundColor Green
        } catch {
            Write-Warning "Clipboard unavailable. The complete endpoint is saved in $urlFile."
        }
    }
    Write-Host "Saved locally: $urlFile"
    Write-Host "$resolvedTunnel PID: $($tunnelProcess.Id). Public HTTPS MCP handshake verified."
    if ($named) { Write-Host 'Named Tunnel URL is fixed across workspace changes while the hostname and key are retained.' }
    elseif ($resolvedTunnel -eq 'cloudflared') { Write-Host 'Quick Tunnel URLs change after restart; use -Tunnel ngrok or a Cloudflare Named Tunnel for a fixed URL.' }
    elseif ($null -eq $ngrokSpec) { Write-Host 'Tip: free ngrok accounts include 1 permanent static domain. Pass -NgrokDomain <your-domain> once to save it to .runtime\ngrok-domain.txt so restarts reuse the same URL without updating Gemini Web.' }
} catch {
    if ($cleanupNeeded) {
        foreach ($child in @($tunnelProcess, $gatewayProcess)) {
            if ($null -ne $child -and -not $child.HasExited) {
                Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue
                [void]$child.WaitForExit(5000)
            }
        }
        try { & (Join-Path $PSScriptRoot 'stop.ps1') -Port $Port }
        catch { Write-Warning 'Automatic cleanup was incomplete; run .\scripts\stop.ps1 before retrying.' }
    }
    throw
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
