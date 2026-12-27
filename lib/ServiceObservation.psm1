# ServiceObservation.psm1
# Watches what the operator and OBS are doing: the control flag, the live dials, how fast the
# recording grows, and whether the service is over. Records it in the context; acts on none
# of it.
#
# Exports: Update-OperatorRequest, Update-LiveDials, Update-RecordingGrowth,
#          Update-ActiveSettled, Update-EndOfService, Test-ServiceOver,
#          Update-FinishingClock

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Config.psm1')
Import-Module (Join-Path $PSScriptRoot 'ControlFlag.psm1')
Import-Module (Join-Path $PSScriptRoot 'Pacer.psm1')
Import-Module (Join-Path $PSScriptRoot 'Rotation.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'RecordingDiscovery.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryMarkers.psm1')

function Set-OperatorRequest {
    <#
    .SYNOPSIS
    Private: takes over a changed request. Start after a Finish seen in this run undoes that
    Finish. A Finish from an earlier run keeps its end: the operator has seen it end there.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $OperatorRequest
    )

    Write-Log -Level Info -Message "Operator request: $OperatorRequest"
    $isFirstRequest = $null -eq $Context.OperatorRequest
    $Context.OperatorRequest = $OperatorRequest
    if ($OperatorRequest -eq 'stopped') {
        Start-FinishingClock -Context $Context
    } else {
        Clear-DeliveryMarker -StateDirectory $Context.Settings.StateDirectory -Kind FinishPending
    }

    if ($isFirstRequest -or $Context.DeliveryState.Segments.Count -eq 0) { return }
    $Context.DeliveryState.Segments[-1].finishOffset = $null
    $Context.IsDeliveryStateDirty = $true
}

function Start-FinishingClock {
    <#
    .SYNOPSIS
    Private: starts the give-up time of a Finish. A pusher relaunched after a crash goes on
    counting where the dead one was, or a crash loop would never give up. After a reboot the
    time starts anew.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $ageSeconds = Get-DeliveryMarkerAgeSeconds -StateDirectory $Context.Settings.StateDirectory -Kind FinishPending
    if ($null -eq $ageSeconds -or [double]::IsInfinity($ageSeconds)) { $ageSeconds = 0.0 }
    $Context.FinishingSinceEpochSeconds = (Get-MonotonicSeconds) - $ageSeconds
    $Context.LastProgressEpochSeconds = $Context.FinishingSinceEpochSeconds
    Save-FinishingProgress -Context $Context
}

function Save-FinishingProgress {
    <#
    .SYNOPSIS
    Saves in the marker when a Finish last made progress, if that is news.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.OperatorRequest -ne 'stopped' -or $Context.LastProgressEpochSeconds -eq $Context.SavedProgressEpochSeconds) { return }
    try {
        Set-DeliveryMarker -StateDirectory $Context.Settings.StateDirectory -Kind FinishPending -EpochSeconds $Context.LastProgressEpochSeconds
        $Context.SavedProgressEpochSeconds = $Context.LastProgressEpochSeconds
    } catch {
        Write-RepeatedLog -Context $Context -Topic 'finish-marker' -Message "Could not save the progress of Finish, trying again: $($_.Exception.Message)"
    }
}

function Update-OperatorRequest {
    <#
    .SYNOPSIS
    Reads the control flag. An unreadable flag changes nothing. Finish fixes the end of the
    newest recording at its present length, because OBS may keep recording, and saves it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $snapshot = Read-PusherControlSnapshot -ControlFilePath $Context.Settings.ControlFilePath
    if ($null -eq $snapshot.Token) { return }
    $Context.ControlToken = $snapshot.Token
    if (-not $snapshot.Request) { return }
    if ($snapshot.Request -ne $Context.OperatorRequest) { Set-OperatorRequest -Context $Context -OperatorRequest $snapshot.Request }

    $segments = $Context.DeliveryState.Segments
    if ($snapshot.Request -ne 'stopped' -or $segments.Count -eq 0 -or $null -ne $segments[-1].finishOffset) { return }
    Add-DiscoveredRecordings -Context $Context
    $segments[-1].finishOffset = Get-SegmentFileLength -Context $Context -Segment $segments[-1]
    Save-PusherDeliveryState -Context $Context
}

function Update-LiveDials {
    <#
    .SYNOPSIS
    Applies the dashboard's two live settings (catch-up multiplier, send ceiling).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $settings = $Context.Settings
    $dials = Update-LiveTunableDialValues -CurrentCatchUpMultiplier $settings.CatchUpMultiplier `
        -CurrentAbsoluteSendCeilingBytesPerSecond $settings.SendCeilingBytesPerSecond `
        -Overrides (Read-LiveTunableOverrides -Path $settings.EnvPath)
    $settings.CatchUpMultiplier = $dials.CatchUpMultiplier
    $settings.SendCeilingBytesPerSecond = $dials.AbsoluteSendCeilingBytesPerSecond
    if ($dials.CatchUpMultiplierChanged -or $dials.AbsoluteSendCeilingBytesPerSecondChanged) {
        Write-Log -Level Info -Message "Send speed changed: multiplier $($dials.CatchUpMultiplier), ceiling $($dials.AbsoluteSendCeilingBytesPerSecond) B/s"
    }
}

function Update-RecordingGrowth {
    <#
    .SYNOPSIS
    Tracks how fast the newest recording grows, and since when it has not.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.DeliveryState.Segments.Count -eq 0) { return }
    $newestSegment = $Context.DeliveryState.Segments[-1]
    $currentLength = Get-SegmentFileLength -Context $Context -Segment $newestSegment
    if ($null -eq $currentLength) { return }

    $nowEpochSeconds = Get-MonotonicSeconds
    if ($Context.GrowthFilePath -ne $newestSegment.recordingFilePath) {
        $Context.GrowthFilePath = $newestSegment.recordingFilePath
        $Context.ObservedLength = $null
        $Context.HasNewestGrown = $false
        $Context.GrowthRateWindow = @()
        $Context.StallStartEpochSeconds = $nowEpochSeconds
    }

    $hasGrown = $null -ne $Context.ObservedLength -and $currentLength -gt $Context.ObservedLength
    if ($hasGrown) {
        $Context.HasSeenGrowth = $true
        $Context.HasNewestGrown = $true
        $Context.StallStartEpochSeconds = $nowEpochSeconds
    }
    $Context.ObservedLength = $currentLength
    $Context.GrowthRateWindow = Update-GrowthRateWindow -Window $Context.GrowthRateWindow -BytesTotal $currentLength `
        -TimestampEpochSeconds $nowEpochSeconds -SmoothingSeconds $Context.Settings.GrowthRateSmoothingSeconds
    $Context.RecordBytesPerSecond = Get-LastKnownGoodRecordRate -CurrentLastKnownGoodBytesPerSecond $Context.RecordBytesPerSecond `
        -ObservedBytesPerSecond $Context.GrowthRateWindow.SmoothedBytesPerSecond -RecordingFileGrew $hasGrown
}

function Update-ActiveSettled {
    <#
    .SYNOPSIS
    Remembers since when the recording being sent has kept the same length.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.DeliveryState.Segments.Count -eq 0) { return }
    $activeSegment = $Context.DeliveryState.Segments[0]
    $activeLength = Get-SegmentFileLength -Context $Context -Segment $activeSegment
    if ($Context.ActiveSettledId -eq $activeSegment.segmentId -and $Context.ActiveSettledLength -eq $activeLength) { return }

    $Context.ActiveSettledId = $activeSegment.segmentId
    $Context.ActiveSettledLength = $activeLength
    $Context.ActiveSettledEpochSeconds = Get-MonotonicSeconds
}

function Update-EndOfService {
    <#
    .SYNOPSIS
    Decides from the recording and OBS whether the service has ended. Looks at the process
    table only once the file has stopped growing long enough to matter.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $settings = $Context.Settings
    $stalledSeconds = (Get-MonotonicSeconds) - $Context.StallStartEpochSeconds
    if ($Context.DeliveryState.Segments.Count -eq 0 -or $stalledSeconds -lt $settings.GrowthStallSustainedWindowSeconds) {
        $Context.IsEndOfService = $false
        return
    }

    $decision = Get-EndOfServiceDecision -GrowthStalledSeconds $stalledSeconds -ObsLivenessResult (& $settings.ObsLivenessProvider) `
        -SustainedWindowSeconds $settings.GrowthStallSustainedWindowSeconds -DegradedWindowSeconds $settings.GrowthStallDegradedWindowSeconds
    $isEndOfService = $decision -eq 'Draining'
    if ($isEndOfService -and -not $Context.IsEndOfService) {
        Write-Log -Level Warning -WarningAction Continue -Message "The recording has ended (no growth for $([Math]::Round($stalledSeconds)) s) -- sending the rest"
    }
    $Context.IsEndOfService = $isEndOfService
}

function Test-ServiceOver {
    <#
    .SYNOPSIS
    $true when the pusher should exit once everything is confirmed. A leftover recording
    that never grew during this run does not end the service: the pusher sends it and then
    waits for today's recording.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Context)

    if ($Context.OperatorRequest -eq 'stopped') { return $true }
    return $Context.IsEndOfService -and $Context.HasSeenGrowth
}

function Update-FinishingClock {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if (-not (Test-ServiceOver -Context $Context)) {
        $Context.FinishingSinceEpochSeconds = $null
        return
    }
    if ($null -eq $Context.FinishingSinceEpochSeconds) { $Context.FinishingSinceEpochSeconds = Get-MonotonicSeconds }
}

Export-ModuleMember -Function Save-FinishingProgress, Update-OperatorRequest, Update-LiveDials, Update-RecordingGrowth, Update-ActiveSettled, Update-EndOfService, Test-ServiceOver, Update-FinishingClock
