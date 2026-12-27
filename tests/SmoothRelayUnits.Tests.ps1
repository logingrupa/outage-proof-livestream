# SmoothRelayUnits.Tests.ps1
# Unit tests for lib/SmoothRelayUnits.psm1 -- the single source of truth for the VPS
# smooth-relay systemd unit names (261101-yrc D-02). Both the read-only vps-relay probe
# (probes/vps.psm1) and the dashboard's YouTube reconnect action (lib/YoutubeReconnect.psm1)
# read this list, so a rename here is the only edit either of them ever needs.

BeforeAll {
    $script:SmoothRelayUnitsModulePath = Join-Path $PSScriptRoot '../lib/SmoothRelayUnits.psm1'
}

Describe 'SmoothRelayUnits (261101-yrc D-02)' -Tag 'Quick' {

    BeforeEach {
        Remove-Module SmoothRelayUnits -ErrorAction SilentlyContinue
        Import-Module $script:SmoothRelayUnitsModulePath -Force
    }

    AfterEach {
        Remove-Module SmoothRelayUnits -ErrorAction SilentlyContinue
    }

    It 'exports exactly Get-SmoothRelayUnitNames and Get-SmoothRelayYoutubeChannels' {
        $exportedFunctions = @((Get-Module SmoothRelayUnits).ExportedFunctions.Keys | Sort-Object)
        $exportedFunctions | Should -Be @('Get-SmoothRelayUnitNames', 'Get-SmoothRelayYoutubeChannels')
    }

    It 'Get-SmoothRelayUnitNames returns the ingest unit plus the two templated channel instances, in order' {
        $unitNames = Get-SmoothRelayUnitNames
        $unitNames | Should -Be @('smooth-ingest-tcp.service', 'smooth-youtube@lv.service', 'smooth-youtube@ru.service')
    }

    It 'Get-SmoothRelayUnitNames returns a three-element array, never a collapsed scalar' {
        $unitNames = Get-SmoothRelayUnitNames
        , $unitNames | Should -BeOfType [array]
        $unitNames.Count | Should -Be 3
    }

    It 'Get-SmoothRelayUnitNames returns a copy -- mutating one caller''s array never changes the next caller''s list' {
        $firstCopy = Get-SmoothRelayUnitNames
        $firstCopy[1] = 'tampered.service'

        $secondCopy = Get-SmoothRelayUnitNames
        $secondCopy[1] | Should -Be 'smooth-youtube@lv.service'
    }

    It 'Get-SmoothRelayYoutubeChannels derives exactly lv and ru, in unit-list order, each paired with its literal unit name' {
        $channels = Get-SmoothRelayYoutubeChannels

        @($channels).Count | Should -Be 2
        $channels[0].ChannelId | Should -Be 'lv'
        $channels[0].UnitName | Should -Be 'smooth-youtube@lv.service'
        $channels[1].ChannelId | Should -Be 'ru'
        $channels[1].UnitName | Should -Be 'smooth-youtube@ru.service'
    }

    It 'Get-SmoothRelayYoutubeChannels never offers the ingest unit as a channel' {
        $channels = Get-SmoothRelayYoutubeChannels
        @($channels | Where-Object { $_.UnitName -eq 'smooth-ingest-tcp.service' }).Count | Should -Be 0
    }

    It 'the module imports nothing (safe inside the probe host''s throwaway child runspace, Clock.psm1 precedent)' {
        $moduleSourceLines = Get-Content -LiteralPath $script:SmoothRelayUnitsModulePath
        $liveSourceLines = $moduleSourceLines | Where-Object { $_ -notmatch '^\s*#' }
        ($liveSourceLines -join "`n") | Should -Not -Match 'Import-Module'
    }
}
