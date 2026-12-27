# DeliveryStats.psm1
# Publishes state/stats.json for the dashboard, including the `delivery` object described in
# docs/confirmed-delivery-plan.md.
#
# Exports: Update-DeliveryView, Publish-DeliveryStats

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Pacer.psm1')
Import-Module (Join-Path $PSScriptRoot 'StatsStore.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')

$script:StatsStaleSeconds = 5.0

function Get-SegmentUnconfirmedBytes {
    <#
    .SYNOPSIS
    Bytes of a segment that still have to reach the VPS. After Finish it ends at the length
    the recording had when the button was pressed.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Segment
    )

    if ($Segment.isAbandoned) { return 0 }
    $endOffset = Get-SegmentEndOffset -Context $Context -Segment $Segment
    if ($null -eq $endOffset) { return 0 }
    return [Math]::Max([long] 0, $endOffset - $Segment.baseOffset - $Segment.confirmedBytes)
}

function Update-DeliveryView {
    <#
    .SYNOPSIS
    Refreshes the numbers shown for the segment being sent. After the last segment they keep
    its final values.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($Context.DeliveryState.Segments.Count -eq 0) { return }
    $activeSegment = $Context.DeliveryState.Segments[0]
    [long] $queuedBytes = 0
    foreach ($queuedSegment in ($Context.DeliveryState.Segments | Select-Object -Skip 1)) {
        $queuedBytes += Get-SegmentUnconfirmedBytes -Context $Context -Segment $queuedSegment
    }

    $Context.View.segmentId = $activeSegment.segmentId
    $Context.View.recordingFilePath = $activeSegment.recordingFilePath
    $Context.View.baseOffset = $activeSegment.baseOffset
    $Context.View.confirmedBytes = $activeSegment.confirmedBytes
    $Context.View.recordedBytes = $activeSegment.confirmedBytes + (Get-SegmentUnconfirmedBytes -Context $Context -Segment $activeSegment)
    $Context.View.queuedBytes = $queuedBytes
}

function Get-DeliveryPhase {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Context)

    if ($Context.TerminalPhase) { return $Context.TerminalPhase }
    if ($Context.OperatorRequest -eq 'stopped-now' -or $null -ne $Context.FinishingSinceEpochSeconds) { return 'finishing' }
    if ($Context.DeliveryState.Segments.Count -eq 0) { return 'waiting' }
    return 'streaming'
}

function Get-LegacyPusherState {
    <#
    .SYNOPSIS
    The pusherState word the rest of the dashboard already knows for this phase.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Phase
    )

    if ($Context.IsExiting) { return 'Stopped' }
    if ($Phase -eq 'waiting') { return 'WaitingForRecording' }
    if ($Phase -in @('finishing', 'finished')) { return 'Draining' }
    if ($Context.DeliveryState.Segments.Count -gt 1) { return 'Rotating' }
    return 'Streaming'
}

function Publish-DeliveryStats {
    <#
    .SYNOPSIS
    Writes state/stats.json. Never throws: a stats write must not stop the stream.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context
    )

    try {
        Update-DeliveryView -Context $Context
        $view = $Context.View
        $Context.ConfirmedRateWindow = Update-GrowthRateWindow -Window $Context.ConfirmedRateWindow `
            -BytesTotal ($view.baseOffset + $view.confirmedBytes) -TimestampEpochSeconds (Get-MonotonicSeconds)
        # A new recording restarts the byte count; that is not a negative speed.
        $confirmedBytesPerSecond = [Math]::Max(0.0, $Context.ConfirmedRateWindow.AverageBytesPerSecond)
        $growthBytesPerSecond = if ($Context.GrowthRateWindow -is [hashtable]) { $Context.GrowthRateWindow.SmoothedBytesPerSecond } else { 0.0 }
        $phase = Get-DeliveryPhase -Context $Context

        $delivery = [ordered]@{
            segmentId               = $view.segmentId
            recordedBytes           = $view.recordedBytes
            confirmedBytes          = $view.confirmedBytes
            queuedBytes             = $view.queuedBytes
            recordBytesPerSecond    = $Context.RecordBytesPerSecond
            confirmedBytesPerSecond = $confirmedBytesPerSecond
            networkUp               = $Context.IsNetworkUp
            lastAckEpochSeconds     = $Context.LastAcknowledgementEpochSeconds
            phase                   = $phase
            channels                = $Context.Channels
        }
        Save-PusherStats -StatsFilePath $Context.Settings.StatsFilePath `
            -PusherState (Get-LegacyPusherState -Context $Context -Phase $phase) `
            -RecordingFilePath $view.recordingFilePath -OffsetBytes ($view.baseOffset + $view.confirmedBytes) -FileLengthBytes ($view.baseOffset + $view.recordedBytes) `
            -SendBytesPerSecond $confirmedBytesPerSecond -RecordBytesPerSecond $growthBytesPerSecond `
            -SecondsBehindLive (Get-SecondsBehindLive -BytesBehind ($view.recordedBytes - $view.confirmedBytes + $view.queuedBytes) -BytesPerSecond $Context.RecordBytesPerSecond) `
            -BackoffAttemptNumber $Context.ReconnectAttempt -CumulativeReconnectCount $Context.ReconnectCount -LastClassificationCause $Context.LastFailureCause `
            -CatchUpCapUtilization $Context.CapUtilization -OutageActive ($Context.ReconnectAttempt -gt 0) -StaleWithinSeconds $script:StatsStaleSeconds `
            -LastSuccessfulSendEpochSeconds $Context.LastAcknowledgementEpochSeconds -SessionStartEpochSeconds $Context.SessionStartEpochSeconds `
            -RelayProtocol 'confirmed' -Delivery $delivery
    } catch {
        Write-RepeatedLog -Context $Context -Topic 'stats' -Message "Could not write the dashboard stats, the stream is unaffected: $($_.Exception.Message)"
    }
}

Export-ModuleMember -Function Update-DeliveryView, Publish-DeliveryStats
