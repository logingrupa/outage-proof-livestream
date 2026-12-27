# RecordingDiscovery.psm1
# Decides which recordings are sent: the one to start with, new ones that appear, and the
# new starting point after Skip to live. Only adds segments; sending them is not its business.
#
# Exports: Get-NewRecordingPaths, Add-DiscoveredRecordings, Invoke-SkipToLive

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Rotation.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryStore.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryMarkers.psm1')
Import-Module (Join-Path $PSScriptRoot 'DeliveryContext.psm1')

$script:SkipToLiveValidSeconds = 300.0

function Test-RecordingNearNow {
    <#
    .SYNOPSIS
    Pure: was the file created or written within the session limit of now, in either
    direction? A clock that was set back leaves timestamps in the future.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [System.IO.FileInfo] $File,
        [Parameter(Mandatory)] [double] $LimitSeconds
    )

    $nowUtc = [DateTime]::UtcNow
    $isNearCreation = [Math]::Abs(($nowUtc - $File.CreationTimeUtc).TotalSeconds) -le $LimitSeconds
    return $isNearCreation -or [Math]::Abs(($nowUtc - $File.LastWriteTimeUtc).TotalSeconds) -le $LimitSeconds
}

function Get-RecordingHistory {
    <#
    .SYNOPSIS
    How sending this recording ended before, or $null. Windows keeps a file's creation time
    when another program overwrites it, so path and creation time are not proof enough. A
    recording is only ever appended to, so it has been overwritten when its beginning differs,
    or when it is growing but still shorter than what was sent. A shorter file that does NOT
    grow is a power cut, and is not sent again.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Recording
    )

    $historyEntry = Get-LatestDeliveryHistoryEntry -DeliveryState $Context.DeliveryState -RecordingFilePath $Recording.Path -CreatedUtcTicks $Recording.CreatedUtcTicks
    if ($null -eq $historyEntry) { return $null }
    if ($Recording.HasGrown -and $Recording.LengthBytes -lt $historyEntry.endOffset) { return $null }
    if ($Recording.LengthBytes -le $historyEntry.endOffset -or -not $historyEntry.beginningSha256) { return $historyEntry }
    if ((Get-RecordingBeginningHash -RecordingFilePath $Recording.Path) -in @('', $historyEntry.beginningSha256)) { return $historyEntry }
    return $null
}

function Test-RecordingKnown {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Recording
    )

    $listedSegments = @($Context.DeliveryState.Segments) + @($Context.DeliveryState.SetAside) |
        Where-Object { $_.recordingFilePath -eq $Recording.Path -and $_.createdUtcTicks -eq $Recording.CreatedUtcTicks }
    return @($listedSegments).Count -gt 0 -or $null -ne (Get-RecordingHistory -Context $Context -Recording $Recording)
}

function Measure-Recording {
    <#
    .SYNOPSIS
    Private: one observation of a recording file, with HasGrown since the previous one, or
    $null when it cannot be read. Growth identifies the live recording whatever the clock
    says. LengthByPath holds the previous lengths and is updated.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.FileInfo] $File,
        [Parameter(Mandatory)] [hashtable] $LengthByPath
    )

    $liveMetadata = Get-RecordingFileLiveMetadata -FilePath $File.FullName
    if ($null -eq $liveMetadata) { return $null }
    $previousLength = $LengthByPath[$File.FullName]
    $LengthByPath[$File.FullName] = $liveMetadata.LengthBytes
    return [pscustomobject]@{
        Path             = $File.FullName
        CreatedUtcTicks  = $File.CreationTimeUtc.Ticks
        LastWriteTimeUtc = $liveMetadata.LastWriteTimeUtc
        LengthBytes      = $liveMetadata.LengthBytes
        HasGrown         = $null -ne $previousLength -and $liveMetadata.LengthBytes -gt $previousLength
    }
}

function Get-RecordingFiles {
    <#
    .SYNOPSIS
    Every readable matching recording near now, oldest first.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $settings = $Context.Settings
    $files = Get-ChildItem -LiteralPath $settings.RecordingFolderPath -Filter $settings.RecordingFilenameGlob -File |
        Where-Object { Test-RecordingNearNow -File $_ -LimitSeconds $settings.SessionResumeStaleAfterSeconds } |
        Sort-Object -Property CreationTimeUtc
    foreach ($file in $files) { Measure-Recording -File $file -LengthByPath $Context.LengthByCandidatePath }
}

function Get-NewRecordingPaths {
    <#
    .SYNOPSIS
    Recordings not dealt with yet that belong to this session, oldest first: created after
    NewestKnownTicks, so one that started and ended while the pusher was down is not lost,
    or growing right now, so a clock that was set back cannot hide the live one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] [long] $NewestKnownTicks
    )

    foreach ($recording in @(Get-RecordingFiles -Context $Context)) {
        if (Test-RecordingKnown -Context $Context -Recording $recording) { continue }
        $isThisSession = Test-RecordingFileFresh -FileLastWriteTimeUtc $recording.LastWriteTimeUtc -NowUtc ([DateTime]::UtcNow) `
            -StaleAfterSeconds $Context.Settings.SessionResumeStaleAfterSeconds
        if ($recording.HasGrown -or ($isThisSession -and $recording.CreatedUtcTicks -gt $NewestKnownTicks)) { $recording.Path }
    }
}

function Add-StartSegment {
    <#
    .SYNOPSIS
    Lists a recording picked at Start. Returns $null when it was already dealt with. After
    Finish the same growing file continues in a new segment where the finished one ended.
    After Stop now it continues in the same segment, under its stored id, and so does a
    recording that was set aside as old and is being written again.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Context,
        [Parameter(Mandatory)] $Recording
    )

    $setAsideSegment = $Context.DeliveryState.SetAside | Where-Object { $_.recordingFilePath -eq $Recording.Path -and $_.createdUtcTicks -eq $Recording.CreatedUtcTicks } | Select-Object -Last 1
    if ($null -ne $setAsideSegment) {
        $Context.DeliveryState.SetAside.Remove($setAsideSegment) | Out-Null
        $Context.DeliveryState.Segments.Add($setAsideSegment)
        return $setAsideSegment
    }

    $target = @{ DeliveryState = $Context.DeliveryState; RecordingFilePath = $Recording.Path }
    $historyEntry = Get-RecordingHistory -Context $Context -Recording $Recording
    if ($null -eq $historyEntry) { return Add-DeliverySegment @target }
    if ($historyEntry.outcome -eq 'superseded') { return $null }
    if ($historyEntry.outcome -eq 'stopped') { return Add-DeliverySegment @target -BaseOffset $historyEntry.baseOffset -SegmentId $historyEntry.segmentId }
    if ($Recording.LengthBytes -le $historyEntry.endOffset) { return $null }
    return Add-DeliverySegment @target -BaseOffset (Get-AlignedOffset -Offset $historyEntry.endOffset)
}

function Get-FreshNewestRecording {
    <#
    .SYNOPSIS
    The most recently written recording, but only if it was written to recently or is
    growing. On 2026-08-09 a week-old file went to a live channel because it was merely the
    newest one in the folder.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $newestFile = Get-NewestMatchingRecordingFile -RecordingFolderPath $Context.Settings.RecordingFolderPath -RecordingFilenameGlob $Context.Settings.RecordingFilenameGlob
    if ($null -eq $newestFile) { return $null }
    $recording = Measure-Recording -File $newestFile -LengthByPath $Context.LengthByNewestPath
    if ($null -eq $recording) { return $null }

    $isRecent = Test-RecordingFileFresh -FileLastWriteTimeUtc $recording.LastWriteTimeUtc -NowUtc ([DateTime]::UtcNow) `
        -StaleAfterSeconds $Context.Settings.RecordingStartStaleAfterSeconds
    if ($recording.HasGrown -or $isRecent) { return $recording }
    return $null
}

function Add-StartRecording {
    <#
    .SYNOPSIS
    With nothing left to send, lists the recording to start with: the newest fresh one, or
    any growing one when a wrong clock makes an older file look newer.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $growingRecordings = @(Get-RecordingFiles -Context $Context | Where-Object { $_.HasGrown })
    $candidates = @(Get-FreshNewestRecording -Context $Context) + $growingRecordings | Where-Object { $null -ne $_ }
    foreach ($candidate in $candidates) {
        $segment = Add-StartSegment -Context $Context -Recording $candidate
        if ($null -ne $segment) { return $segment }
    }
    Write-RepeatedLog -Context $Context -Topic 'waiting' -Message "Waiting for a recording: no new or growing '$($Context.Settings.RecordingFilenameGlob)' in '$($Context.Settings.RecordingFolderPath)'"
}

function Add-NewSegments {
    <#
    .SYNOPSIS
    Lists what is new in the recording folder and returns the added segments.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $segments = $Context.DeliveryState.Segments
    if ($segments.Count -eq 0) { return Add-StartRecording -Context $Context }

    # Not Measure-Object: it returns a [double], which cannot hold ticks exactly.
    $newestKnownTicks = $segments.createdUtcTicks | Sort-Object | Select-Object -Last 1
    foreach ($newPath in @(Get-NewRecordingPaths -Context $Context -NewestKnownTicks $newestKnownTicks)) {
        Add-DeliverySegment -DeliveryState $Context.DeliveryState -RecordingFilePath $newPath
    }
}

function Add-DiscoveredRecordings {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    try {
        $addedSegments = @(Add-NewSegments -Context $Context)
    } catch {
        Write-RepeatedLog -Context $Context -Topic 'discovery' -Message "Could not look for recordings in '$($Context.Settings.RecordingFolderPath)': $($_.Exception.Message)"
        return
    }

    if ($addedSegments.Count -eq 0) { return }
    foreach ($addedSegment in $addedSegments) {
        Write-Log -Level Info -Message "Recording added: '$($addedSegment.recordingFilePath)' as segment $($addedSegment.segmentId) ($($Context.DeliveryState.Segments.Count) to send, oldest first)"
    }
    Save-PusherDeliveryState -Context $Context
}

function Invoke-SkipToLive {
    <#
    .SYNOPSIS
    Carries out a Skip to live left by cut.ps1: everything unsent is dropped, and the newest
    recording continues in a new segment at its present end. A dropped segment is still
    finished at the size the VPS has, so that the YouTube reader can move past it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Context)

    $stateDirectory = $Context.Settings.StateDirectory
    $requestAgeSeconds = Get-DeliveryMarkerAgeSeconds -StateDirectory $stateDirectory -Kind SkipToLive
    if ($null -eq $requestAgeSeconds) { return }
    if ($requestAgeSeconds -gt $script:SkipToLiveValidSeconds) {
        # cut.ps1 died before its kill. Obeying now would drop the start of another service.
        Clear-DeliveryMarker -StateDirectory $stateDirectory -Kind SkipToLive
        Write-Log -Level Warning -WarningAction Continue -Message 'Skip to live: ignoring a request older than 5 minutes'
        return
    }

    $segments = $Context.DeliveryState.Segments
    $announcedSegments = $segments.ToArray()
    Add-DiscoveredRecordings -Context $Context
    if ($segments.Count -eq 0) {
        Clear-DeliveryMarker -StateDirectory $stateDirectory -Kind SkipToLive
        Write-Log -Level Info -Message 'Skip to live: no recording is running, so there is nothing to skip'
        return
    }

    $newestSegment = $segments[-1]
    $newestLength = Get-SegmentFileLength -Context $Context -Segment $newestSegment
    $liveBaseOffset = if ($null -eq $newestLength) { $newestSegment.baseOffset } else { Get-AlignedOffset -Offset $newestLength }
    $hasLivePart = $liveBaseOffset -gt $newestSegment.baseOffset

    foreach ($segment in $segments) {
        $segment.isAbandoned = $segment.isAbandoned -or $hasLivePart -or $segment -ne $newestSegment
    }
    if ($hasLivePart -and $newestSegment -notin $announcedSegments) {
        # The VPS has never heard of it, so there is nothing to finish.
        $segments.Remove($newestSegment) | Out-Null
    }
    if ($hasLivePart) {
        Add-DeliverySegment -DeliveryState $Context.DeliveryState -RecordingFilePath $newestSegment.recordingFilePath -BaseOffset $liveBaseOffset | Out-Null
    }
    Save-PusherDeliveryState -Context $Context
    Clear-DeliveryMarker -StateDirectory $stateDirectory -Kind SkipToLive
    Write-Log -Level Warning -WarningAction Continue -Message "Skip to live: everything the VPS does not have yet is dropped, continuing '$($newestSegment.recordingFilePath)' from byte $liveBaseOffset"
}

Export-ModuleMember -Function Get-NewRecordingPaths, Add-DiscoveredRecordings, Invoke-SkipToLive
