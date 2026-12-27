# SegmentConnection.Tests.ps1
# The invariants of lib/SegmentConnection.psm1 whose violation would lose video. They cannot
# happen through the real socket module, which refuses such numbers first, so the session is
# built by hand here.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'DeliveryTestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Logging.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryContext.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/SegmentConnection.psm1') -Force
}

Describe 'SegmentConnection invariants' -Tag 'Quick' {

    BeforeEach {
        $workDirectory = Join-Path $TestDrive ([Guid]::NewGuid())
        Set-LogDirectory (Join-Path $workDirectory 'logs')
        $script:Context = New-DeliveryContext -Settings (New-ConfirmedPusherTestSettings -WorkDirectory $workDirectory -RelayPort 1)
        $recordingPath = Join-Path $workDirectory 'recordings/one.ts'
        Add-RandomBytes -Path $recordingPath -Count 1000
        $script:Segment = Add-DeliverySegment -DeliveryState $script:Context.DeliveryState -RecordingFilePath $recordingPath
        $script:Segment.confirmedBytes = [long] 500
        $script:Segment.isAbandoned = $true   # no recording needs to be open
        $script:Context.Session = [pscustomobject]@{
            RelayOffset = [long] 500; SentBytes = [long] 800; ConfirmedBytes = [long] 600; LastAcknowledgementEpochSeconds = $null; Channels = $null
        }
    }

    It 'takes over a confirmed count that rises within the bytes sent' {
        Update-ActiveConfirmation -Context $script:Context

        $script:Segment.confirmedBytes | Should -Be 600
    }

    It 'throws when <Name>' -ForEach @(
        @{ Name = 'the confirmed count goes down'; ConfirmedBytes = 499; Message = '*went down*' }
        @{ Name = 'the confirmed count exceeds the bytes sent'; ConfirmedBytes = 801; Message = '*exceed the bytes sent*' }
    ) {
        $script:Context.Session.ConfirmedBytes = [long] $ConfirmedBytes

        { Update-ActiveConfirmation -Context $script:Context } | Should -Throw -ExpectedMessage $Message
        $script:Segment.confirmedBytes | Should -Be 500
    }

    It 'accepts a smaller OFFSET as the new position, but throws when sending would start beyond it' {
        $script:Context.Session.RelayOffset = [long] 300
        $script:Context.Session.SentBytes = [long] 300
        Confirm-RelayOffset -Context $script:Context
        $script:Segment.confirmedBytes | Should -Be 300

        $script:Context.IsOffsetHandled = $false
        $script:Context.Session.SentBytes = [long] 301
        { Confirm-RelayOffset -Context $script:Context } | Should -Throw -ExpectedMessage '*beyond the 300 bytes the VPS has*'
    }
}
