# DeliveryStore.psm1
# Owner of the durable "what has the VPS not confirmed yet" state for
# RELAY_PROTOCOL=confirmed (docs/confirmed-delivery-plan.md): segment ids, the ordered list
# of unfinished segments, those set aside, and a short history of ended ones.
#
# The VPS's OFFSET answer decides where sending resumes, so confirmedBytes is only the last
# known value (shown while the network is down). The LIST is what must survive a power cut:
# a forgotten entry is a recording that never gets sent. Hence the flush to disk before the
# rename, which the older state writers do not do.
#
# Segment ids must rise with every new recording, or the VPS refuses it as superseded. The
# PC clock can be set back, so the newest id ever used is kept and new ids go past it.
#
# Exports: Add-DeliverySegment, Read-DeliveryState, Save-DeliveryState,
#          Close-DeliverySegment, Get-LatestDeliveryHistoryEntry,
#          Get-RecordingBeginningHash

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')

$script:SegmentIdPattern = '^\d{8}-\d{6}-[0-9a-f]{8}-\d{14}\z'
$script:TimestampFormat = 'yyyyMMdd-HHmmss'
$script:HistoryMaximumEntries = 10
$script:BeginningLengthBytes = 65536
$script:MoveMaximumAttempts = 5
$script:MoveRetryDelayMilliseconds = 20
$script:ReadMaximumAttempts = 50
$script:ReadRetryDelayMilliseconds = 20

function Get-DeliveryStatePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $StateDirectory)

    return [System.IO.Path]::GetFullPath((Join-Path $StateDirectory 'delivery.json'))
}

function Move-FileWithRetry {
    <#
    .SYNOPSIS
    Private: renames SourcePath over DestinationPath. Tries again because a virus scanner can
    hold the target for a moment. The last failure removes the source and throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourcePath,
        [Parameter(Mandatory)] [string] $DestinationPath
    )

    foreach ($attempt in 1..$script:MoveMaximumAttempts) {
        try {
            [System.IO.File]::Move($SourcePath, $DestinationPath, $true)
            return
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            $lastFailure = $_
        }
        Start-Sleep -Milliseconds $script:MoveRetryDelayMilliseconds
    }
    Remove-Item -LiteralPath $SourcePath -Force -ErrorAction SilentlyContinue
    throw $lastFailure
}

function Write-DurableTextFile {
    <#
    .SYNOPSIS
    Private: writes Content to a temporary file, flushes it to the disk, then renames it
    over Path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Content
    )

    $absolutePath = [System.IO.Path]::GetFullPath($Path)
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $absolutePath)) | Out-Null

    $temporaryPath = '{0}.{1}.tmp' -f $absolutePath, [Guid]::NewGuid()
    $contentBytes = [System.Text.Encoding]::UTF8.GetBytes($Content)
    $temporaryStream = [System.IO.File]::Create($temporaryPath)
    try {
        $temporaryStream.Write($contentBytes, 0, $contentBytes.Length)
        $temporaryStream.Flush($true)
    } finally {
        $temporaryStream.Dispose()
    }

    Move-FileWithRetry -SourcePath $temporaryPath -DestinationPath $absolutePath
}

function Get-DeliverySegmentId {
    <#
    .SYNOPSIS
    Private, pure: yyyyMMdd-HHmmss-<8 hex>-<14-digit base>. Sorting ids by name sorts
    segments by time, which is the order the VPS plays them in.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $IdentityHash,
        [Parameter(Mandatory)] [DateTime] $TimestampUtc,
        [Parameter(Mandatory)] [long] $BaseOffset
    )

    $timestamp = $TimestampUtc.ToString($script:TimestampFormat, [System.Globalization.CultureInfo]::InvariantCulture)
    return '{0}-{1}-{2:D14}' -f $timestamp, $IdentityHash, $BaseOffset
}

function Get-RecordingIdentityHash {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [DateTime] $CreatedUtc
    )

    $identityBytes = [System.Text.Encoding]::UTF8.GetBytes("$FileName|$($CreatedUtc.Ticks)")
    $identityHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($identityBytes))
    return $identityHash.Substring(0, 8).ToLowerInvariant()
}

function New-RisingSegmentId {
    <#
    .SYNOPSIS
    Private, pure: an id that sorts after NewestSegmentId. The timestamp is the creation time
    unless that is not later than the newest one used; then it is one second past the newest.
    A later part of the newest recording keeps its timestamp, because its base sorts it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $FileName,
        [Parameter(Mandatory)] [DateTime] $CreatedUtc,
        [Parameter(Mandatory)] [long] $BaseOffset,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $NewestSegmentId,
        [Parameter(Mandatory)] [DateTime] $NotBeforeUtc
    )

    $identityHash = Get-RecordingIdentityHash -FileName $FileName -CreatedUtc $CreatedUtc
    $timestampUtc = if ($CreatedUtc -gt $NotBeforeUtc) { $CreatedUtc } else { $NotBeforeUtc }
    if (-not $NewestSegmentId) { return Get-DeliverySegmentId -IdentityHash $identityHash -TimestampUtc $timestampUtc -BaseOffset $BaseOffset }

    $newestTimestampUtc = [DateTime]::ParseExact($NewestSegmentId.Substring(0, 15), $script:TimestampFormat,
        [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal')
    $laterPartId = Get-DeliverySegmentId -IdentityHash $identityHash -TimestampUtc $newestTimestampUtc -BaseOffset $BaseOffset
    $isLaterPart = $NewestSegmentId.Substring(16, 8) -ceq $identityHash -and [string]::CompareOrdinal($laterPartId, $NewestSegmentId) -gt 0
    if ($isLaterPart -and $newestTimestampUtc -ge $NotBeforeUtc) { return $laterPartId }

    $earliestUtc = $newestTimestampUtc.AddSeconds(1)
    if ($timestampUtc -lt $earliestUtc) { $timestampUtc = $earliestUtc }
    return Get-DeliverySegmentId -IdentityHash $identityHash -TimestampUtc $timestampUtc -BaseOffset $BaseOffset
}

function Add-DeliverySegment {
    <#
    .SYNOPSIS
    In memory only: appends an unfinished segment for RecordingFilePath starting at
    BaseOffset and returns it. Its id sorts after every id used before. SegmentId resumes a
    known segment under its stored id instead. NotBeforeUtc pushes the id's timestamp
    forward, for a VPS that already has a newer segment than this PC remembers.

    IsAbandoned on the result means "send nothing more; finish it at the size the VPS has"
    (Skip to live, a lost local file, or a VPS that already has more than this PC).
    FinishOffset is the recording length when Finish was pressed, or $null. It is saved, so
    that no later run can send what was recorded after Finish as part of this segment.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [pscustomobject] $DeliveryState,
        [Parameter(Mandatory)] [string] $RecordingFilePath,
        [long] $BaseOffset = 0,
        [string] $SegmentId = '',
        [DateTime] $NotBeforeUtc = [DateTime]::MinValue
    )

    $createdUtc = [System.IO.File]::GetCreationTimeUtc($RecordingFilePath)
    $resolvedSegmentId = if ($SegmentId) { $SegmentId } else {
        New-RisingSegmentId -FileName (Split-Path -Leaf $RecordingFilePath) -CreatedUtc $createdUtc -BaseOffset $BaseOffset `
            -NewestSegmentId $DeliveryState.NewestSegmentId -NotBeforeUtc $NotBeforeUtc
    }
    $segment = [pscustomobject]@{
        segmentId         = $resolvedSegmentId
        recordingFilePath = $RecordingFilePath
        createdUtcTicks   = $createdUtc.Ticks
        baseOffset        = $BaseOffset
        confirmedBytes    = [long] 0
        isAbandoned       = $false
        finishOffset      = $null
    }
    $DeliveryState.Segments.Add($segment)
    if ([string]::CompareOrdinal($resolvedSegmentId, $DeliveryState.NewestSegmentId) -gt 0) { $DeliveryState.NewestSegmentId = $resolvedSegmentId }
    return $segment
}

function New-EmptyDeliveryState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    return [pscustomobject]@{
        Segments        = [System.Collections.Generic.List[object]]::new()
        SetAside        = [System.Collections.Generic.List[object]]::new()
        History         = [System.Collections.Generic.List[object]]::new()
        NewestSegmentId = ''
    }
}

function Assert-PersistedEntry {
    <#
    .SYNOPSIS
    Private: throws unless a persisted segment or history entry has a valid id, a recording
    path and whole, non-negative numbers under OffsetNames.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Entry,
        [Parameter(Mandatory)] [string[]] $OffsetNames
    )

    if ($Entry.segmentId -notmatch $script:SegmentIdPattern) { throw "invalid segment id '$($Entry.segmentId)'" }
    if ([string]::IsNullOrWhiteSpace($Entry.recordingFilePath)) { throw "$($Entry.segmentId) has no recording path" }
    foreach ($offsetName in $OffsetNames) {
        if ($Entry.$offsetName -isnot [long] -or $Entry.$offsetName -lt 0) { throw "$offsetName of $($Entry.segmentId) is not a whole number of 0 or more: '$($Entry.$offsetName)'" }
    }
}

function ConvertTo-DeliverySegment {
    <#
    .SYNOPSIS
    Private: rebuilds one persisted entry with exact types. Throws on a malformed entry, so
    Read-DeliveryState treats the file as corrupt instead of sending from a wrong position.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] $PersistedSegment)

    Assert-PersistedEntry -Entry $PersistedSegment -OffsetNames @('createdUtcTicks', 'baseOffset', 'confirmedBytes')
    if ($PersistedSegment.isAbandoned -isnot [bool]) { throw "isAbandoned of $($PersistedSegment.segmentId) is not true or false" }
    if ($null -ne $PersistedSegment.finishOffset) { Assert-PersistedEntry -Entry $PersistedSegment -OffsetNames @('finishOffset') }
    return [pscustomobject]@{
        segmentId         = [string] $PersistedSegment.segmentId
        recordingFilePath = [string] $PersistedSegment.recordingFilePath
        createdUtcTicks   = [long] $PersistedSegment.createdUtcTicks
        baseOffset        = [long] $PersistedSegment.baseOffset
        confirmedBytes    = [long] $PersistedSegment.confirmedBytes
        isAbandoned       = [bool] $PersistedSegment.isAbandoned
        finishOffset      = $PersistedSegment.finishOffset
    }
}

function ConvertFrom-PersistedDeliveryState {
    <#
    .SYNOPSIS
    Private: validates the parsed file and rebuilds the state. Throws on anything malformed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] $PersistedState)

    $deliveryState = New-EmptyDeliveryState
    foreach ($persistedSegment in $PersistedState.segments) {
        $deliveryState.Segments.Add((ConvertTo-DeliverySegment -PersistedSegment $persistedSegment))
    }
    foreach ($persistedSegment in $PersistedState.setAside) {
        $deliveryState.SetAside.Add((ConvertTo-DeliverySegment -PersistedSegment $persistedSegment))
    }
    foreach ($historyEntry in $PersistedState.history) {
        Assert-PersistedEntry -Entry $historyEntry -OffsetNames @('createdUtcTicks', 'baseOffset', 'endOffset', 'endedUtcTicks')
        if ($historyEntry.outcome -notin @('finished', 'stopped', 'superseded')) { throw "unknown outcome '$($historyEntry.outcome)' of $($historyEntry.segmentId)" }
        if ($historyEntry.beginningSha256 -notmatch '^([0-9A-F]{64})?\z') { throw "invalid beginningSha256 of $($historyEntry.segmentId)" }
        $deliveryState.History.Add($historyEntry)
    }
    if ($PersistedState.newestSegmentId -and $PersistedState.newestSegmentId -notmatch $script:SegmentIdPattern) {
        throw "invalid newest segment id '$($PersistedState.newestSegmentId)'"
    }
    $deliveryState.NewestSegmentId = [string] $PersistedState.newestSegmentId
    return $deliveryState
}

function Read-DeliveryStateText {
    <#
    .SYNOPSIS
    Private: the text of delivery.json, or $null when the file does not exist. A file that is
    busy (just being replaced, or held by a scanner) is read again; if it stays busy this
    throws, because "cannot read it now" says nothing about its content.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $StatePath)

    foreach ($attempt in 1..$script:ReadMaximumAttempts) {
        if (-not [System.IO.File]::Exists($StatePath)) { return $null }
        try {
            return [System.IO.File]::ReadAllText($StatePath)
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            $lastFailure = $_
        }
        Start-Sleep -Milliseconds $script:ReadRetryDelayMilliseconds
    }
    throw $lastFailure
}

function Read-DeliveryState {
    <#
    .SYNOPSIS
    Loads the segment list and history. A missing file is the normal first start. A file with
    malformed CONTENT is kept aside under a new name and logged as an error, never thrown: the
    current recording must still stream, and its position comes from the VPS.

    .OUTPUTS
    PSCustomObject with Segments, SetAside and History (generic lists, oldest first) and
    NewestSegmentId.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [string] $StateDirectory)

    $statePath = Get-DeliveryStatePath -StateDirectory $StateDirectory
    $stateText = Read-DeliveryStateText -StatePath $statePath
    if ($null -eq $stateText) { return New-EmptyDeliveryState }

    try {
        return ConvertFrom-PersistedDeliveryState -PersistedState ($stateText | ConvertFrom-Json)
    } catch {
        $corruptPath = '{0}.corrupt-{1:yyyyMMdd-HHmmss}' -f $statePath, [DateTime]::UtcNow
        Move-Item -LiteralPath $statePath -Destination $corruptPath -Force
        Write-Log -Level Error -WarningAction Continue -Message "The list of unconfirmed recordings is damaged and was kept as '$corruptPath'. Only the current recording will be sent; check older recordings by hand. ($($_.Exception.Message))"
        return New-EmptyDeliveryState
    }
}

function Save-DeliveryState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [pscustomobject] $DeliveryState
    )

    $payload = [ordered]@{
        schemaVersion   = 1
        newestSegmentId = $DeliveryState.NewestSegmentId
        segments        = $DeliveryState.Segments.ToArray()
        setAside        = $DeliveryState.SetAside.ToArray()
        history         = $DeliveryState.History.ToArray()
    } | ConvertTo-Json -Depth 5 -Compress
    Write-DurableTextFile -Path (Get-DeliveryStatePath -StateDirectory $StateDirectory) -Content $payload
}

function Get-RecordingBeginningHash {
    <#
    .SYNOPSIS
    SHA-256 of the first 64 KB of a recording, or '' when it is shorter or cannot be read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $RecordingFilePath)

    $beginning = [byte[]]::new($script:BeginningLengthBytes)
    try {
        $fileStream = [System.IO.FileStream]::new($RecordingFilePath, 'Open', 'Read', 'ReadWrite')
        try { $fileStream.ReadExactly($beginning, 0, $beginning.Length) } finally { $fileStream.Dispose() }
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        return ''   # "not known" is a valid answer; the callers then rely on the length alone
    }
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($beginning))
}

function Close-DeliverySegment {
    <#
    .SYNOPSIS
    Moves Segment from the unfinished list to the history, in memory only. EndOffset is the
    recording offset up to which the VPS has the file; a later Start of the same, still
    growing recording continues there.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [pscustomobject] $DeliveryState,
        [Parameter(Mandatory)] [pscustomobject] $Segment,
        [Parameter(Mandatory)] [ValidateSet('finished', 'stopped', 'superseded')] [string] $Outcome
    )

    $DeliveryState.Segments.Remove($Segment) | Out-Null
    $DeliveryState.SetAside.Remove($Segment) | Out-Null
    $DeliveryState.History.Add([pscustomobject]@{
            segmentId         = $Segment.segmentId
            recordingFilePath = $Segment.recordingFilePath
            createdUtcTicks   = $Segment.createdUtcTicks
            baseOffset        = $Segment.baseOffset
            endOffset         = $Segment.baseOffset + $Segment.confirmedBytes
            outcome           = $Outcome
            endedUtcTicks     = [DateTime]::UtcNow.Ticks
            beginningSha256   = Get-RecordingBeginningHash -RecordingFilePath $Segment.recordingFilePath
        })
    while ($DeliveryState.History.Count -gt $script:HistoryMaximumEntries) { $DeliveryState.History.RemoveAt(0) }
}

function Get-LatestDeliveryHistoryEntry {
    <#
    .SYNOPSIS
    Pure: the most recently ended segment of the recording, or $null. The creation time
    belongs to its identity: another recording can later have the same path.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [pscustomobject] $DeliveryState,
        [Parameter(Mandatory)] [string] $RecordingFilePath,
        [Parameter(Mandatory)] [long] $CreatedUtcTicks
    )

    return $DeliveryState.History |
        Where-Object { $_.recordingFilePath -eq $RecordingFilePath -and $_.createdUtcTicks -eq $CreatedUtcTicks } |
        Select-Object -Last 1
}

Export-ModuleMember -Function Get-RecordingBeginningHash, Add-DeliverySegment, Read-DeliveryState, Save-DeliveryState, Close-DeliverySegment, Get-LatestDeliveryHistoryEntry
