<#
.SYNOPSIS
Operator command "Skip to live": drops what the VPS does not have yet and goes on from the live
edge of the recording.

.DESCRIPTION
YouTube still plays what the VPS already has; to stop that too, use Stop now (stop.ps1 -Now).
The recording on disk is never touched.

The skip request is written first, then the pusher is killed. The supervisor starts it again and
the new one finds the request.

Functions are defined at top level (not wrapped in a module) so tests/Cut.Tests.ps1
can dot-source this file and mock Stop-PusherProcesses without killing anything real
-- the same convention install.ps1 and supervisor.ps1 already use. Invoke-Cut runs
only when this script is executed directly: see the guard at the bottom.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deliberately NOT -Force (supervisor.ps1 parity): dot-sourcing this file must not
# reset an already-configured Logging module back to its default log directory.
Import-Module (Join-Path $PSScriptRoot 'lib/Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib/ControlFlag.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib/PusherProcess.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib/DeliveryMarkers.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib/SupervisorSingleInstance.psm1')

function Test-PusherGone {
    <#
    .SYNOPSIS
    Waits up to 5 s for the killed pusher to let go of its per-install mutex. $false means a
    pusher still runs: a non-elevated console cannot see or kill one started by the task.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [string] $ScriptRoot)

    $mutexName = Get-SupervisorSingleInstanceMutexName -ScriptRoot $ScriptRoot -Role 'Pusher'
    foreach ($attempt in 1..100) {
        if (-not (Test-SingleInstanceMutexHeld -MutexName $mutexName)) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

function Invoke-Cut {
    <#
    .SYNOPSIS
    The request is written before the kill and the
    control flag never says 'stopped', so no failure in here can end the stream: the
    supervisor relaunches the pusher, which finds the request.

    If a pusher survives, the request is withdrawn. Left behind, it would throw away unsent
    video at some later restart.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ControlFilePath,
        [Parameter(Mandatory)] [string] $ScriptRoot
    )

    $stateDirectory = Join-Path $ScriptRoot 'state'
    $isPusherGone = $false
    try {
        Set-DeliveryMarker -StateDirectory $stateDirectory -Kind SkipToLive
        Set-PusherDesiredState -ControlFilePath $ControlFilePath -DesiredState 'streaming'
        Stop-PusherProcesses -ScriptRoot $ScriptRoot | Out-Null
        $isPusherGone = Test-PusherGone -ScriptRoot $ScriptRoot
    } finally {
        if (-not $isPusherGone) { Clear-DeliveryMarker -StateDirectory $stateDirectory -Kind SkipToLive }
    }
    if (-not $isPusherGone) { throw 'Skip to live failed: the pusher could not be stopped. Nothing was skipped and it keeps sending. Use the dashboard or an elevated console.' }

    Write-Log -Level Warning -Message 'Skip to live: the unsent part is dropped, the supervisor starts the pusher again at the live edge.'
}

function Stop-PusherProcesses {
    <#
    .SYNOPSIS
    Kills every running pusher.ps1 process launched out of ScriptRoot and returns how
    many were killed. Isolated into its own function as the testability seam: Pester
    mocks this so every branch of Invoke-Cut can be driven without killing a real
    process (and so the flag-before-kill ORDER can be asserted from inside the kill).

    The process list comes from lib/PusherProcess.psm1's Get-RunningPusherProcesses --
    that module is the single owner of what counts as "a pusher process" (full
    command-line match, ordinal Contains, never -like); see its header for the reasoning
    this function used to carry alone. This function owns everything that is about
    KILLING, not matching.

    Killing the pusher orphans its ffmpeg child, whose stdin pipe then closes -- ffmpeg
    sees EOF, flushes what it already holds (well under a second at the configured SRT
    latency) and exits on its own. That is both correct and desirable: the stream ends
    on a whole TS packet rather than a torn one.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)] [string] $ScriptRoot
    )

    $pusherProcesses = Get-RunningPusherProcesses -ScriptRoot $ScriptRoot

    $killedCount = 0
    foreach ($pusherProcess in $pusherProcesses) {
        # -ErrorAction SilentlyContinue: the pusher may have exited between the
        # enumeration above and this kill (it is being cut precisely because things are
        # moving), and a cut that throws on an already-dead process would leave the
        # operator staring at a red error for the outcome they asked for.
        Stop-Process -Id $pusherProcess.ProcessId -Force -ErrorAction SilentlyContinue
        $killedCount++
        Write-Log -Level Warning -Message "Cut: killed pusher process $($pusherProcess.ProcessId) -- the un-sent backlog is abandoned, the recording file and the persisted offset are untouched"
    }

    return $killedCount
}

# Only run the real cut when this script is invoked directly -- when dot-sourced
# (tests/Cut.Tests.ps1's `. $script:CutScriptPath`), every function above is defined
# and mockable, but nothing runs, kills, or exits. This guard is cut.ps1's single
# process edge -- the one place a real cut starts, exactly as supervisor.ps1's and install.ps1's bottom guards do.
if ($MyInvocation.InvocationName -ne '.') {
    Set-LogDirectory -Path (Join-Path $PSScriptRoot 'state/logs')
    Invoke-Cut -ControlFilePath (Get-PusherControlFilePath -ScriptRoot $PSScriptRoot) -ScriptRoot $PSScriptRoot
}
