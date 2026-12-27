# YoutubeReconnect.psm1
# The dashboard's per-channel "reconnect YouTube" action (quick task 261101-yrc): restart
# ONE VPS YouTube reader unit (`smooth-youtube@<channel>.service`) so that channel gets a
# fresh ffmpeg and a fresh RTMPS session, warm-resumed from its saved byte offset. That
# channel's viewers see a stall of a few seconds; the other channel is not touched.
#
# WHY (runs/2026-11-01-lv-jerky-audio/NOTES.md): YouTube scrambled the LV channel's audio
# inside one RTMPS session while RU stayed clean and every byte we sent was identical for
# both. `systemctl restart smooth-youtube@lv` fixed it, but that took a shell on the VPS.
# The 2026-09-06 robotic-audio incident was fixed the same way.
#
# WHAT THIS MODULE DECIDES (pure, no I/O, tested with plain inputs):
#   - Resolve-YoutubeReconnectChannel: the request only SELECTS a channel from
#     lib/SmoothRelayUnits.psm1's literal list (ordinal compare). The unit name that
#     reaches the VPS is always that list's literal, never request text (D-02).
#   - Get-MissingVpsSshSettingNames: which PROBE_VPS_SSH_* settings are blank (D-05).
#   - Get-YoutubeReconnectCooldownDecision: the 30 s per-channel cooldown (D-06).
#   - New-YoutubeReconnectSshArguments: the ssh argument array (D-04).
#   - ConvertTo-YoutubeReconnectOutcome: ssh result -> success or a short, safe error (D-07).
# WHAT IT DOES (the thin edge):
#   - Request-YoutubeReconnectSlot: per-channel last-accepted time, held in this
#     module's script scope for the dashboard runspace's lifetime (a supervisor bounce
#     resets it, which only ever makes a reconnect available sooner).
#   - Invoke-YoutubeReaderRestart: one call to lib/SshCommand.psm1's Invoke-SshCommand,
#     the same windowless, hard-timeout-killed ssh.exe seam the read-only vps-relay probe
#     uses (D-03). This module never builds a process itself.
#
# REMOTE COMMAND (D-04): `systemctl restart <unit> && systemctl is-active <unit>`. The
# `&&` is load-bearing: with `;` a refused restart would still run `is-active`, which
# prints `active` for the untouched old instance and exits 0 -- a success that never
# happened. With `&&` the ssh exit code is the restart's own failure code.
#
# NO LOGGING HERE: lib/Dashboard.psm1's handler arm owns the Warning/Info/Error lines
# (D-09), so the log names one place. Nothing this module returns carries the ssh host,
# user or key path, and remote output is reduced to a validated systemd state token.
#
# Exports: Resolve-YoutubeReconnectChannel, Get-ReconnectableChannelIds, Get-MissingVpsSshSettingNames,
#          Get-YoutubeReconnectCooldownDecision, Request-YoutubeReconnectSlot,
#          New-YoutubeReconnectSshArguments, ConvertTo-YoutubeReconnectOutcome,
#          Invoke-YoutubeReaderRestart

Set-StrictMode -Version Latest

# D-02: the one unit list (shared with probes/vps.psm1). D-03: the one ssh.exe seam
# (shared with probes/vps.psm1). Neither imports anything nor has import side effects.
Import-Module (Join-Path $PSScriptRoot 'SmoothRelayUnits.psm1')
Import-Module (Join-Path $PSScriptRoot 'SshCommand.psm1')

# D-06: one accepted reconnect per channel per 30 s. Long enough that a double click, or
# an impatient retry while the first restart is still settling, never bounces the same
# channel twice; short enough that a genuinely failed attempt can be retried quickly.
$script:YoutubeReconnectCooldownSeconds = 30

# D-04: the TCP-connect bound handed to ssh (-o ConnectTimeout), the same value the
# probe's SSH leg uses ($script:DefaultSshConnectTimeoutSeconds in probes/vps.psm1).
$script:YoutubeReconnectSshConnectTimeoutSeconds = 5

# D-04/D-10: the hard ceiling on the whole ssh.exe run, after which Invoke-SshCommand kills
# it. The dashboard listener is single-threaded, so this is also the worst-case stall of
# every /api/stats poll queued behind a reconnect. Typical runs take 1-3 s (ssh connect
# plus a reader restart that warm-resumes from its saved offset).
$script:YoutubeReconnectHardTimeoutMilliseconds = 15000

# D-07: ssh's own exit code when it could not connect or authenticate (OpenSSH convention).
$script:SshConnectionFailureExitCode = 255

# D-07: the systemd state vocabulary (active, inactive, failed, activating, deactivating,
# reloading, ...). Anything else from the VPS is reported as 'unrecognised', never echoed.
$script:SystemdStateTokenPattern = '^[a-z-]+$'
$script:UnrecognisedStateToken = 'unrecognised'
$script:YoutubeReconnectDetailMaximumLength = 200

# D-05: the three settings an ssh call cannot run without, mapped to the .env keys an
# operator would set (lib/Config.psm1 schema). PROBE_VPS_SSH_PORT always has a schema
# default, so it is never "missing".
$script:VpsSshSettingEnvKeyByPropertyName = [ordered]@{
    ProbeVpsSshHost    = 'PROBE_VPS_SSH_HOST'
    ProbeVpsSshUser    = 'PROBE_VPS_SSH_USER'
    ProbeVpsSshKeyPath = 'PROBE_VPS_SSH_KEYPATH'
}

# D-06: ChannelId -> monotonic seconds (lib/Clock.psm1 origin) of the last ACCEPTED request.
$script:LastAcceptedMonotonicSecondsByChannelId = @{}

function Resolve-YoutubeReconnectChannel {
    <#
    .SYNOPSIS
    Pure (D-02): maps the channel id a request asked for onto the literal channel list
    from lib/SmoothRelayUnits.psm1. Ordinal, case-sensitive compare -- 'LV', ' lv' or
    'lv; reboot' are simply not channels. The returned UnitName is the list's own
    literal, which is the only unit name that may ever reach the VPS.

    .OUTPUTS
    PSCustomObject{ChannelId; UnitName}, or $null when the request names no known channel.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [string] $RequestedChannelId
    )

    if ([string]::IsNullOrEmpty($RequestedChannelId)) { return $null }

    foreach ($youtubeChannel in (Get-SmoothRelayYoutubeChannels)) {
        if ([string]::Equals($youtubeChannel.ChannelId, $RequestedChannelId, [System.StringComparison]::Ordinal)) {
            return $youtubeChannel
        }
    }
    return $null
}

function Get-MissingVpsSshSettingNames {
    <#
    .SYNOPSIS
    Pure (D-05): the .env keys among PROBE_VPS_SSH_HOST / _USER / _KEYPATH whose value is
    blank or whitespace on the given config, in that fixed order. StrictMode-safe: a
    config object lacking a property counts that setting as missing rather than throwing.
    Mirrors probes/vps.psm1's Test-VpsSshLegConfigured, but names WHICH key is missing so
    the operator is told exactly what to set.

    .OUTPUTS
    string[] -- empty (never $null) when all three are set.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] $Config
    )

    $missingSettingNames = [System.Collections.Generic.List[string]]::new()
    foreach ($propertyName in $script:VpsSshSettingEnvKeyByPropertyName.Keys) {
        $settingProperty = $Config.PSObject.Properties[$propertyName]
        $settingValue = if ($null -ne $settingProperty) { [string] $settingProperty.Value } else { '' }
        if ([string]::IsNullOrWhiteSpace($settingValue)) {
            $missingSettingNames.Add($script:VpsSshSettingEnvKeyByPropertyName[$propertyName])
        }
    }
    return , $missingSettingNames.ToArray()
}

function Get-ReconnectableChannelIds {
    <#
    .SYNOPSIS
    Pure: the channels the dashboard may offer a reconnect for. Empty without the VPS admin
    connection, because every attempt would be refused.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] $Config)

    if ((Get-MissingVpsSshSettingNames -Config $Config).Count -gt 0) { return , [string[]] @() }
    return , [string[]] @((Get-SmoothRelayYoutubeChannels).ChannelId)
}

function Get-YoutubeReconnectCooldownDecision {
    <#
    .SYNOPSIS
    Pure (D-06): may a reconnect for one channel be accepted now? Allowed when the channel
    was never accepted before, or when at least CooldownSeconds have passed since its last
    ACCEPTED request. SecondsRemaining is rounded UP (so it never reads 0 while still
    refusing) and never exceeds CooldownSeconds. The caller passes "now" from
    lib/Clock.psm1's Get-MonotonicSeconds; this function never reads a clock.

    .OUTPUTS
    PSCustomObject{Allowed (bool); SecondsRemaining (int, 0 when allowed); CooldownSeconds}.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [double] $NowMonotonicSeconds,
        [Parameter(Mandatory)] [AllowNull()] $LastAcceptedMonotonicSeconds,
        [Parameter(Mandatory)] [double] $CooldownSeconds
    )

    if ($null -eq $LastAcceptedMonotonicSeconds) {
        return [pscustomobject]@{ Allowed = $true; SecondsRemaining = 0; CooldownSeconds = $CooldownSeconds }
    }

    $elapsedSeconds = $NowMonotonicSeconds - [double] $LastAcceptedMonotonicSeconds
    if ($elapsedSeconds -ge $CooldownSeconds) {
        return [pscustomobject]@{ Allowed = $true; SecondsRemaining = 0; CooldownSeconds = $CooldownSeconds }
    }

    $secondsRemaining = [int] [Math]::Min($CooldownSeconds, [Math]::Ceiling($CooldownSeconds - $elapsedSeconds))
    return [pscustomobject]@{ Allowed = $false; SecondsRemaining = $secondsRemaining; CooldownSeconds = $CooldownSeconds }
}

function Request-YoutubeReconnectSlot {
    <#
    .SYNOPSIS
    Edge (D-06): applies Get-YoutubeReconnectCooldownDecision to one channel's state and,
    ONLY when allowed, records NowMonotonicSeconds as that channel's last acceptance. The
    caller asks for a slot after the 400/503 gates and before the ssh call, so a failed or
    timed-out attempt also starts the window: a timed-out ssh may still have restarted the
    unit on the VPS, and an immediate retry would bounce that channel twice. A refused
    request never moves the window. The dashboard listener is single-threaded, so the
    check and the record cannot interleave with another request.

    .OUTPUTS
    The decision object from Get-YoutubeReconnectCooldownDecision.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $ChannelId,
        [Parameter(Mandatory)] [double] $NowMonotonicSeconds
    )

    $lastAcceptedMonotonicSeconds = $null
    if ($script:LastAcceptedMonotonicSecondsByChannelId.ContainsKey($ChannelId)) {
        $lastAcceptedMonotonicSeconds = $script:LastAcceptedMonotonicSecondsByChannelId[$ChannelId]
    }

    $decision = Get-YoutubeReconnectCooldownDecision -NowMonotonicSeconds $NowMonotonicSeconds `
        -LastAcceptedMonotonicSeconds $lastAcceptedMonotonicSeconds -CooldownSeconds $script:YoutubeReconnectCooldownSeconds

    if ($decision.Allowed) {
        $script:LastAcceptedMonotonicSecondsByChannelId[$ChannelId] = $NowMonotonicSeconds
    }
    return $decision
}

function Test-YoutubeChannelUnitName {
    <#
    .SYNOPSIS
    Private (never exported): true only when UnitName is, ordinally, one of the YouTube
    channel unit literals from lib/SmoothRelayUnits.psm1.

    .OUTPUTS
    Bool.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $UnitName
    )

    foreach ($youtubeChannel in (Get-SmoothRelayYoutubeChannels)) {
        if ([string]::Equals($youtubeChannel.UnitName, $UnitName, [System.StringComparison]::Ordinal)) {
            return $true
        }
    }
    return $false
}

function New-YoutubeReconnectSshArguments {
    <#
    .SYNOPSIS
    Pure (D-04): the ssh.exe argument ARRAY for one reader restart, in exactly the shape
    probes/vps.psm1's Test-SmoothRelayHealth uses: -o BatchMode=yes (fail fast, never
    prompt), -o ConnectTimeout, -o StrictHostKeyChecking=accept-new, -i <key>, -p <port>,
    then a '--' end-of-options separator BEFORE the positional user@host, so a .env host
    beginning with '-' (e.g. a fake -oProxyCommand=...) can never be parsed as an ssh
    option. Each value is its own element of ProcessStartInfo.ArgumentList -- no shell
    joins them on this side.

    The remote command is built from UnitName only, and UnitName must be one of the
    YouTube channel unit literals from lib/SmoothRelayUnits.psm1 -- anything else throws
    (an assertion at the trust boundary; the dashboard handler turns it into a 500).

    .OUTPUTS
    string[] -- the argument array, remote command last.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string] $SshHost,
        [Parameter(Mandatory)] [string] $SshUser,
        [Parameter(Mandatory)] [string] $SshKeyPath,
        [Parameter(Mandatory)] [int] $SshPort,
        [Parameter(Mandatory)] [string] $UnitName,
        [int] $ConnectTimeoutSeconds = $script:YoutubeReconnectSshConnectTimeoutSeconds
    )

    if (-not (Test-YoutubeChannelUnitName -UnitName $UnitName)) {
        throw [System.ArgumentException]::new('UnitName is not a YouTube channel unit from lib/SmoothRelayUnits.psm1 -- refusing to build a restart command for it.', 'UnitName')
    }

    $remoteCommand = "systemctl restart $UnitName && systemctl is-active $UnitName"

    return , [string[]] @(
        '-o', 'BatchMode=yes',
        '-o', "ConnectTimeout=$ConnectTimeoutSeconds",
        '-o', 'StrictHostKeyChecking=accept-new',
        '-i', $SshKeyPath,
        '-p', "$SshPort",
        '--',
        "$SshUser@$SshHost",
        $remoteCommand
    )
}

function Get-OptionalPropertyValue {
    <#
    .SYNOPSIS
    Private (never exported): StrictMode-safe property read -- $null when the object is
    $null or lacks the property, never a PropertyNotFound exception.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()] $InputObject,
        [Parameter(Mandatory)] [string] $PropertyName
    )

    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$PropertyName]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function ConvertTo-SystemdStateToken {
    <#
    .SYNOPSIS
    Private (never exported), D-07: the unit state `systemctl is-active` printed -- the
    LAST non-blank stdout line, trimmed -- accepted only when it matches the systemd
    state vocabulary ($script:SystemdStateTokenPattern), else 'unrecognised'. Remote text
    crosses onto the church PC here, so nothing else from it is ever kept.

    .OUTPUTS
    String, or $null when there was no output at all.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()] $OutputLines
    )

    $nonBlankLines = @($OutputLines | Where-Object { $null -ne $_ -and ([string] $_).Trim().Length -gt 0 })
    if ($nonBlankLines.Count -eq 0) { return $null }

    $lastLine = ([string] $nonBlankLines[-1]).Trim()
    if ($lastLine -cmatch $script:SystemdStateTokenPattern) { return $lastLine }
    return $script:UnrecognisedStateToken
}

function New-YoutubeReconnectOutcome {
    <#
    .SYNOPSIS
    Private (never exported): the one shape every ConvertTo-YoutubeReconnectOutcome branch
    returns, with Detail capped at $script:YoutubeReconnectDetailMaximumLength characters.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [bool] $Succeeded,
        [AllowNull()] [string] $UnitState,
        [AllowNull()] [string] $ErrorMessage,
        [AllowNull()] [string] $Detail
    )

    $boundedDetail = $Detail
    if ($Detail.Length -gt $script:YoutubeReconnectDetailMaximumLength) {
        $boundedDetail = $Detail.Substring(0, $script:YoutubeReconnectDetailMaximumLength - 3) + '...'
    }

    return [pscustomobject]@{
        Succeeded = $Succeeded
        UnitState = if ([string]::IsNullOrEmpty($UnitState)) { $null } else { $UnitState }
        Error     = if ([string]::IsNullOrEmpty($ErrorMessage)) { $null } else { $ErrorMessage }
        Detail    = if ([string]::IsNullOrEmpty($boundedDetail)) { $null } else { $boundedDetail }
    }
}

function ConvertTo-YoutubeReconnectOutcome {
    <#
    .SYNOPSIS
    Pure (D-07): turns Invoke-SshCommand's result into an operator-facing outcome. First
    match wins:
      1. Detail set (ssh.exe never started)    -> failure, "could not start ssh.exe"
      2. TimedOut (killed after the hard bound) -> failure, "may still complete" -- killing
         the local ssh.exe does not cancel a restart the VPS already began
      3. no ExitCode                            -> failure (never assume success)
      4. exit 255                               -> failure, could not connect or log in
      5. other non-zero exit, no systemd state  -> failure, restart did not complete
      6. non-zero exit, or state not 'active'   -> failure, restarted but not active
      7. otherwise                              -> success, UnitState 'active'
    Branch 6 also covers a non-zero exit that came WITH a systemd state token: because of
    the `&&`, `is-active` only printed that token after `systemctl restart` exited 0, so
    the channel WAS bounced (its viewers saw the stall) and the reader is now failing to
    stay up -- e.g. 'activating' (auto-restart loop) or 'failed', exit 3. Telling the
    operator "did not complete" there would hide that the reader cannot stay connected.
    Error is a short sentence for the operator; Detail carries the exit code and the
    validated state token, capped at 200 characters. Never the host, user or key path.

    .OUTPUTS
    PSCustomObject{Succeeded; UnitState; Error; Detail}.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] $SshResult
    )

    $startFailureDetail = Get-OptionalPropertyValue -InputObject $SshResult -PropertyName 'Detail'
    if (-not [string]::IsNullOrEmpty($startFailureDetail)) {
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $null `
            -ErrorMessage 'could not start ssh.exe on this PC' -Detail $startFailureDetail
    }

    if ([bool] (Get-OptionalPropertyValue -InputObject $SshResult -PropertyName 'TimedOut')) {
        $hardTimeoutSeconds = [int] ($script:YoutubeReconnectHardTimeoutMilliseconds / 1000)
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $null `
            -ErrorMessage "the VPS did not answer within $hardTimeoutSeconds s -- the restart may still complete; check the YouTube status on this page before trying again" `
            -Detail "ssh was stopped after $($script:YoutubeReconnectHardTimeoutMilliseconds) ms"
    }

    $unitState = ConvertTo-SystemdStateToken -OutputLines (Get-OptionalPropertyValue -InputObject $SshResult -PropertyName 'OutputLines')
    $unitStateText = if ($null -ne $unitState) { $unitState } else { 'none reported' }
    $exitCode = Get-OptionalPropertyValue -InputObject $SshResult -PropertyName 'ExitCode'

    if ($null -eq $exitCode) {
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $unitState `
            -ErrorMessage 'ssh finished without reporting an exit code' -Detail "unit state: $unitStateText"
    }

    if ($exitCode -eq $script:SshConnectionFailureExitCode) {
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $unitState `
            -ErrorMessage 'could not connect or log in to the VPS over ssh' -Detail "ssh exit code $exitCode"
    }

    # A recognised state token can only come from `is-active`, which the `&&` runs only
    # after `systemctl restart` exited 0 ('unrecognised' proves nothing either way).
    $isActiveReportedState = ($null -ne $unitState) -and ($unitState -cne $script:UnrecognisedStateToken)
    if ($exitCode -ne 0 -and -not $isActiveReportedState) {
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $unitState `
            -ErrorMessage 'the restart did not complete on the VPS' -Detail "ssh exit code $exitCode; unit state: $unitStateText"
    }

    if ($exitCode -ne 0 -or $unitState -cne 'active') {
        return New-YoutubeReconnectOutcome -Succeeded $false -UnitState $unitState `
            -ErrorMessage 'the YouTube reader was restarted but is not active' -Detail "ssh exit code $exitCode; unit state: $unitStateText"
    }

    return New-YoutubeReconnectOutcome -Succeeded $true -UnitState $unitState -ErrorMessage $null -Detail $null
}

function Invoke-YoutubeReaderRestart {
    <#
    .SYNOPSIS
    Edge (D-03/D-04): restarts one YouTube reader unit on the VPS with ONE call to
    lib/SshCommand.psm1's Invoke-SshCommand -- windowless, hard-killed after
    $script:YoutubeReconnectHardTimeoutMilliseconds -- using the PROBE_VPS_SSH_* settings
    on Config (read by the caller at request time). UnitName must already be resolved
    from the literal channel list (Resolve-YoutubeReconnectChannel); anything else throws
    before ssh.exe is ever started. The caller has already checked that host, user and
    key path are set (Get-MissingVpsSshSettingNames).

    .OUTPUTS
    PSCustomObject{Succeeded; UnitState; Error; Detail} (ConvertTo-YoutubeReconnectOutcome).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $UnitName,
        [Parameter(Mandatory)] $Config
    )

    $sshArguments = New-YoutubeReconnectSshArguments -SshHost $Config.ProbeVpsSshHost -SshUser $Config.ProbeVpsSshUser `
        -SshKeyPath $Config.ProbeVpsSshKeyPath -SshPort $Config.ProbeVpsSshPort -UnitName $UnitName

    $sshResult = Invoke-SshCommand -ArgumentList $sshArguments -HardTimeoutMilliseconds $script:YoutubeReconnectHardTimeoutMilliseconds
    return ConvertTo-YoutubeReconnectOutcome -SshResult $sshResult
}

Export-ModuleMember -Function Get-ReconnectableChannelIds, Resolve-YoutubeReconnectChannel, Get-MissingVpsSshSettingNames, Get-YoutubeReconnectCooldownDecision, Request-YoutubeReconnectSlot, New-YoutubeReconnectSshArguments, ConvertTo-YoutubeReconnectOutcome, Invoke-YoutubeReaderRestart
