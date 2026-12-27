# SegmentConnection.psm1
# Keeps the oldest unfinished segment connected to the VPS: opens the recording and the
# session, takes over the confirmed position, reconnects after a failure, and handles a
# segment the VPS refuses.
#
# Exports: Close-ActiveSession, Close-ActiveRecording, Register-DeliveryFailure,
#          Start-ActiveSession, Confirm-RelayOffset, Update-ChannelReport,
#          Update-ActiveConfirmation, Move-ToNextSegment, Resolve-SessionFailure

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Backoff.psm1')
Import-Module (Join-Path $PSScriptRoot 'Tailer.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStore.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConfirmedDelivery.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStats.psm1')

$script:AnswerPollMilliseconds = 50
# A refused recording that has not grown within this time is an old one.
$script:SupersededDecisionSeconds = 10.0

function Close-ActiveSession {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    Close-DeliverySession -Session $Context.Session
    $Context.Session = $null
    $Context.IsOffsetHandled = $false
    # An unanswered FINISH is asked again after the next HELLO.
    if ($null -ne $Context.FinishCommand) { $Context.FinishCommand.Connection.Client.Dispose() }
    $Context.FinishCommand = $null
}

function Close-ActiveRecording {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($null -ne $Context.FileStream) { Close-Tailer -FileStream $Context.FileStream }
    $Context.FileStream = $null
    $Context.OpenFilePath = $null
}

function Register-DeliveryFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Reason
    )

    Close-ActiveSession -Context $Context
    $Context.IsNetworkUp = $false
    $Context.ReconnectAttempt++
    $Context.ReconnectCount++
    $Context.LastFailureCause = 'NetworkDeath'
    $reconnectDelayMilliseconds = Get-NextBackoffDelayMilliseconds -AttemptNumber $Context.ReconnectAttempt `
        -BaseMilliseconds $Context.Settings.BackoffBaseMilliseconds -CeilingMilliseconds $Context.Settings.BackoffCeilingMilliseconds
    $Context.NextConnectEpochSeconds = (Get-MonotonicSeconds) + ($reconnectDelayMilliseconds / 1000.0)
    Write-RepeatedLog -Context $Context -Topic 'network' -Message "No connection to the VPS: $Reason. The recording is safe on this PC; retrying (attempt $($Context.ReconnectAttempt))"
}

function Set-ActiveSegmentAbandoned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Reason
    )

    $activeSegment = $Context.DeliveryState.Segments[0]
    $activeSegment.isAbandoned = $true
    Save-PusherDeliveryState -Context $Context
    Write-Log -Level Error -WarningAction Continue -Message "Segment $($activeSegment.segmentId) ('$($activeSegment.recordingFilePath)'): $Reason. It counts as complete with what the VPS has."
}

function Open-ActiveRecording {
    <#
    .SYNOPSIS
    Opens the recording being sent. Returns '' or why it cannot be read now. A file that is
    gone from a folder that still exists was deleted, so its segment is abandoned.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Context)

    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($activeSegment.isAbandoned -or $Context.OpenFilePath -eq $activeSegment.recordingFilePath) { return '' }

    Close-ActiveRecording -Context $Context
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $activeSegment.recordingFilePath))) { return 'its folder or drive is missing' }
    if (-not (Test-Path -LiteralPath $activeSegment.recordingFilePath)) {
        Set-ActiveSegmentAbandoned -Context $Context -Reason 'the recording was deleted before all of it was sent'
        return ''
    }
    try {
        $Context.FileStream = Open-TailerFileStream -FilePath $activeSegment.recordingFilePath
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        return $_.Exception.Message
    }
    $Context.OpenFilePath = $activeSegment.recordingFilePath
    return ''
}

function Start-ActiveSession {
    <#
    .SYNOPSIS
    Opens the recording and starts connecting, once the reconnect delay is over. Returns ''
    or why the recording cannot be read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Context)

    $Context.SleepMilliseconds = $script:AnswerPollMilliseconds
    if ((Get-MonotonicSeconds) -lt $Context.NextConnectEpochSeconds) { return '' }

    $unreadableReason = Open-ActiveRecording -Context $Context
    if ($unreadableReason) { return $unreadableReason }
    $Context.Session = Connect-DeliverySession -HostName $Context.Settings.RelayHost -Port $Context.Settings.RelayPort `
        -SegmentId $Context.DeliveryState.Segments[0].segmentId -SilenceTimeoutSeconds $Context.Settings.SilenceTimeoutSeconds
    return ''
}

function Confirm-RelayOffset {
    <#
    .SYNOPSIS
    Handles the OFFSET answer once per connection. The VPS decides where sending resumes,
    also when it has less than it confirmed before: this is the one place where the
    confirmed count may go down. Throws when sending would start beyond the VPS's end.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $relayOffset = $Context.Session.RelayOffset
    if ($Context.IsOffsetHandled -or $null -eq $relayOffset) { return }

    $Context.IsOffsetHandled = $true
    $Context.IsNetworkUp = $true
    $Context.ReconnectAttempt = 0
    $Context.SupersededCount = 0
    $Context.LastLogEpochSecondsByTopic.Remove('network')

    $activeSegment = $Context.DeliveryState.Segments[0]
    Write-Log -Level Info -Message "Connected: the VPS has $relayOffset bytes of segment $($activeSegment.segmentId), continuing from there"
    if ($relayOffset -lt $activeSegment.confirmedBytes) {
        Write-Log -Level Error -WarningAction Continue -Message "The VPS had confirmed $($activeSegment.confirmedBytes) bytes but now has only $relayOffset -- sending the missing part again"
    }
    $activeSegment.confirmedBytes = $relayOffset
    $Context.IsDeliveryStateDirty = $true
    if ($Context.Session.SentBytes -gt $relayOffset) {
        throw "Sending of $($activeSegment.segmentId) would start at $($Context.Session.SentBytes), beyond the $relayOffset bytes the VPS has"
    }
    if ($activeSegment.isAbandoned) { return }

    $recordedBytes = $Context.FileStream.Length - $activeSegment.baseOffset
    if ($relayOffset -gt $recordedBytes) {
        Set-ActiveSegmentAbandoned -Context $Context -Reason "the VPS has $relayOffset bytes but this PC only $recordedBytes (power cut?)"
    }
}

function Update-ChannelReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($null -eq $Context.Session.LastAcknowledgementEpochSeconds) { return }
    $Context.LastAcknowledgementEpochSeconds = $Context.Session.LastAcknowledgementEpochSeconds
    $Context.Channels = $Context.Session.Channels
}

function Update-ActiveConfirmation {
    <#
    .SYNOPSIS
    Copies what the VPS has confirmed from the session to the segment and the stats. Throws
    when a number is impossible: going on would lose video, while a restarted pusher asks
    the VPS for the position again.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $session = $Context.Session
    if ($null -eq $session.RelayOffset) { return }

    Update-ChannelReport -Context $Context
    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($session.ConfirmedBytes -lt $activeSegment.confirmedBytes) {
        throw "Confirmed bytes of $($activeSegment.segmentId) went down from $($activeSegment.confirmedBytes) to $($session.ConfirmedBytes)"
    }
    if ($session.ConfirmedBytes -gt $session.SentBytes) {
        throw "Confirmed bytes of $($activeSegment.segmentId) ($($session.ConfirmedBytes)) exceed the bytes sent ($($session.SentBytes))"
    }
    if ($session.ConfirmedBytes -eq $activeSegment.confirmedBytes) { return }

    $Context.LastProgressEpochSeconds = Get-MonotonicSeconds
    $activeSegment.confirmedBytes = $session.ConfirmedBytes
    $Context.IsDeliveryStateDirty = $true
}

function Move-ToNextSegment {
    <#
    .SYNOPSIS
    Moves the active segment to the history and makes the next one active.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Outcome,
        [switch] $KeepSession
    )

    Update-DeliveryView -Context $Context
    if (-not $KeepSession) { Close-ActiveSession -Context $Context }
    Close-ActiveRecording -Context $Context
    Close-DeliverySegment -DeliveryState $Context.DeliveryState -Segment $Context.DeliveryState.Segments[0] -Outcome $Outcome
    Save-PusherDeliveryState -Context $Context
    $Context.NextConnectEpochSeconds = 0.0
    $Context.LastProgressEpochSeconds = Get-MonotonicSeconds
}

function Get-ReportedNewestId {
    <#
    .SYNOPSIS
    Pure: the newest segment id in a "superseded <id>" refusal, or '' when it names none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $RelayError)

    if ($RelayError -match '^superseded (\d{8}-\d{6}-[0-9a-f]{8}-\d{14})\z') { return $Matches[1] }
    return ''
}

function Get-SupersededDecision {
    <#
    .SYNOPSIS
    What to do with a segment the VPS refuses as superseded. 'Resume': the newer segment is a
    later part of this very recording, so this PC has lost its list. 'Renew': the recording
    that is being made now must reach YouTube, so it gets a new id. 'Drop': an old recording.
    'Wait': too early to tell whether it grows.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Context)

    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($Context.DeliveryState.Segments.Count -gt 1 -or $activeSegment.isAbandoned) { return 'Drop' }

    $newestId = Get-ReportedNewestId -RelayError $Context.Session.RelayError
    if ($newestId -and $newestId.Substring(16, 8) -ceq $activeSegment.segmentId.Substring(16, 8)) { return 'Resume' }
    if ($Context.HasNewestGrown) { return 'Renew' }
    $stalledSeconds = (Get-MonotonicSeconds) - $Context.StallStartEpochSeconds
    if ($stalledSeconds -lt $script:SupersededDecisionSeconds) { return 'Wait' }
    return 'Drop'
}

function Resume-ReportedSegment {
    <#
    .SYNOPSIS
    Replaces the refused segment by the later part of the same recording that the VPS named.
    Its OFFSET then says exactly where to go on: no gap and no replay.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $newestId = Get-ReportedNewestId -RelayError $Context.Session.RelayError
    $refusedSegment = $Context.DeliveryState.Segments[0]
    $Context.DeliveryState.Segments.RemoveAt(0)
    $resumedSegment = Add-DeliverySegment -DeliveryState $Context.DeliveryState -RecordingFilePath $refusedSegment.recordingFilePath `
        -SegmentId $newestId -BaseOffset ([long] $newestId.Substring(25))
    $resumedSegment.finishOffset = $refusedSegment.finishOffset
    Save-PusherDeliveryState -Context $Context
    Write-Log -Level Error -WarningAction Continue -Message "The VPS already has a later part of '$($refusedSegment.recordingFilePath)' (this PC had lost its list) -- continuing segment $newestId"
}

function Get-RenewedBaseOffset {
    <#
    .SYNOPSIS
    Where a refused live recording goes on: at its last confirmed offset. When nothing of it
    was confirmed and the VPS does not say what its newer segment is, that segment could be
    this recording, so it goes on at the live edge: a gap is better than a replayed service.
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)] $Context)

    $refusedSegment = $Context.DeliveryState.Segments[0]
    $isRelayNewerKnown = [bool] (Get-ReportedNewestId -RelayError $Context.Session.RelayError)
    if ($isRelayNewerKnown -or $refusedSegment.confirmedBytes -gt 0) {
        return Get-AlignedOffset -Offset ($refusedSegment.baseOffset + $refusedSegment.confirmedBytes)
    }
    return Get-AlignedOffset -Offset $Context.ObservedLength
}

function Reset-ActiveSegmentId {
    <#
    .SYNOPSIS
    Continues the refused live recording in a new segment. When the VPS does not say how new
    its newest segment is, every further refusal doubles the step into the future; a clock
    that is wrong by a year is passed after 25 tries.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $deliveryState = $Context.DeliveryState
    $refusedSegment = $deliveryState.Segments[0]
    $baseOffset = Get-RenewedBaseOffset -Context $Context
    $newestId = Get-ReportedNewestId -RelayError $Context.Session.RelayError
    if ([string]::CompareOrdinal($newestId, $deliveryState.NewestSegmentId) -gt 0) { $deliveryState.NewestSegmentId = $newestId }
    $notBeforeUtc = if ($newestId) { [DateTime]::MinValue } else { [DateTime]::UtcNow.AddSeconds([Math]::Pow(2, [Math]::Min($Context.SupersededCount, 30))) }
    $Context.SupersededCount++

    Close-DeliverySegment -DeliveryState $deliveryState -Segment $refusedSegment -Outcome 'superseded'
    $renewedSegment = Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $refusedSegment.recordingFilePath `
        -BaseOffset $baseOffset -NotBeforeUtc $notBeforeUtc
    $renewedSegment.finishOffset = $refusedSegment.finishOffset
    Save-PusherDeliveryState -Context $Context
    Write-Log -Level Error -WarningAction Continue -Message "The VPS has a newer segment than $($refusedSegment.segmentId) (was this PC's clock changed?) -- the live recording continues as $($renewedSegment.segmentId) from byte $baseOffset"
}

function Resolve-SessionFailure {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $session = $Context.Session
    $decision = if ($session.RelayError -match '^superseded\b') { Get-SupersededDecision -Context $Context } else { 'Wait' }
    if ($decision -eq 'Drop') {
        $activeSegment = $Context.DeliveryState.Segments[0]
        Write-Log -Level Error -WarningAction Continue -Message "The VPS refused segment $($activeSegment.segmentId) ('$($activeSegment.recordingFilePath)') because it already has a newer one -- this old recording is dropped at $($activeSegment.confirmedBytes) confirmed bytes and will not reach YouTube"
        Move-ToNextSegment -Context $Context -Outcome 'superseded'
        return
    }

    if ($decision -eq 'Resume') { Resume-ReportedSegment -Context $Context }
    if ($decision -eq 'Renew') { Reset-ActiveSegmentId -Context $Context }
    Register-DeliveryFailure -Context $Context -Reason $session.Connection.FaultReason
}

Export-ModuleMember -Function Close-ActiveSession, Close-ActiveRecording, Register-DeliveryFailure, Start-ActiveSession, Confirm-RelayOffset, Update-ChannelReport, Update-ActiveConfirmation, Move-ToNextSegment, Resolve-SessionFailure
