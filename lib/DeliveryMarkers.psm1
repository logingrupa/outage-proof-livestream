# DeliveryMarkers.psm1
# Two yes/no facts for RELAY_PROTOCOL=confirmed that outlive a process, each a file in the
# state directory whose existence is the answer. Its content is the Get-MonotonicSeconds time
# it was set, which no clock change can falsify; that count restarts with the PC, so a time
# later than now was written before a reboot.
#
#   SkipToLive     cut.ps1 asks the next pusher to continue at the live edge.
#   FinishPending  Finish was pressed and the pusher has not ended yet. If it is still there
#                  and no pusher runs, that pusher died, and the supervisor starts another.
#
# They are separate from delivery.json on purpose: that file belongs to the running pusher,
# and another process must neither read it half replaced nor write it.
#
# Exports: Set-DeliveryMarker, Test-DeliveryMarker, Get-DeliveryMarkerAgeSeconds,
#          Clear-DeliveryMarker

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')

$script:FileNameByKind = @{ SkipToLive = 'skip-to-live.marker'; FinishPending = 'finish-pending.marker' }

function Get-DeliveryMarkerPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [string] $Kind
    )

    return [System.IO.Path]::GetFullPath((Join-Path $StateDirectory $script:FileNameByKind[$Kind]))
}

function Set-DeliveryMarker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [ValidateSet('SkipToLive', 'FinishPending')] [string] $Kind,
        [double] $EpochSeconds = (Get-MonotonicSeconds)
    )

    [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetFullPath($StateDirectory)) | Out-Null
    [System.IO.File]::WriteAllText((Get-DeliveryMarkerPath -StateDirectory $StateDirectory -Kind $Kind), $EpochSeconds.ToString('R', [System.Globalization.CultureInfo]::InvariantCulture))
}

function Test-DeliveryMarker {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [ValidateSet('SkipToLive', 'FinishPending')] [string] $Kind
    )

    return [System.IO.File]::Exists((Get-DeliveryMarkerPath -StateDirectory $StateDirectory -Kind $Kind))
}

function Get-DeliveryMarkerAgeSeconds {
    <#
    .SYNOPSIS
    Seconds since the marker was set; infinity when that was before a reboot or cannot be
    told; $null when there is no marker.
    #>
    [CmdletBinding()]
    [OutputType([System.Nullable[double]])]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [ValidateSet('SkipToLive', 'FinishPending')] [string] $Kind
    )

    if (-not (Test-DeliveryMarker -StateDirectory $StateDirectory -Kind $Kind)) { return $null }
    $markerText = [System.IO.File]::ReadAllText((Get-DeliveryMarkerPath -StateDirectory $StateDirectory -Kind $Kind))
    [double] $setEpochSeconds = 0
    $isNumber = [double]::TryParse($markerText, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref] $setEpochSeconds)
    $ageSeconds = (Get-MonotonicSeconds) - $setEpochSeconds
    if (-not $isNumber -or $ageSeconds -lt 0) { return [double]::PositiveInfinity }
    return $ageSeconds
}

function Clear-DeliveryMarker {
    <#
    .SYNOPSIS
    Removes the marker if it is there. Throws when it cannot: a Skip to live left behind
    would throw away unsent video at a later start.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $StateDirectory,
        [Parameter(Mandatory)] [ValidateSet('SkipToLive', 'FinishPending')] [string] $Kind
    )

    if (-not (Test-DeliveryMarker -StateDirectory $StateDirectory -Kind $Kind)) { return }
    [System.IO.File]::Delete((Get-DeliveryMarkerPath -StateDirectory $StateDirectory -Kind $Kind))
}

Export-ModuleMember -Function Set-DeliveryMarker, Test-DeliveryMarker, Get-DeliveryMarkerAgeSeconds, Clear-DeliveryMarker
