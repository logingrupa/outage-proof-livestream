# SmoothRelayUnits.psm1
# Single source of truth for the VPS smooth-relay systemd unit names (261101-yrc D-02).
# Two callers read this list and nothing else may spell a unit name on its own:
#   - probes/vps.psm1, the READ-ONLY vps-relay probe (`systemctl is-active` on all three
#     units, plus the per-channel egress rows derived from the YouTube channel units);
#   - lib/YoutubeReconnect.psm1, the dashboard's per-channel "reconnect YouTube" action,
#     whose channel allow-list IS Get-SmoothRelayYoutubeChannels.
# Sharing one list means a probe row and a reconnect button can never name two
# different units.
#
# The literals and the template-instance derivation moved here verbatim from
# probes/vps.psm1 (D-07 there, superseded 2026-08-09 by quick task 260809-oc4): the two
# YouTube channel units are the systemd TEMPLATE INSTANCE form
# (`smooth-youtube@lv.service` / `smooth-youtube@ru.service`), confirmed live via
# `systemctl list-units --state=running` on the VPS -- systemd never instantiates a unit
# spelled with a hyphen before the channel code. They are hardcoded literals, never
# assembled from any .env value or request text (T-15-02-01/ASVS V5).
#
# This module imports nothing and has zero side effects on import, like Clock.psm1, so
# it is safe inside the probe host's throwaway child runspace
# (lib/ProbeHost.psm1's Invoke-ProbeWithTimeout) as well as the dashboard runspace.
#
# Exports: Get-SmoothRelayUnitNames, Get-SmoothRelayYoutubeChannels

Set-StrictMode -Version Latest

$script:SmoothRelayUnitNames = @(
    'smooth-ingest-tcp.service',
    'smooth-youtube@lv.service',
    'smooth-youtube@ru.service'
)

# 260830-ffp/D-02 (moved from probes/vps.psm1's Get-VpsEgressChannelIds): a YouTube
# channel unit is exactly a template instance of smooth-youtube@.service whose instance
# name is a lowercase channel code.
$script:YoutubeChannelUnitNamePattern = '^smooth-youtube@(?<channel>[a-z]+)\.service$'

function Get-SmoothRelayUnitNames {
    <#
    .SYNOPSIS
    The three production smooth-relay unit names, in their fixed order (ingest first,
    then the YouTube channel instances). Returns a COPY, so no caller can change the
    list another caller sees.

    .OUTPUTS
    string[] -- always three elements, never a collapsed scalar.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    return , [string[]] @($script:SmoothRelayUnitNames)
}

function Get-SmoothRelayYoutubeChannels {
    <#
    .SYNOPSIS
    Derives the YouTube channels from the unit list by matching the template-instance
    pattern -- never a second hardcoded list. A rename or a new channel unit in
    $script:SmoothRelayUnitNames is the only edit needed for the probe's egress rows and
    the dashboard's reconnect allow-list to follow.

    .OUTPUTS
    Array of PSCustomObject{ChannelId; UnitName}, in unit-list order (e.g. lv, ru).
    UnitName is the list's own literal.
    #>
    [CmdletBinding()]
    [OutputType([array])]
    param()

    $channels = [System.Collections.Generic.List[object]]::new()
    foreach ($unitName in $script:SmoothRelayUnitNames) {
        $unitNameMatch = [regex]::Match($unitName, $script:YoutubeChannelUnitNamePattern)
        if (-not $unitNameMatch.Success) { continue }
        $channels.Add([pscustomobject]@{
                ChannelId = $unitNameMatch.Groups['channel'].Value
                UnitName  = $unitName
            })
    }
    return , $channels.ToArray()
}

Export-ModuleMember -Function Get-SmoothRelayUnitNames, Get-SmoothRelayYoutubeChannels
