# StopNow.psm1
# Carries out the operator's Stop now: tells the VPS, for every segment that could still be
# on air, that YouTube must not play the rest.
#
# Exports: Invoke-StopNow

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Backoff.psm1')
Import-Module (Join-Path $PSScriptRoot 'ConfirmedDelivery.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStore.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStats.psm1')
Import-Module (Join-Path $PSScriptRoot 'ServiceObservation.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentConnection.psm1')

# pusher.ps1's exit-code contract; supervisor.ps1 maps the same number.
$script:ExitCodeStoppedNow = 5
$script:StopPollMilliseconds = 100
$script:StatsIntervalSeconds = 0.5
# Recordings that were already sent in full are stopped too, because YouTube can still be
# playing them. Older ones cannot be on air any more.
$script:StoppableHistoryHours = 6

function Get-StoppableSegmentIds {
    <#
    .SYNOPSIS
    Every segment YouTube could still be playing, newest first, so that stopping one never
    lets a reader move on to the next.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] $Context)

    $oldestStoppableTicks = [DateTime]::UtcNow.AddHours(-$script:StoppableHistoryHours).Ticks
    $recentHistoryIds = $Context.DeliveryState.History | Where-Object { $_.endedUtcTicks -ge $oldestStoppableTicks } | ForEach-Object { $_.segmentId }
    $unfinishedIds = @($Context.DeliveryState.Segments) + @($Context.DeliveryState.SetAside) | ForEach-Object { $_.segmentId }
    return , [string[]] @(@($recentHistoryIds) + @($unfinishedIds) | Where-Object { $_ } | Sort-Object -Unique -Descending)
}

function Wait-WhilePublishing {
    <#
    .SYNOPSIS
    Sleeps, but reads the control flag and keeps the dashboard's stats fresh every half
    second. The flag matters: the operator can press Start while the VPS is unreachable.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [int] $Milliseconds
    )

    $endEpochSeconds = (Get-MonotonicSeconds) + ($Milliseconds / 1000.0)
    do {
        if ((Get-MonotonicSeconds) -ge $Context.NextFastTaskEpochSeconds) {
            $Context.NextFastTaskEpochSeconds = (Get-MonotonicSeconds) + $script:StatsIntervalSeconds
            Update-OperatorRequest -Context $Context
            Publish-DeliveryStats -Context $Context
        }
        Start-Sleep -Milliseconds $script:StopPollMilliseconds
    } while ((Get-MonotonicSeconds) -lt $endEpochSeconds)
}

function Send-StopUntilDone {
    <#
    .SYNOPSIS
    Repeats STOP for one segment until the VPS has carried it out, the deadline passes or the
    operator asks for something else.
    "superseded" and "unknown" count as done: the VPS does not have that segment, so YouTube
    cannot be playing it. Any other error, such as a full disk, is worth another try.

    .OUTPUTS
    Bool: $true when YouTube can no longer play this segment.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $SegmentId,
        [Parameter(Mandatory)] [double] $DeadlineEpochSeconds
    )

    for ($attempt = 1; ; $attempt++) {
        $stopCommand = Start-DeliveryStop -HostName $Context.Settings.RelayHost -Port $Context.Settings.RelayPort -SegmentId $SegmentId
        while ($null -eq ($answer = Receive-DeliveryAnswer -Command $stopCommand)) { Wait-WhilePublishing -Context $Context -Milliseconds $script:StopPollMilliseconds }
        $Context.IsNetworkUp = $answer.Outcome -ne 'Unreachable'
        if ($answer.Outcome -eq 'OK' -or $answer.Reason -match '^(superseded|unknown)\b') {
            Write-Log -Level Warning -WarningAction Continue -Message "Stop now: the VPS answered $($answer.Outcome) $($answer.Reason) for segment $SegmentId"
            return $true
        }

        Write-RepeatedLog -Context $Context -Topic 'stop-now' -Message "Stop now: not confirmed yet ($($answer.Outcome): $($answer.Reason)). YouTube KEEPS PLAYING what the VPS has. Retrying; to stop it at once, end the stream in YouTube Studio."
        if ($Context.OperatorRequest -ne 'stopped-now' -or (Get-MonotonicSeconds) -ge $DeadlineEpochSeconds) { return $false }
        $retryDelayMilliseconds = Get-NextBackoffDelayMilliseconds -AttemptNumber $attempt `
            -BaseMilliseconds $Context.Settings.BackoffBaseMilliseconds -CeilingMilliseconds $Context.Settings.BackoffCeilingMilliseconds
        Wait-WhilePublishing -Context $Context -Milliseconds $retryDelayMilliseconds
    }
}

function Invoke-StopNow {
    <#
    .SYNOPSIS
    Tells the VPS that YouTube must not play the rest, then ends without sending more. The
    unfinished segments leave the list, so an old, deliberately stopped recording is never
    sent at the start of the next service. Returns the exit code, or $null when the operator
    asked for something else in the meantime: then sending goes on as before.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    Close-ActiveSession -Context $Context
    $Context.Playout = $null
    $Context.TerminalPhase = $null
    $deadlineEpochSeconds = (Get-MonotonicSeconds) + $Context.Settings.StopNowMaxDurationSeconds
    $unconfirmedIds = @(foreach ($segmentId in (Get-StoppableSegmentIds -Context $Context)) {
            if ($Context.OperatorRequest -ne 'stopped-now') { break }
            $isStopped = Send-StopUntilDone -Context $Context -SegmentId $segmentId -DeadlineEpochSeconds $deadlineEpochSeconds
            if (-not $isStopped) { $segmentId }
        })
    if ($Context.OperatorRequest -ne 'stopped-now') {
        # Also when the VPS did confirm: the next HELLO for a segment takes its stop back.
        Write-Log -Level Warning -WarningAction Continue -Message "Stop now was replaced by '$($Context.OperatorRequest)' before it was finished"
        return $null
    }
    if ($unconfirmedIds.Count -gt 0) {
        $Context.LastFailureCause = 'StopNotConfirmed'
        Write-Log -Level Error -WarningAction Continue -Message "Stop now was NOT confirmed by the VPS for $($unconfirmedIds -join ', '). Check both channels in YouTube Studio."
    }

    Update-DeliveryView -Context $Context
    foreach ($segment in @($Context.DeliveryState.Segments) + @($Context.DeliveryState.SetAside)) {
        Close-DeliverySegment -DeliveryState $Context.DeliveryState -Segment $segment -Outcome 'stopped'
    }
    Save-PusherDeliveryState -Context $Context
    $Context.TerminalPhase = 'stopped'
    return $script:ExitCodeStoppedNow
}

Export-ModuleMember -Function Invoke-StopNow
