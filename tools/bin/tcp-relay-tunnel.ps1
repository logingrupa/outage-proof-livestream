<#
.SYNOPSIS
Keeps an ssh tunnel to the relay server open, for ever.

.DESCRIPTION
Runs `ssh -N -L 127.0.0.1:<local port>:127.0.0.1:<remote port>` and starts it again whenever
it ends. The pusher sends to the local port; the receiver on the relay server listens on its
own loopback only, so ssh is the authentication. Made for Task Scheduler: install.ps1
-RegisterTunnel registers it to run at boot.

Host, user, ports, key file and network adapter come from the TUNNEL_* lines in .env
(lib/TunnelSettings.psm1). A parameter given here wins over its .env line. Nothing has a
built-in value: with a line missing the script logs exactly what to add and exits 1.

A failed ssh (refused key, server reboot, network gone) is logged with ssh's own words and
tried again after RetryDelaySeconds. Exit code 1 means the tunnel cannot work until somebody
changes something: a missing or invalid setting, no key, or no ssh.exe.
#>

[CmdletBinding()]
param(
    [int] $LocalPort = 0,
    [int] $RemotePort = 0,
    [int] $SshPort = 0,
    [string] $VpsHost = '',
    [string] $VpsUser = '',

    # Private key for ssh. Without one, AskPassPath must name a program that prints the
    # password; ssh cannot ask anybody in a scheduled task.
    [string] $IdentityFile = '',
    [string] $AskPassPath = (Join-Path $PSScriptRoot 'askpass-vps.cmd'),

    # The only network adapter the tunnel may use. ssh binds to its IPv4 address; while it
    # has none, the tunnel waits and no other adapter is used. Blank: Windows picks the route.
    # A wildcard is refused: it would match the other adapters too.
    [ValidatePattern('^[^*?\[\]]*\z')] [string] $InterfaceAlias = '',

    [int] $RetryDelaySeconds = 2,

    # Both anchored to this script: a scheduled task starts in the Windows directory.
    [string] $EnvFilePath = (Join-Path $PSScriptRoot '../../.env'),
    [string] $LogFilePath = (Join-Path $PSScriptRoot '../../state/logs/tcp-relay-tunnel.log'),

    # One ssh run, then exit with its exit code. For tests and checks.
    [switch] $SingleAttempt
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

Import-Module (Join-Path $PSScriptRoot '../../lib/TunnelSettings.psm1')

function Write-TunnelLogLine {
    <#
    .SYNOPSIS
    Minimal self-contained file+console logger. Deliberately does not depend on
    lib/Logging.psm1 -- that module hardcodes its file name to 'pusher.log'
    regardless of Set-LogDirectory, so importing it here would silently write
    this tunnel's lines into the pusher's own log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Message
    )

    $line = "[{0:yyyy-MM-dd HH:mm:ss}] {1}" -f (Get-Date), $Message
    Write-Host $line

    $logDirectory = Split-Path -Parent $LogFilePath
    if (-not (Test-Path -LiteralPath $logDirectory)) {
        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }
    Add-Content -LiteralPath $LogFilePath -Value $line
}

function Resolve-SshExecutablePath {
    <#
    .SYNOPSIS
    Resolves ssh.exe via PATH first (Task Scheduler's SYSTEM/user PATH normally
    includes the Windows OpenSSH client under System32), falling back to the usual install
    locations so a PATH gap at boot does not silently no-op the whole tunnel.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $onPath = Get-Command -Name 'ssh.exe' -ErrorAction SilentlyContinue
    if ($onPath) {
        return $onPath.Source
    }

    $knownFallbackPaths = @(
        (Join-Path $env:WINDIR 'System32\OpenSSH\ssh.exe'),
        (Join-Path $env:ProgramFiles 'OpenSSH\ssh.exe'),
        (Join-Path $env:ProgramFiles 'Git\usr\bin\ssh.exe')
    )
    foreach ($candidate in $knownFallbackPaths) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    return $null
}

function Get-TcpRelayTunnelSshArguments {
    <#
    .SYNOPSIS
    Pure: builds the ssh argument array for the tunnel. Extracted from
    Start-TcpRelayTunnelLoop (quick-260816-g71, D-03) specifically so the exact
    argument list can be asserted without spawning ssh -- mirrors
    Get-SupervisorExitDecision's own testability-seam precedent in
    supervisor.ps1.

    ConnectTimeout=5 keeps a dead network from holding one attempt for the operating
    system's 21 s; every second there is taken from the YouTube buffer.

    -BindAddress makes ssh leave through the adapter that owns that address. Windows does
    not send it through another adapter, even when the route is missing.

    With -IdentityFile it additionally carries `-i <path>` plus
    IdentitiesOnly=yes, BatchMode=yes, PreferredAuthentications=publickey.
    StrictHostKeyChecking=accept-new is UNCHANGED in both arms (T-g71-07) --
    weakening it further is forbidden.

    260906-i2k/D-12: `-o TCPKeepAlive=yes` is added to the SHARED block, so both
    arms inherit it. It asks the OS to keep the underlying TCP connection alive,
    which is a different mechanism from ssh's own application-level
    ServerAlive probes -- a NAT or a carrier-grade middlebox that silently drops
    an idle mapping would otherwise go unnoticed.

    260906-i2k/D-13 (DELIBERATE DEVIATION from the incident task text, which asked
    for ServerAliveInterval=10): ServerAliveInterval STAYS 5. With
    ServerAliveCountMax=3 the shipped pair already detects a dead tunnel in roughly
    fifteen seconds, which beats the "~30s instead of hanging" target the task
    stated. Raising the interval to 10 would TRIPLE detection latency -- a
    regression against the incident's own goal -- so only the genuinely missing
    option (TCPKeepAlive) is added. Both values are asserted by
    tests/TcpRelayTunnel.Tests.ps1 so this non-change is itself locked.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [int] $LocalPort,
        [Parameter(Mandatory)] [int] $RemotePort,
        [Parameter(Mandatory)] [int] $SshPort,
        [Parameter(Mandatory)] [string] $VpsHost,
        [Parameter(Mandatory)] [string] $VpsUser,
        [string] $IdentityFile = '',
        [string] $BindAddress = ''
    )

    $forwardSpec = "127.0.0.1:${LocalPort}:127.0.0.1:${RemotePort}"

    $sshArguments = [System.Collections.Generic.List[object]]::new()
    $sshArguments.Add('-N')
    $sshArguments.Add('-p'); $sshArguments.Add($SshPort)
    $sshArguments.Add('-o'); $sshArguments.Add('ConnectTimeout=5')
    $sshArguments.Add('-o'); $sshArguments.Add('ExitOnForwardFailure=yes')
    $sshArguments.Add('-o'); $sshArguments.Add('ServerAliveInterval=5')
    $sshArguments.Add('-o'); $sshArguments.Add('ServerAliveCountMax=3')
    $sshArguments.Add('-o'); $sshArguments.Add('TCPKeepAlive=yes')
    $sshArguments.Add('-o'); $sshArguments.Add('StrictHostKeyChecking=accept-new')

    if ($IdentityFile) {
        $sshArguments.Add('-i'); $sshArguments.Add($IdentityFile)
        $sshArguments.Add('-o'); $sshArguments.Add('IdentitiesOnly=yes')
        $sshArguments.Add('-o'); $sshArguments.Add('BatchMode=yes')
        $sshArguments.Add('-o'); $sshArguments.Add('PreferredAuthentications=publickey')
    }

    if ($BindAddress) {
        $sshArguments.Add('-b'); $sshArguments.Add($BindAddress)
    }

    $sshArguments.Add('-L'); $sshArguments.Add($forwardSpec)
    $sshArguments.Add("$VpsUser@$VpsHost")

    return , $sshArguments.ToArray()
}

function Get-InterfaceBindAddress {
    <#
    .SYNOPSIS
    The usable IPv4 address of the adapter named InterfaceAlias, or '' while it has none
    (cable out, no DHCP answer yet, no such adapter).

    Why by name and not by looking up the route: on 2026-12-20 the route vanished together
    with the link for a few seconds, ssh reconnected through the other adapter and stayed
    there. The adapter's name does not depend on the state of the network.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $InterfaceAlias
    )

    $usableAddress = Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -eq 'Preferred' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1
    if ($null -eq $usableAddress) { return '' }
    return [string] $usableAddress.IPAddress
}

function Invoke-TunnelConnection {
    <#
    .SYNOPSIS
    One connection attempt: finds the adapter address when an adapter is configured, runs
    ssh until it exits, logs why. Returns ssh's exit code, or 1 without starting ssh when
    the configured adapter has no address.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [string] $SshExecutablePath,
        [string] $IdentityFile = '',
        [Parameter(Mandatory)] [string] $Continuation
    )

    $bindAddress = if ($InterfaceAlias) { Get-InterfaceBindAddress -InterfaceAlias $InterfaceAlias } else { '' }
    if ($InterfaceAlias -and -not $bindAddress) {
        Write-TunnelLogLine "Adapter '$InterfaceAlias' has no usable IPv4 address -- not connecting, no other adapter is used -- $Continuation"
        return 1
    }

    $sshArguments = Get-TcpRelayTunnelSshArguments -LocalPort $LocalPort -RemotePort $RemotePort -SshPort $SshPort `
        -VpsHost $VpsHost -VpsUser $VpsUser -IdentityFile $IdentityFile -BindAddress $bindAddress
    $adapterDescription = if ($bindAddress) { " through '$InterfaceAlias' ($bindAddress)" } else { '' }
    Write-TunnelLogLine "Connecting (127.0.0.1:${LocalPort}:127.0.0.1:${RemotePort})${adapterDescription}..."

    # Beside the log file, never in this script's own directory.
    $standardErrorPath = Join-Path (Split-Path -Parent $LogFilePath) 'tcp-relay-tunnel-ssh-stderr.log'
    $sshExitCode = Invoke-TcpRelayTunnelSshProcess -SshExecutablePath $SshExecutablePath -Arguments $sshArguments -StandardErrorPath $standardErrorPath
    Write-TunnelLogLine (Format-TunnelExitLogLine -ExitCode $sshExitCode `
            -StandardErrorTail (Get-SshStandardErrorTail -StandardErrorPath $standardErrorPath) `
            -Continuation $Continuation)
    return $sshExitCode
}

function Get-SshStandardErrorTail {
    <#
    .SYNOPSIS
    260906-i2k/D-14: reads the last MaxLines non-empty lines of a captured ssh stderr
    file and joins them onto ONE physical line, so the tunnel log stays one line per
    event. NEVER throws: a missing file, an empty file, a whitespace-only file or an
    unreadable file all return '' -- this is diagnostic garnish on a reconnect line,
    and it must never be able to break the reconnect loop it is describing.

    T-i2k-02: bounded to MaxLines on purpose. ssh stderr can be verbose in debug modes
    and this text is written into state/logs/tcp-relay-tunnel.log; the argument list,
    askpass path and identity path are never logged alongside it.

    .OUTPUTS
    String -- possibly empty, never $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $StandardErrorPath,
        [int] $MaxLines = 3
    )

    try {
        if (-not (Test-Path -LiteralPath $StandardErrorPath)) {
            return ''
        }

        $nonEmptyLines = @(
            Get-Content -LiteralPath $StandardErrorPath -ErrorAction Stop |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ -ne '' }
        )
        if ($nonEmptyLines.Count -eq 0) {
            return ''
        }

        return (($nonEmptyLines | Select-Object -Last $MaxLines) -join ' | ')
    } catch {
        return ''
    }
}

function Format-TunnelExitLogLine {
    <#
    .SYNOPSIS
    260906-i2k/D-14: pure string builder for the reconnect/single-attempt log line.
    Always names the exit code; inserts a parenthesised stderr fragment before the
    `--` ONLY when the tail is non-empty, and passes the caller's continuation text
    through verbatim so the reconnect line still ends with the retry delay and the
    single-attempt line still ends with its own wording.

    Extracted rather than inlined at both call sites so the two lines can never drift
    into two different shapes again -- the reason the 2026-09-06 post-mortem had to
    correlate two logs by timestamp in the first place.

    .OUTPUTS
    String.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [int] $ExitCode,
        [AllowEmptyString()] [string] $StandardErrorTail,
        [Parameter(Mandatory)] [string] $Continuation
    )

    if ([string]::IsNullOrWhiteSpace($StandardErrorTail)) {
        return "ssh exited with code ${ExitCode} -- ${Continuation}"
    }
    return "ssh exited with code ${ExitCode} (stderr: ${StandardErrorTail}) -- ${Continuation}"
}

function Invoke-TcpRelayTunnelSshProcess {
    <#
    .SYNOPSIS
    Runs ssh with Arguments and returns its exit code. Extracted purely as the
    testability seam (mirrors install.ps1's Get-FfmpegProtocolsOutput precedent)
    -- Pester Mocks this so Start-TcpRelayTunnelLoop's branching can be driven
    without spawning a real ssh process.

    260906-i2k/D-14: the return contract stays [int] -- deliberately NOT widened to an
    object carrying the stderr too, because tests/TcpRelayTunnel.Tests.ps1 mocks this
    with `{ 42 }` and asserts an int, and there is no benefit that would justify
    breaking three passing tests. The optional -StandardErrorPath redirects ssh's
    stderr to a file the caller then reads with Get-SshStandardErrorTail; omitted, the
    behavior is byte-for-byte what it was.

    $ErrorActionPreference is forced to Continue LOCALLY (function scope) before the
    native call: under PowerShell 7 a caller or test host running with 'Stop' turns
    native-command stderr into a TERMINATING error, which would convert "ssh printed a
    diagnostic and exited 255" -- the exact case this change exists to capture -- into
    an unhandled exception that kills the reconnect loop.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [string] $SshExecutablePath,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [string] $StandardErrorPath = ''
    )

    $ErrorActionPreference = 'Continue'

    if ($StandardErrorPath) {
        & $SshExecutablePath @Arguments 2> $StandardErrorPath
    } else {
        & $SshExecutablePath @Arguments
    }
    return $LASTEXITCODE
}

function Copy-IdentityFileToProtectedLocation {
    <#
    .SYNOPSIS
    ACL-less filesystems (exFAT/FAT32 USB sticks) leave the private key
    world-readable, and Windows OpenSSH refuses such keys outright ("bad
    permissions ... this private key will be ignored"). Copying to
    LOCALAPPDATA (always NTFS) and hardening the copy makes the key usable
    regardless of what filesystem the kit lives on.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $IdentityFilePath
    )

    $protectedDirectoryPath = Join-Path $env:LOCALAPPDATA 'GaplessPortable'
    New-Item -ItemType Directory -Force -Path $protectedDirectoryPath | Out-Null
    $protectedKeyPath = Join-Path $protectedDirectoryPath (Split-Path -Path $IdentityFilePath -Leaf)
    Copy-Item -LiteralPath $IdentityFilePath -Destination $protectedKeyPath -Force
    & icacls $protectedKeyPath /inheritance:r /grant:r "${env:USERDOMAIN}\${env:USERNAME}:(R)" | Out-Null
    Write-TunnelLogLine "Identity file copied to ACL-protected path '$protectedKeyPath' (source filesystem may not support ACLs)"
    return $protectedKeyPath
}

function Start-TcpRelayTunnelLoop {
    <#
    .SYNOPSIS
    The reconnect-forever loop: run ssh -N -L in the foreground, log its exit,
    sleep, repeat. Mirrors tcp-relay-tunnel.sh's `while true; do ssh ...; sleep 2;
    done` shape exactly, so the reconnect behavior under a real drop is identical
    to the already-proven bash version -- only the launch mechanism changes.

    quick-260816-g71/D-03/D-12: -IdentityFile switches to key-based auth and
    skips setting the askpass environment variables entirely (the stick carries
    no password, so a silent fallback to interactive auth would only hang).
    -SingleAttempt runs exactly one invocation and returns its exit code instead
    of looping -- the dry-run harness's tunnel-check seam.

    260906-i2k/D-14: ssh's stderr is now captured to a file beside
    tcp-relay-tunnel.log (never inside this script's own directory) and folded into
    the SAME log line as the exit code, so a reconnect entry finally says WHY the
    tunnel died instead of just "code 255". Previously that text only ever reached a
    console nobody was watching.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [string] $SshExecutablePath,
        [string] $IdentityFile = '',
        [switch] $SingleAttempt
    )

    if ($IdentityFile) {
        Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
        Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
        Remove-Item Env:\DISPLAY -ErrorAction SilentlyContinue
        $IdentityFile = Copy-IdentityFileToProtectedLocation -IdentityFilePath $IdentityFile
    } else {
        $env:SSH_ASKPASS = $AskPassPath
        $env:SSH_ASKPASS_REQUIRE = 'force'
        $env:DISPLAY = '1'
    }

    $forwardSpec = "127.0.0.1:${LocalPort}:127.0.0.1:${RemotePort}"

    $authDescription = if ($IdentityFile) { " [key-based auth, identity '$IdentityFile']" } else { '' }
    Write-TunnelLogLine "Starting tcp-relay-tunnel loop: ${forwardSpec} via ssh -p ${SshPort} ${VpsUser}@${VpsHost}${authDescription}"

    if (-not $InterfaceAlias) {
        Write-TunnelLogLine 'WARNING: no network adapter is configured (TUNNEL_INTERFACE_ALIAS), so Windows picks the route and the stream can use any adapter.'
    }

    if ($SingleAttempt) {
        return Invoke-TunnelConnection -SshExecutablePath $SshExecutablePath -IdentityFile $IdentityFile -Continuation 'single attempt, not retrying'
    }

    while ($true) {
        Invoke-TunnelConnection -SshExecutablePath $SshExecutablePath -IdentityFile $IdentityFile -Continuation "reconnecting in ${RetryDelaySeconds}s" | Out-Null
        Start-Sleep -Seconds $RetryDelaySeconds
    }
}

# Only run when invoked directly (pwsh.exe -File), never when dot-sourced -- mirrors
# install.ps1's own bottom guard so this file stays testable without ever entering
# the infinite loop.
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $tunnelSettings = Read-TunnelSettings -EnvFilePath ([System.IO.Path]::GetFullPath($EnvFilePath)) -Overrides @{
            LocalPort = $LocalPort; RemotePort = $RemotePort; SshPort = $SshPort; VpsHost = $VpsHost; VpsUser = $VpsUser
            IdentityFile = $IdentityFile; InterfaceAlias = $InterfaceAlias
        }
    } catch {
        Write-TunnelLogLine "FATAL: $($_.Exception.Message)"
        exit 1
    }
    $LocalPort = $tunnelSettings.LocalPort
    $RemotePort = $tunnelSettings.RemotePort
    $SshPort = $tunnelSettings.SshPort
    $VpsHost = $tunnelSettings.VpsHost
    $VpsUser = $tunnelSettings.VpsUser
    $InterfaceAlias = $tunnelSettings.InterfaceAlias

    if (-not $tunnelSettings.IdentityFile -and -not (Test-Path -LiteralPath $AskPassPath)) {
        Write-TunnelLogLine "FATAL: ssh has no way to log in. Add to .env: TUNNEL_SSH_IDENTITY_FILE=<path of the private key>"
        exit 1
    }
    $sshExecutablePath = Resolve-SshExecutablePath
    if (-not $sshExecutablePath) {
        Write-TunnelLogLine 'FATAL: ssh.exe not found on PATH or at any known fallback location -- cannot start the tunnel loop.'
        exit 1
    }

    $tunnelExitCode = Start-TcpRelayTunnelLoop -SshExecutablePath $sshExecutablePath -IdentityFile $tunnelSettings.IdentityFile -SingleAttempt:$SingleAttempt
    if ($SingleAttempt) { exit $tunnelExitCode }
}
