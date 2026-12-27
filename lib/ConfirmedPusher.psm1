# ConfirmedPusher.psm1
# The pusher loop for RELAY_PROTOCOL=confirmed (docs/confirmed-delivery-plan.md).
#
# Why this is a second loop and not a branch inside Start-Pusher: the ffmpeg loop treats
# "ffmpeg's stdin took it" as delivered. That one assumption drives its offset commits,
# rotation, drain, resume margins and exit code. Here nothing counts until the VPS confirms
# it. pusher.ps1 therefore picks a loop in one place, and both loops share the same pacing,
# backoff, rotation, stats and control-flag modules. Removing the ffmpeg push later removes
# Start-Pusher and leaves this file as it is.
#
# Position is never guessed: every connection starts with HELLO, and sending resumes at the
# OFFSET the VPS answers. A pusher killed at any instant therefore neither skips nor repeats
# a byte. All state for one run lives in one context object, passed explicitly.
#
# Exports: Start-ConfirmedPusher

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'RecordingDiscovery.psm1')
Import-Module (Join-Path $PSScriptRoot 'ServiceObservation.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStats.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConfirmedDelivery.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentConnection.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentAside.psm1')
Import-Module (Join-Path $PSScriptRoot 'ControlFlag.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryMarkers.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentSending.psm1')
Import-Module (Join-Path $PSScriptRoot 'Playout.psm1')
Import-Module (Join-Path $PSScriptRoot 'StopNow.psm1')

# pusher.ps1's exit-code contract; supervisor.ps1 maps the same numbers.
$script:ExitCodeFinished = 0
$script:ExitCodeUndeliveredBacklog = 3
$script:SlowTaskIntervalSeconds = 1.0

function Update-KnownRecordings {
    <#
    .SYNOPSIS
    Looks for new recordings, and sets old ones aside. After the last FINISH new ones are only
    noted; the playout decides what they mean.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($null -ne $Context.Playout) {
        $newPaths = @(Get-NewRecordingPaths -Context $Context -NewestKnownTicks $Context.Playout.NewestKnownTicks)
        $Context.Playout.HasNewRecording = $newPaths.Count -gt 0
        return
    }
    Move-OldSegmentsAside -Context $Context
    if ($Context.OperatorRequest -in @('stopped', 'stopped-now')) { return }
    Add-DiscoveredRecordings -Context $Context
}

function Invoke-PeriodicTasks {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $nowEpochSeconds = Get-MonotonicSeconds
    if ($nowEpochSeconds -lt $Context.NextFastTaskEpochSeconds) { return }
    $Context.NextFastTaskEpochSeconds = $nowEpochSeconds + ($Context.Settings.PollIntervalMilliseconds / 1000.0)

    Update-OperatorRequest -Context $Context
    if ($nowEpochSeconds -ge $Context.NextSlowTaskEpochSeconds) {
        $Context.NextSlowTaskEpochSeconds = $nowEpochSeconds + $script:SlowTaskIntervalSeconds
        Update-LiveDials -Context $Context
        Update-KnownRecordings -Context $Context
        Update-EndOfService -Context $Context
        Save-ConfirmedProgress -Context $Context
        Save-FinishingProgress -Context $Context
    }
    Update-RecordingGrowth -Context $Context
    Update-ActiveSettled -Context $Context
    Update-FinishingClock -Context $Context
    Publish-DeliveryStats -Context $Context
}

function Test-FinishGaveUp {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Context)

    if ($null -eq $Context.FinishingSinceEpochSeconds) { return $false }
    $waitingSinceEpochSeconds = [Math]::Max($Context.FinishingSinceEpochSeconds, $Context.LastProgressEpochSeconds)
    return ((Get-MonotonicSeconds) - $waitingSinceEpochSeconds) -ge $Context.Settings.FinishMaxDurationSeconds
}

function Invoke-DeliveryStep {
    <#
    .SYNOPSIS
    One step: Stop now, the playout, or the oldest unfinished segment. Returns an exit code
    when the pusher is done, otherwise $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.OperatorRequest -eq 'stopped-now') { return Invoke-StopNow -Context $Context }
    if ($null -ne $Context.Playout) { return Invoke-PlayoutStep -Context $Context }
    if ($Context.DeliveryState.Segments.Count -eq 0) {
        $Context.SleepMilliseconds = $Context.Settings.PollIntervalMilliseconds
        if ($Context.OperatorRequest -ne 'stopped') { return $null }
        if ($Context.DeliveryState.SetAside.Count -gt 0) { return $script:ExitCodeUndeliveredBacklog }
        $Context.TerminalPhase = 'finished'
        return $script:ExitCodeFinished
    }
    if (Test-FinishGaveUp -Context $Context) {
        Write-Log -Level Error -WarningAction Continue -Message "Giving up: the VPS confirmed nothing new for $($Context.Settings.FinishMaxDurationSeconds) s. $($Context.DeliveryState.Segments.Count) recording(s) stay on the list; Start sends the rest."
        return $script:ExitCodeUndeliveredBacklog
    }
    if ($null -eq $Context.Session) {
        $unreadableReason = Start-ActiveSession -Context $Context
        if ($unreadableReason) { Resolve-UnreadableRecording -Context $Context -Reason $unreadableReason }
        return $null
    }

    $isUsable = Update-DeliveryConfirmation -Session $Context.Session
    Confirm-RelayOffset -Context $Context
    Update-ActiveConfirmation -Context $Context
    if (-not $isUsable) {
        Resolve-SessionFailure -Context $Context
        return $null
    }
    if (-not $Context.IsOffsetHandled) { return $null }

    $targetBytes = Get-ActiveTargetBytes -Context $Context
    if ($null -ne $targetBytes -and $Context.Session.ConfirmedBytes -ge $targetBytes) {
        Update-ActiveFinish -Context $Context
        return $null
    }
    Send-NextChunk -Context $Context -TargetBytes $targetBytes
    return $null
}

function Complete-OperatorPhase {
    <#
    .SYNOPSIS
    The pusher wants to exit: sets the control flag to 'stopped', but only if it is still the
    one this pusher acted on. $false means the operator pressed something in the meantime;
    the loop then goes on and reads it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Context)

    try {
        $isPhaseOver = Set-PusherDesiredStateIfUnchanged -ControlFilePath $Context.Settings.ControlFilePath -ExpectedToken $Context.ControlToken -DesiredState 'stopped'
    } catch {
        Write-RepeatedLog -Context $Context -Topic 'control-flag' -Message "Could not write the control flag, trying again: $($_.Exception.Message)"
        return $false
    }
    if ($isPhaseOver) { Clear-DeliveryMarker -StateDirectory $Context.Settings.StateDirectory -Kind FinishPending }
    if ($isPhaseOver) { return $true }

    if ($null -eq $Context.Playout) { $Context.TerminalPhase = $null }
    $Context.NextFastTaskEpochSeconds = 0.0
    return $false
}

function Invoke-LoopRound {
    <#
    .SYNOPSIS
    One round of the loop. Returns the exit code when the pusher may exit, otherwise $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    Invoke-PeriodicTasks -Context $Context
    $exitCode = Invoke-DeliveryStep -Context $Context
    if ($null -ne $exitCode -and (Complete-OperatorPhase -Context $Context)) { return $exitCode }
    Start-Sleep -Milliseconds $Context.SleepMilliseconds
    return $null
}

function Start-ConfirmedPusher {
    <#
    .SYNOPSIS
    Sends every unfinished recording, oldest first, until the service is over. Returns the
    process exit code: 0 everything confirmed, finished and (normally) played, 3 gave up at
    the end with bytes left (they stay on the list), 5 Stop now.

    .PARAMETER Settings
    PSCustomObject built by pusher.ps1. SendCeilingBytesPerSecond and CatchUpMultiplier are
    changed in place by the dashboard's live dials.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] [pscustomobject] $Settings)

    Write-Log -Level Info -Message "Pusher starting ($(Get-ProcessIdentityLogText)) with confirmed delivery to $($Settings.RelayHost):$($Settings.RelayPort), recordings '$($Settings.RecordingFolderPath)\$($Settings.RecordingFilenameGlob)'"
    $context = New-DeliveryContext -Settings $Settings
    try {
        Restore-SegmentsSetAside -Context $context
        Move-OldSegmentsAside -Context $context
        Invoke-SkipToLive -Context $context
        do { $exitCode = Invoke-LoopRound -Context $context } while ($null -eq $exitCode)
        return $exitCode
    } finally {
        Close-ActiveSession -Context $context
        Save-ConfirmedProgress -Context $context
        $context.IsExiting = $true
        Publish-DeliveryStats -Context $context
        Close-ActiveRecording -Context $context
        Write-Log -Level Info -Message 'Pusher stopped.'
    }
}

Export-ModuleMember -Function Start-ConfirmedPusher
