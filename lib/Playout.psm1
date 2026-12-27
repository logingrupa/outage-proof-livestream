# Playout.psm1
# After the last FINISH: everything is confirmed, YouTube still plays the buffer, and the
# pusher stays connected only to report that. Ends when the buffers are empty or the VPS goes
# silent. Start ends it too, and so does a new recording; after Finish that one waits for
# Start, after a natural end it continues the service.
#
# Exports: Start-Playout, Invoke-PlayoutStep

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConfirmedDelivery.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentConnection.psm1')

$script:PlayoutPollMilliseconds = 50
# Buffers that stop shrinking for this long will not empty: a reader is down. Without this
# limit the pusher, and with it the 'streaming' flag, would stay until the next service.
$script:PlayoutStallSeconds = 600.0

function Start-Playout {
    <#
    .SYNOPSIS
    Everything is confirmed, but YouTube still plays the buffer. The pusher stays connected
    so that the dashboard can show when the last byte was played. A HELLO for a finished
    segment changes nothing on the VPS as long as no data follows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $FinishedSegment
    )

    $nowEpochSeconds = Get-MonotonicSeconds
    $Context.TerminalPhase = 'finished'
    $Context.Playout = [pscustomobject]@{
        SegmentId                = $FinishedSegment.segmentId
        NewestKnownTicks         = $FinishedSegment.createdUtcTicks
        HasNewRecording          = $false
        OperatorRequest          = $Context.OperatorRequest
        ControlToken             = $Context.ControlToken
        StartedEpochSeconds      = $nowEpochSeconds
        BufferedBytes            = [long]::MaxValue
        LastPlayedEpochSeconds   = $nowEpochSeconds
    }
    Write-Log -Level Info -Message 'Everything is confirmed. YouTube plays the rest of the buffer; waiting for it to run empty.'
}

function Test-StartPressed {
    <#
    .SYNOPSIS
    $true when the operator pressed Start since the playout began. After a recording that
    ended by itself the flag already says 'streaming', so writing it again counts too.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Context)

    if ($Context.OperatorRequest -ne 'streaming') { return $false }
    if ($Context.Playout.OperatorRequest -ne 'streaming') { return $true }
    return $Context.ControlToken -cne $Context.Playout.ControlToken
}

function Stop-Playout {
    <#
    .SYNOPSIS
    Back to looking for a recording, as if the pusher had just started.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Reason
    )

    Close-ActiveSession -Context $Context
    $Context.Playout = $null
    $Context.TerminalPhase = $null
    $Context.IsEndOfService = $false
    $Context.HasSeenGrowth = $false
    $Context.NextSlowTaskEpochSeconds = 0.0
    $Context.NextFastTaskEpochSeconds = 0.0
    $Context.SleepMilliseconds = 0
    Write-Log -Level Info -Message "$Reason while YouTube played the buffer -- looking for the next recording"
}

function Update-PlayoutSession {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if ($null -eq $Context.Session) {
        if ((Get-MonotonicSeconds) -lt $Context.NextConnectEpochSeconds) { return }
        $Context.Session = Connect-DeliverySession -HostName $Context.Settings.RelayHost -Port $Context.Settings.RelayPort `
            -SegmentId $Context.Playout.SegmentId -SilenceTimeoutSeconds $Context.Settings.SilenceTimeoutSeconds
        return
    }

    $isUsable = Update-DeliveryConfirmation -Session $Context.Session
    Update-ChannelReport -Context $Context
    if (-not $isUsable) {
        Register-DeliveryFailure -Context $Context -Reason $Context.Session.Connection.FaultReason
        return
    }
    if ($null -eq $Context.Session.RelayOffset) { return }
    $Context.IsNetworkUp = $true
    $Context.ReconnectAttempt = 0
}

function Get-PlayoutEndReason {
    <#
    .SYNOPSIS
    Why the playout is over, or $null while YouTube still plays.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $playout = $Context.Playout
    if ($playout.HasNewRecording) { return 'a new recording has started, and it needs a Start' }

    $nowEpochSeconds = Get-MonotonicSeconds
    $hasReport = $null -ne $Context.LastAcknowledgementEpochSeconds -and $Context.LastAcknowledgementEpochSeconds -gt $playout.StartedEpochSeconds
    $lastAnswerEpochSeconds = if ($hasReport) { $Context.LastAcknowledgementEpochSeconds } else { $playout.StartedEpochSeconds }
    if (($nowEpochSeconds - $lastAnswerEpochSeconds) -ge $Context.Settings.PlayoutSilenceSeconds) { return "the VPS has not answered for $($Context.Settings.PlayoutSilenceSeconds) s" }
    if (-not $hasReport) { return $null }

    $bufferedBytes = [long] ($Context.Channels.Values | ForEach-Object { $_.bufferedBytes } | Measure-Object -Sum).Sum
    if ($bufferedBytes -eq 0) { return 'YouTube has played everything' }
    # Compared with the previous report, not the lowest: a channel can join on a reconnect.
    if ($bufferedBytes -lt $playout.BufferedBytes) { $playout.LastPlayedEpochSeconds = $nowEpochSeconds }
    $playout.BufferedBytes = $bufferedBytes
    if (($nowEpochSeconds - $playout.LastPlayedEpochSeconds) -lt $script:PlayoutStallSeconds) { return $null }
    return "YouTube has played nothing for $($script:PlayoutStallSeconds) s, $bufferedBytes bytes are left"
}

function Invoke-PlayoutStep {
    <#
    .SYNOPSIS
    One step of waiting. Returns exit code 0 (everything was confirmed) when it is over,
    otherwise $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $Context.SleepMilliseconds = $script:PlayoutPollMilliseconds
    if (Test-StartPressed -Context $Context) {
        Stop-Playout -Context $Context -Reason 'Start was pressed'
        return $null
    }
    # Nobody pressed Finish, so an OBS that starts again continues the service.
    if ($Context.Playout.HasNewRecording -and $Context.OperatorRequest -ne 'stopped') {
        Stop-Playout -Context $Context -Reason 'A new recording started'
        return $null
    }
    Update-PlayoutSession -Context $Context
    $endReason = Get-PlayoutEndReason -Context $Context
    if ($null -eq $endReason) { return $null }

    Write-Log -Level Info -Message "Done: $endReason"
    return 0
}

Export-ModuleMember -Function Start-Playout, Invoke-PlayoutStep
