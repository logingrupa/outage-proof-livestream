# SegmentAside.psm1
# Unfinished recordings that must not hold up today's service. They leave the sending list
# but stay in delivery.json, with a loud log line, so that nobody has to find out by chance
# that a recording never reached YouTube:
#
#   - unreadable (drive or folder gone, file locked) while a newer recording waits
#   - not grown for more than 6 hours: nothing old may appear as today's service. The VPS
#     applies the same limit to what it has not played yet.
#
# At the next start they are tried again, unless the VPS already has a newer segment: it
# refuses anything older than that.
#
# Exports: Move-OldSegmentsAside, Resolve-UnreadableRecording, Restore-SegmentsSetAside

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')
Import-Module (Join-Path $PSScriptRoot 'Rotation.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')
Import-Module (Join-Path $PSScriptRoot 'SegmentConnection.psm1')

$script:OldAfterSeconds = 6 * 3600
$script:UnreadableRetrySeconds = 5.0

function Move-SegmentAside {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Segment,
        [Parameter(Mandatory)] [string] $Reason
    )

    $deliveryState = $Context.DeliveryState
    if ($Segment -eq $deliveryState.Segments[0]) {
        Close-ActiveSession -Context $Context
        Close-ActiveRecording -Context $Context
        $Context.NextConnectEpochSeconds = 0.0
    }
    $deliveryState.Segments.Remove($Segment) | Out-Null
    $deliveryState.SetAside.Add($Segment)
    Save-PusherDeliveryState -Context $Context
    Write-Log -Level Error -WarningAction Continue -Message "Recording '$($Segment.recordingFilePath)' was set aside: $Reason. Not all of it reached YouTube (the VPS confirmed it up to byte $($Segment.baseOffset + $Segment.confirmedBytes)). It stays listed in delivery.json; upload it by hand if it is needed."
}

function Test-SegmentOld {
    <#
    .SYNOPSIS
    $true when the segment's recording has not grown for more than 6 hours. Growth seen by
    this pusher counts for more than the file's time, which a clock change can falsify.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Segment
    )

    $isGrowthTracked = $Context.HasNewestGrown -and $Context.GrowthFilePath -eq $Segment.recordingFilePath
    if ($isGrowthTracked) { return ((Get-MonotonicSeconds) - $Context.StallStartEpochSeconds) -gt $script:OldAfterSeconds }

    $liveMetadata = Get-RecordingFileLiveMetadata -FilePath $Segment.recordingFilePath
    if ($null -eq $liveMetadata) { return $false }
    return ([DateTime]::UtcNow - $liveMetadata.LastWriteTimeUtc).TotalSeconds -gt $script:OldAfterSeconds
}

function Move-OldSegmentsAside {
    <#
    .SYNOPSIS
    Sets every old segment aside. One that the VPS has in full only gets its end fixed, so
    that FINISH is sent; an abandoned one ends with FINISH anyway.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $oldSegments = @($Context.DeliveryState.Segments | Where-Object { -not $_.isAbandoned -and (Test-SegmentOld -Context $Context -Segment $_) })
    foreach ($oldSegment in $oldSegments) {
        $endOffset = Get-SegmentEndOffset -Context $Context -Segment $oldSegment
        if ($oldSegment.baseOffset + $oldSegment.confirmedBytes -ge $endOffset) {
            $oldSegment.finishOffset = $endOffset
            continue
        }
        Move-SegmentAside -Context $Context -Segment $oldSegment -Reason 'it has not grown for more than 6 hours, so it is not part of this service'
    }
}

function Resolve-UnreadableRecording {
    <#
    .SYNOPSIS
    The recording to send cannot be opened. With a newer one waiting it is set aside;
    otherwise the pusher tries again every few seconds, because the drive may come back.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [string] $Reason
    )

    $activeSegment = $Context.DeliveryState.Segments[0]
    if ($Context.DeliveryState.Segments.Count -gt 1) {
        Move-SegmentAside -Context $Context -Segment $activeSegment -Reason "it cannot be read ($Reason) and a newer recording is waiting"
        return
    }
    $Context.NextConnectEpochSeconds = (Get-MonotonicSeconds) + $script:UnreadableRetrySeconds
    Write-RepeatedLog -Context $Context -Topic 'unreadable' -Message "Cannot read '$($activeSegment.recordingFilePath)': $Reason. Trying again."
}

function Restore-SegmentsSetAside {
    <#
    .SYNOPSIS
    At the start of a run, puts back the segments the VPS can still accept. The usual checks
    then decide again. The others are named in the log.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $deliveryState = $Context.DeliveryState
    $deliveredIds = @($deliveryState.Segments | Where-Object { $_.confirmedBytes -gt 0 } | ForEach-Object { $_.segmentId }) + @($deliveryState.History | ForEach-Object { $_.segmentId })
    foreach ($segment in $deliveryState.SetAside.ToArray()) {
        $hasNewerOnRelay = @($deliveredIds | Where-Object { [string]::CompareOrdinal($_, $segment.segmentId) -gt 0 }).Count -gt 0
        if ($hasNewerOnRelay) {
            Write-Log -Level Warning -WarningAction Continue -Message "Still set aside and not fully on YouTube: '$($segment.recordingFilePath)'. The VPS already has a newer recording, so it is not sent any more."
            continue
        }
        $deliveryState.SetAside.Remove($segment) | Out-Null
        $deliveryState.Segments.Add($segment)
    }
    $deliveryState.Segments.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal($left.segmentId, $right.segmentId) })
}

Export-ModuleMember -Function Move-OldSegmentsAside, Resolve-UnreadableRecording, Restore-SegmentsSetAside
