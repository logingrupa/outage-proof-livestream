# ControlFlag.psm1
# Sole owner of the {desired: stopped|stopped-now|streaming} control flag -- the seam between an
# explicit operator command (start.ps1 / stop.ps1, and Phase 5's dashboard Start
# button) and supervisor.ps1's run loop. Persisted atomically via
# write-temp-then-rename, exactly as OffsetStore.psm1 persists the byte offset (D-08).
#
# TWO QUESTIONS, OPPOSITE SAFE ANSWERS. This module answers two different questions
# about the same file, and an unreadable file must answer them differently. The default
# follows the QUESTION, not the file:
#
#   Get-PusherDesiredState        -- "may the supervisor START streaming?"
#                                    unreadable => NO. Streaming to a live audience
#                                    unattended, with nobody in the room, is the
#                                    unrecoverable mistake.
#   Test-PusherExplicitStopRequested -- "did the operator ask a RUNNING pusher to stop?"
#                                    unreadable => NO SIGNAL, keep streaming. Ending a
#                                    live church service because a file was momentarily
#                                    unreadable is unrecoverable content loss; a stop
#                                    that does not take is recoverable (press Stop
#                                    again, or Cut). Never end a live service on the
#                                    strength of a parse error.
#
# Both are therefore biased AWAY from the irreversible outcome, which is why they point
# in opposite directions -- and why they must never be collapsed into one function.
# Get-PusherDesiredState's 'stopped' default is itself the deliberate inverse of
# OffsetStore's re-send bias: an offset that cannot be trusted is resolved toward
# sending bytes again, because the cost of being wrong there is only duplicate bytes.
# Neither reader ever throws on untrusted persisted input (ASVS V5).
#
# WHY BOTH READERS ARE SILENT (no Write-Log on any fallback path, unlike the loud
# Restore-PusherOffset they otherwise mirror): the supervisor polls
# Get-PusherDesiredState once per second for the entire time the machine is idle --
# i.e. all week between services -- and the pusher polls
# Test-PusherExplicitStopRequested on every tick of its hot loop for the whole
# service. A single Write-Log on the missing-or-corrupt path would emit ~86,000 lines
# per idle day, blowing the bounded log budget (D-14/SVC-03) and rotating the pusher's
# real diagnostic history off disk. Loudness for this value is owned by the callers
# instead, and only for TRANSITIONS: supervisor.ps1 logs desired-state changes (once
# per change, not once per poll), pusher.ps1 logs the one Streaming -> Draining
# transition an explicit stop causes, and Set-PusherDesiredState below logs every write.
# A corrupt control file is also self-healing -- the operator's next Start writes a
# valid file over it atomically.
#
# 'stopped' is Finish: send everything, then exit. 'stopped-now' is Stop now: YouTube must
# not play the rest. Only RELAY_PROTOCOL=confirmed can carry out Stop now; for the older
# transports it is an ordinary stop.
#
# Exports: Get-PusherDesiredState, Test-PusherExplicitStopRequested,
#          Get-PusherOperatorRequest, Read-PusherControlSnapshot,
#          Test-PusherLaunchWanted, Set-PusherDesiredState,
#          Set-PusherDesiredStateIfUnchanged, Request-PusherFinish,
#          Get-PusherControlFilePath

Set-StrictMode -Version Latest

# Import the logger explicitly (WR-02, OffsetStore parity): Set-PusherDesiredState
# calls Write-Log, so relying on the caller to have imported Logging would turn a
# CommandNotFoundException loose on the operator's Start command. Deliberately NOT
# -Force: a re-import would reset Logging's already-configured LogDirectory back to
# its module default, redirecting an in-flight service's logs mid-run.
Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryMarkers.psm1')

$script:DesiredStateStopped = 'stopped'
$script:DesiredStateStoppedNow = 'stopped-now'
$script:DesiredStateStreaming = 'streaming'
$script:LockMaximumAttempts = 100
$script:MoveMaximumAttempts = 5
$script:WriteRetryDelayMilliseconds = 20

function Get-PusherControlFilePath {
    <#
    .SYNOPSIS
    The one place the control flag's on-disk location is decided:
    <ScriptRoot>/state/control.json, alongside the existing state/offset.json and
    state/logs. supervisor.ps1, start.ps1 and stop.ps1 all resolve the path through
    here rather than each repeating the literal -- three copies of a path literal is
    three chances for the operator's Start button to write a file the supervisor
    never reads.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $ScriptRoot
    )

    return (Join-Path $ScriptRoot 'state/control.json')
}

function Read-PusherControlSnapshot {
    <#
    .SYNOPSIS
    One read of the control file, so that the request and its token always belong together.
    Never throws, never logs (see the module header for both).

    .OUTPUTS
    PSCustomObject: Token identifies this exact write, for Set-PusherDesiredStateIfUnchanged
    ('' = no file, $null = could not be read just now). Request is 'streaming', 'stopped' or
    'stopped-now', or $null when the file says nothing recognisable.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath
    )

    try {
        # .NET resolves relative paths against the process directory (WR-03).
        $absoluteControlFilePath = [System.IO.Path]::GetFullPath($ControlFilePath)
        if (-not [System.IO.File]::Exists($absoluteControlFilePath)) { return [pscustomobject]@{ Token = ''; Request = $null } }
        $controlText = [System.IO.File]::ReadAllText($absoluteControlFilePath)
    } catch {
        return [pscustomobject]@{ Token = $null; Request = $null }
    }
    return [pscustomobject]@{ Token = $controlText; Request = ConvertTo-OperatorRequest -ControlText $controlText }
}

function ConvertTo-OperatorRequest {
    <#
    .SYNOPSIS
    Private: the request in the control file's text, or $null for anything not positively
    recognised: empty, corrupt, no `desired`, or a `desired` that is a list or an object.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $ControlText)

    try {
        $desiredProperty = ($ControlText | ConvertFrom-Json).PSObject.Properties['desired']
    } catch {
        return $null   # corrupt text is no signal; the callers choose the safe answer
    }
    if (-not $desiredProperty -or $desiredProperty.Value -isnot [string]) { return $null }
    if ($desiredProperty.Value -notin @($script:DesiredStateStreaming, $script:DesiredStateStopped, $script:DesiredStateStoppedNow)) { return $null }
    return $desiredProperty.Value
}

function Get-PusherDesiredState {
    <#
    .SYNOPSIS
    Answers "may the supervisor START streaming?". Returns 'streaming' ONLY when the
    file exists, parses as JSON, and carries a `desired` property whose value is
    exactly 'streaming'. Every other outcome -- no file (a fresh boot), empty file,
    corrupt JSON, no `desired` property, an unrecognised value -- returns 'stopped',
    because starting an unattended stream to a live audience is the unrecoverable
    mistake (module header). Never throws, never logs.

    .OUTPUTS
    String: 'stopped' or 'streaming'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath
    )

    $request = (Read-PusherControlSnapshot -ControlFilePath $ControlFilePath).Request
    if ($request -eq $script:DesiredStateStreaming) {
        return $script:DesiredStateStreaming
    }
    return $script:DesiredStateStopped
}

function Test-PusherExplicitStopRequested {
    <#
    .SYNOPSIS
    Answers the OTHER question: "did the operator ask a RUNNING pusher to stop?".
    Returns $true ONLY when the control file exists, parses, and explicitly says
    desired='stopped' or 'stopped-now'. Missing file, empty file, corrupt JSON, absent property,
    unrecognised value, or any read error all return $false -- NO SIGNAL, keep
    streaming. Never throws, never logs.

    This is NOT `(Get-PusherDesiredState -eq 'stopped')`, and the difference is the
    whole reason the function exists. That expression would read a missing or corrupt
    file as an operator stop, which would (a) end a live church service on the
    strength of a parse error, and (b) make every existing integration test -- and any
    hand-run pusher.ps1, none of which have a control file -- drain and exit 0 the
    instant they started, turning the suite green for entirely the wrong reason.
    Silence is not a stop.

    .OUTPUTS
    Bool.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath
    )

    $operatorRequest = Get-PusherOperatorRequest -ControlFilePath $ControlFilePath
    return $operatorRequest -in @($script:DesiredStateStopped, $script:DesiredStateStoppedNow)
}

function Get-PusherOperatorRequest {
    <#
    .SYNOPSIS
    What the operator last asked for, exactly: 'streaming', 'stopped' or 'stopped-now', or
    $null when the file says nothing recognisable. $null is no signal, never a stop.
    Never throws, never logs.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath
    )

    return (Read-PusherControlSnapshot -ControlFilePath $ControlFilePath).Request
}

function Test-PusherLaunchWanted {
    <#
    .SYNOPSIS
    $true when a pusher is needed: to stream, to deliver a Stop now, or to go on with a
    Finish whose pusher died. Stop now matters after Finish: the pusher has exited while
    YouTube still plays the buffer, so somebody must start one to tell the VPS. Only RELAY_PROTOCOL=confirmed can
    do that; the older transports would send the backlog instead.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath,
        [AllowEmptyString()] [string] $RelayProtocol = ''
    )

    if ((Get-PusherDesiredState -ControlFilePath $ControlFilePath) -eq 'streaming') { return $true }
    if ($RelayProtocol -ne 'confirmed') { return $false }

    $operatorRequest = Get-PusherOperatorRequest -ControlFilePath $ControlFilePath
    if ($operatorRequest -eq 'stopped-now') { return $true }
    return $operatorRequest -eq 'stopped' -and (Test-DeliveryMarker -StateDirectory (Split-Path -Parent $ControlFilePath) -Kind FinishPending)
}

function Enter-ControlFileLock {
    <#
    .SYNOPSIS
    Private: makes the caller the only writer of the control file until the returned stream
    is disposed. The lock is the open handle, which Windows closes with its process; a lock
    file left on the disk blocks nobody.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param([Parameter(Mandatory)] [string] $ControlFilePath)

    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $ControlFilePath)) | Out-Null
    foreach ($attempt in 1..$script:LockMaximumAttempts) {
        try {
            return [System.IO.FileStream]::new("$ControlFilePath.lock", 'OpenOrCreate', 'ReadWrite', 'None', 1, 'DeleteOnClose')
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            $lastFailure = $_
        }
        Start-Sleep -Milliseconds $script:WriteRetryDelayMilliseconds
    }
    throw $lastFailure
}

function Write-ControlFile {
    <#
    .SYNOPSIS
    Private: replaces the control file atomically. The caller holds the lock. The revision
    makes every write distinguishable, so pressing Start twice counts as two writes.

    The rename can fail for a moment while a virus scanner or indexer holds the file, so it
    is tried again. When it keeps failing, the previous file is intact and this throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath,
        [Parameter(Mandatory)] [string] $DesiredState
    )

    $temporaryPath = Join-Path (Split-Path -Parent $ControlFilePath) ("control.{0}.tmp" -f [Guid]::NewGuid())
    $payload = [ordered]@{ desired = $DesiredState; revision = [Guid]::NewGuid().ToString('N') } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($temporaryPath, $payload)
    foreach ($attempt in 1..$script:MoveMaximumAttempts) {
        try {
            [System.IO.File]::Move($temporaryPath, $ControlFilePath, $true)
            Write-Log -Level Info -Message "Desired state set to '$DesiredState' in '$ControlFilePath'"
            return
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            $lastFailure = $_
        }
        Start-Sleep -Milliseconds $script:WriteRetryDelayMilliseconds
    }
    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    throw $lastFailure
}

function Set-PusherDesiredState {
    <#
    .SYNOPSIS
    An operator command: persists {desired} to ControlFilePath whatever it said before.
    Atomic: writes a temp file in the same
    directory, then renames it over the final path with the single-syscall atomic
    replace [System.IO.File]::Move(src, dst, overwrite:$true) (MoveFileEx +
    MOVEFILE_REPLACE_EXISTING) -- unlike Move-Item -Force, which is delete-then-move
    with a crash window in which no control file exists. Reuses Save-PusherOffset's
    exact discipline (OffsetStore.psm1) because the failure mode is the same: the
    supervisor may read this file at any instant, and must never see a half-written
    one (D-08, CR-04).

    ValidateSet rejects an unrecognised state at parameter-binding time, BEFORE the
    body runs -- so a bad value never creates a directory, never writes a temp file,
    and never touches the previous good control file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath,
        [Parameter(Mandatory)] [ValidateSet('stopped', 'stopped-now', 'streaming')] [string] $DesiredState
    )

    $absoluteControlFilePath = [System.IO.Path]::GetFullPath($ControlFilePath)
    $lock = Enter-ControlFileLock -ControlFilePath $absoluteControlFilePath
    try {
        Write-ControlFile -ControlFilePath $absoluteControlFilePath -DesiredState $DesiredState
    } finally {
        $lock.Dispose()
    }
}

function Request-PusherFinish {
    <#
    .SYNOPSIS
    The operator's Finish, for stop.ps1 and the dashboard. When a service was running it also
    marks the Finish as pending, before it changes the flag: the pusher may have crashed a
    moment ago, and then only the marker makes the supervisor start one to send the rest.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $ControlFilePath)

    if ((Get-PusherOperatorRequest -ControlFilePath $ControlFilePath) -eq $script:DesiredStateStreaming) {
        Set-DeliveryMarker -StateDirectory (Split-Path -Parent $ControlFilePath) -Kind FinishPending
    }
    Set-PusherDesiredState -ControlFilePath $ControlFilePath -DesiredState $script:DesiredStateStopped
}

function Set-PusherDesiredStateIfUnchanged {
    <#
    .SYNOPSIS
    For a program that ends a phase: changes the flag only if it is still the very write that
    ExpectedToken came from (Read-PusherControlSnapshot). An operator command given in the
    meantime therefore always wins, also when it repeats the old value.

    .OUTPUTS
    Bool: $true when the flag was changed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ExpectedToken,
        [Parameter(Mandatory)] [ValidateSet('stopped', 'stopped-now', 'streaming')] [string] $DesiredState
    )

    $absoluteControlFilePath = [System.IO.Path]::GetFullPath($ControlFilePath)
    $lock = Enter-ControlFileLock -ControlFilePath $absoluteControlFilePath
    try {
        $currentToken = (Read-PusherControlSnapshot -ControlFilePath $absoluteControlFilePath).Token
        if ($null -eq $currentToken -or $currentToken -cne $ExpectedToken) { return $false }
        Write-ControlFile -ControlFilePath $absoluteControlFilePath -DesiredState $DesiredState
        return $true
    } finally {
        $lock.Dispose()
    }
}

Export-ModuleMember -Function Request-PusherFinish, Test-PusherLaunchWanted, Get-PusherDesiredState, Test-PusherExplicitStopRequested, Get-PusherOperatorRequest, Read-PusherControlSnapshot, Set-PusherDesiredState, Set-PusherDesiredStateIfUnchanged, Get-PusherControlFilePath
