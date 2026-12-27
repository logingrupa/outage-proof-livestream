# SegmentSending.psm1
# Sends the bytes of the oldest unfinished segment at the allowed speed, and FINISH once all
# of them are confirmed.
#
# Exports: Get-ActiveTargetBytes, Send-NextChunk, Update-ActiveFinish

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Pacer.psm1')
Import-Module (Join-Path $PSScriptRoot 'Tailer.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConfirmedDelivery.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'ServiceObservation.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentConnection.psm1')
Import-Module (Join-Path $PSScriptRoot 'Playout.psm1')

$script:AnswerPollMilliseconds = 50
# A finished recording must keep its length this long before it counts as closed: OBS can
# still be writing the end of the old file when the new one appears.
$script:ClosedFileSettleSeconds = 2.0

function Get-ActiveTargetBytes {
    <#
    .SYNOPSIS
    The final size of the segment being sent, relative to its base, or $null while it can
    still grow.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($activeSegment.isAbandoned) { return $Context.Session.RelayOffset }
    if ($null -ne $activeSegment.finishOffset) {
        return [Math]::Max($Context.Session.SentBytes, (Get-SegmentEndOffset -Context $Context -Segment $activeSegment) - $activeSegment.baseOffset)
    }

    $recordedBytes = $Context.FileStream.Length - $activeSegment.baseOffset
    if ($Context.DeliveryState.Segments.Count -gt 1) {
        $isSettled = $Context.ActiveSettledId -eq $activeSegment.segmentId -and $Context.ActiveSettledLength -eq $Context.FileStream.Length -and
            ((Get-MonotonicSeconds) - $Context.ActiveSettledEpochSeconds) -ge $script:ClosedFileSettleSeconds
        if ($isSettled) { return $recordedBytes }
        return $null
    }
    if ($Context.IsEndOfService) { return $recordedBytes }
    return $null
}

function Get-DeliveryPace {
    <#
    .SYNOPSIS
    'Wait', 'Throttle' or 'ReadFast'. The healthy band behind live applies only to a growing
    recording; anything that has stopped growing is sent as fast as the ceiling allows.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [long] $UnsentBytes,
        [Parameter(Mandatory)] [bool] $IsTargetKnown
    )

    $settings = $Context.Settings
    $isStalled = ((Get-MonotonicSeconds) - $Context.StallStartEpochSeconds) -ge $settings.TargetHighSeconds
    if ($IsTargetKnown -or $isStalled -or $Context.DeliveryState.Segments.Count -gt 1) { return 'ReadFast' }

    $secondsBehindLive = Get-SecondsBehindLive -BytesBehind $UnsentBytes -BytesPerSecond $Context.RecordBytesPerSecond
    return Get-PacingDecision -SecondsBehindLive $secondsBehindLive -TargetLowSeconds $settings.TargetLowSeconds -TargetHighSeconds $settings.TargetHighSeconds
}

function Send-NextChunk {
    <#
    .SYNOPSIS
    Sends at most one chunk and sets how long the loop may sleep before the next one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [AllowNull()] $TargetBytes
    )

    $settings = $Context.Settings
    $session = $Context.Session
    $activeSegment = $Context.DeliveryState.Segments[0]
    $isTargetKnown = $null -ne $TargetBytes
    $availableBytes = if ($isTargetKnown) { $TargetBytes } else { $Context.FileStream.Length - $activeSegment.baseOffset }
    $unsentBytes = $availableBytes - $session.SentBytes

    $Context.SleepMilliseconds = $script:AnswerPollMilliseconds
    if ($unsentBytes -le 0 -or -not (Test-DeliverySessionReady -Session $session)) { return }

    $pace = Get-DeliveryPace -Context $Context -UnsentBytes $unsentBytes -IsTargetKnown $isTargetKnown
    if ($pace -eq 'Wait') { return }

    $nowEpochSeconds = Get-MonotonicSeconds
    $secondsUntilSend = $Context.NextSendEpochSeconds - $nowEpochSeconds
    if ($secondsUntilSend -gt 0) {
        $Context.SleepMilliseconds = [int] [Math]::Min($settings.PollIntervalMilliseconds, [Math]::Ceiling($secondsUntilSend * 1000))
        return
    }

    $chunk = Read-AvailableBytes -FileStream $Context.FileStream -Position ($activeSegment.baseOffset + $session.SentBytes) `
        -MaximumBytes ([int] [Math]::Min([long] $settings.ChunkSizeBytes, $unsentBytes))
    if ($chunk.Length -eq 0) { return }
    Send-DeliveryChunk -Session $session -Bytes $chunk

    if ($pace -eq 'Throttle') {
        $Context.NextSendEpochSeconds = $nowEpochSeconds + ($settings.PollIntervalMilliseconds / 1000.0)
        return
    }
    $ceilingBytesPerSecond = Get-CatchUpSendCeiling -CatchUpMultiplier $settings.CatchUpMultiplier -ObservedBytesPerSecond $Context.RecordBytesPerSecond `
        -ColdStartCeilingBytesPerSecond $settings.ColdStartCeilingBytesPerSecond -AbsoluteCeilingBytesPerSecond $settings.SendCeilingBytesPerSecond
    $Context.NextSendEpochSeconds = Get-NextPacedSendTime -ScheduledEpochSeconds $Context.NextSendEpochSeconds -NowEpochSeconds $nowEpochSeconds `
        -ChunkSizeBytes $chunk.Length -CeilingBytesPerSecond $ceilingBytesPerSecond
    if ($Context.ConfirmedRateWindow -is [hashtable]) {
        $Context.CapUtilization = [Math]::Clamp($Context.ConfirmedRateWindow.AverageBytesPerSecond / $ceilingBytesPerSecond, 0.0, 1.0)
    }
    $Context.SleepMilliseconds = 0
}

function Update-ActiveFinish {
    <#
    .SYNOPSIS
    Sends FINISH for a fully confirmed segment and, on a later call, handles the answer.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $Context.SleepMilliseconds = $script:AnswerPollMilliseconds
    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($null -eq $Context.FinishCommand) {
        $Context.FinishCommand = Start-DeliveryFinish -HostName $Context.Settings.RelayHost -Port $Context.Settings.RelayPort `
            -SegmentId $activeSegment.segmentId -LengthBytes $activeSegment.confirmedBytes
        return
    }

    $answer = Receive-DeliveryAnswer -Command $Context.FinishCommand
    if ($null -eq $answer) { return }
    $Context.FinishCommand = $null
    if ($answer.Outcome -ne 'OK') {
        Register-DeliveryFailure -Context $Context -Reason "FINISH was not accepted ($($answer.Outcome): $($answer.Reason))"
        return
    }

    $isPlayoutNext = $Context.DeliveryState.Segments.Count -eq 1 -and (Test-ServiceOver -Context $Context)
    Write-Log -Level Info -Message "Finished segment $($activeSegment.segmentId): the VPS confirmed all $($activeSegment.confirmedBytes) bytes"
    Move-ToNextSegment -Context $Context -Outcome 'finished' -KeepSession:$isPlayoutNext
    if ($isPlayoutNext) { Start-Playout -Context $Context -FinishedSegment $activeSegment }
}

Export-ModuleMember -Function Get-ActiveTargetBytes, Send-NextChunk, Update-ActiveFinish
