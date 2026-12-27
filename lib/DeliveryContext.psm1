# DeliveryContext.psm1
# The state of one confirmed-delivery run, and what every part of the loop needs from it.
# The context object is created once by Start-ConfirmedPusher and passed explicitly to every
# function; no module keeps state of its own. Which module changes which fields:
#   RecordingDiscovery   DeliveryState.Segments, the start-candidate fields
#   ServiceObservation   operator request, growth, end of service
#   SegmentConnection    session, open file, reconnect timing, confirmed bytes
#   SegmentSending       send schedule, FINISH
#   Playout              Playout, TerminalPhase
#   DeliveryStats        View, ConfirmedRateWindow
#
# Exports: New-DeliveryContext, Write-RepeatedLog, Save-PusherDeliveryState,
#          Save-ConfirmedProgress, Get-AlignedOffset, Get-SegmentFileLength

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Rotation.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStore.psm1')

$script:RepeatedLogIntervalSeconds = 30.0
$script:TransportStreamPacketSizeBytes = 188

function New-DeliveryContext {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [pscustomobject] $Settings)

    $nowEpochSeconds = Get-MonotonicSeconds
    return [pscustomobject]@{
        Settings                  = $Settings
        DeliveryState             = Read-DeliveryState -StateDirectory $Settings.StateDirectory
        IsDeliveryStateDirty      = $false

        # What the operator and the recording are doing
        OperatorRequest           = $null
        ControlToken              = ''      # which write of the control file OperatorRequest is from
        IsEndOfService            = $false
        HasSeenGrowth             = $false
        LengthByCandidatePath     = @{}     # lengths seen last time, to notice growth
        LengthByNewestPath        = @{}     # the same for the most recently written file
        GrowthFilePath            = $null
        ObservedLength            = $null
        HasNewestGrown            = $false  # the newest listed recording grew in this run
        StallStartEpochSeconds    = $nowEpochSeconds
        GrowthRateWindow          = @()
        RecordBytesPerSecond      = 0.0     # last rate seen while the file grew, never decays
        ActiveSettledId           = $null
        ActiveSettledLength       = $null
        ActiveSettledEpochSeconds = $nowEpochSeconds

        # The connection
        FileStream                = $null
        OpenFilePath              = $null
        Session                   = $null
        IsOffsetHandled           = $false
        FinishCommand             = $null
        Playout                   = $null   # set after the last FINISH, see Start-Playout
        SupersededCount           = 0
        IsNetworkUp               = $false
        ReconnectAttempt          = 0
        ReconnectCount            = 0
        NextConnectEpochSeconds   = 0.0
        NextSendEpochSeconds      = 0.0
        LastFailureCause          = $null
        LastAcknowledgementEpochSeconds = $null
        LastProgressEpochSeconds  = $nowEpochSeconds
        SavedProgressEpochSeconds = $null   # the progress time last saved for a relaunch
        FinishingSinceEpochSeconds = $null
        Channels                  = [ordered]@{}   # name -> bufferedBytes, state; empty before the first ACK

        # Reporting and timing
        View                      = [pscustomobject]@{ segmentId = $null; recordingFilePath = ''; baseOffset = [long] 0; recordedBytes = [long] 0; confirmedBytes = [long] 0; queuedBytes = [long] 0 }
        TerminalPhase             = $null
        IsExiting                 = $false
        ConfirmedRateWindow       = @()
        CapUtilization            = 0.0
        SessionStartEpochSeconds  = $nowEpochSeconds
        NextFastTaskEpochSeconds  = 0.0
        NextSlowTaskEpochSeconds  = 0.0
        SleepMilliseconds         = $Settings.PollIntervalMilliseconds
        LastLogEpochSecondsByTopic = @{}
    }
}

function Write-RepeatedLog {
    <#
    .SYNOPSIS
    Writes a line that would otherwise repeat every second, at most once per 30 s per topic.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Topic,
        [Parameter(Mandatory)] [string] $Message
    )

    $nowEpochSeconds = Get-MonotonicSeconds
    $lastLogEpochSeconds = $Context.LastLogEpochSecondsByTopic[$Topic]
    if ($null -ne $lastLogEpochSeconds -and ($nowEpochSeconds - $lastLogEpochSeconds) -lt $script:RepeatedLogIntervalSeconds) { return }

    $Context.LastLogEpochSecondsByTopic[$Topic] = $nowEpochSeconds
    Write-Log -Level Warning -WarningAction Continue -Message $Message
}

function Save-PusherDeliveryState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    Save-DeliveryState -StateDirectory $Context.Settings.StateDirectory -DeliveryState $Context.DeliveryState
    $Context.IsDeliveryStateDirty = $false
}

function Save-ConfirmedProgress {
    <#
    .SYNOPSIS
    Saves confirmed byte counts. A failure is only logged: the VPS knows the real position.
    Changes to the list itself go through Save-PusherDeliveryState, which throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    if (-not $Context.IsDeliveryStateDirty) { return }
    try {
        Save-PusherDeliveryState -Context $Context
    } catch {
        Write-RepeatedLog -Context $Context -Topic 'save-progress' -Message "Could not save the confirmed position, sending is unaffected: $($_.Exception.Message)"
    }
}

function Get-AlignedOffset {
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)] [long] $Offset)

    return $Offset - ($Offset % $script:TransportStreamPacketSizeBytes)
}

function Get-SegmentFileLength {
    <#
    .SYNOPSIS
    Length of the segment's recording read through a handle (directory entries go stale while
    OBS writes), or $null when the file cannot be read.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Segment
    )

    if ($Context.OpenFilePath -eq $Segment.recordingFilePath) { return $Context.FileStream.Length }
    $liveMetadata = Get-RecordingFileLiveMetadata -FilePath $Segment.recordingFilePath
    if ($null -eq $liveMetadata) { return $null }
    return $liveMetadata.LengthBytes
}

function Get-SegmentEndOffset {
    <#
    .SYNOPSIS
    Recording offset where the segment ends as far as is known now: the length of the file,
    or the Finish point if that is smaller. A power cut can leave the file shorter than it
    was at Finish. $null when the file cannot be read and there was no Finish.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Segment
    )

    $fileLength = Get-SegmentFileLength -Context $Context -Segment $Segment
    if ($null -eq $fileLength) { return $Segment.finishOffset }
    if ($null -eq $Segment.finishOffset) { return $fileLength }
    return [Math]::Min($fileLength, $Segment.finishOffset)
}

Export-ModuleMember -Function Get-SegmentEndOffset, New-DeliveryContext, Write-RepeatedLog, Save-PusherDeliveryState, Save-ConfirmedProgress, Get-AlignedOffset, Get-SegmentFileLength
