# Integration.RealReceiver.Tests.ps1
# The real pusher against the real VPS receiver (tools/smooth-relay/smooth-receiver.py) on
# this PC, with a TCP proxy between them in place of the ssh tunnel. This is where the two
# sides of docs/confirmed-delivery-plan.md meet; everything else tests one side against a
# stand-in. Random free ports only.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'DeliveryTestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Logging.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/ControlFlag.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryMarkers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/ConfirmedDelivery.psm1') -Force

    function Start-Receiver { $script:Receiver = Start-RealDeliveryReceiver -Directory (Join-Path $script:WorkDirectory 'vps') -Port $script:ReceiverPort }

    function Start-PusherProcess {
        $script:PusherProcess = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $script:PusherPath) -PassThru -WindowStyle Hidden
        $null = $script:PusherProcess.Handle
    }

    function Add-RecordingFor([double] $Seconds) {
        $end = [DateTime]::UtcNow.AddSeconds($Seconds)
        while ([DateTime]::UtcNow -lt $end) {
            Add-RandomBytes -Path $script:RecordingPath -Count (Get-Random -Minimum 20000 -Maximum 60000)
            Start-Sleep -Milliseconds 50
        }
    }

    function Set-EverythingPlayed {
        # What the readers write once they have fed the newest segment to YouTube.
        $newestVideo = Get-ChildItem -LiteralPath $script:Receiver.Directory -Filter 'session-*.ts' | Sort-Object Name | Select-Object -Last 1
        foreach ($channel in 'main', 'second') {
            [System.IO.File]::WriteAllText((Join-Path $script:Receiver.OffsetDirectory "$channel.offset"), "$($newestVideo.Name) $($newestVideo.Length)")
        }
    }

    function Get-FinishOutcome([string] $SegmentId, [long] $LengthBytes) {
        $command = Start-DeliveryFinish -HostName '127.0.0.1' -Port $script:ReceiverPort -SegmentId $SegmentId -LengthBytes $LengthBytes
        Wait-Until { $null -ne ($script:Answer = Receive-DeliveryAnswer -Command $command) } 'the answer to FINISH'
        return $script:Answer.Outcome
    }
}

Describe 'Real pusher and real receiver' -Tag 'Integration' {

    BeforeEach {
        $script:WorkDirectory = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N').Substring(0, 8))
        Set-LogDirectory (Join-Path $script:WorkDirectory 'test-logs')
        $script:ReceiverPort = Get-FreeRelayPort
        $script:Proxy = Start-TcpProxy -TargetPort $script:ReceiverPort
        $script:Settings = New-ConfirmedPusherTestSettings -WorkDirectory $script:WorkDirectory -RelayPort $script:Proxy.Port
        $script:RecordingPath = Join-Path $script:Settings.RecordingFolderPath 'one.ts'
        $script:PusherProcess = $null
        $script:PusherPath = $null
        $script:Receiver = $null
    }

    AfterEach {
        if ($script:PusherProcess -and -not $script:PusherProcess.HasExited) { Stop-Process -Id $script:PusherProcess.Id -Force }
        if ($script:PusherPath) { Remove-Item -LiteralPath $script:PusherPath -Force }
        Stop-TcpProxy -Proxy $script:Proxy
        Stop-RealDeliveryReceiver -Receiver $script:Receiver
    }

    It 'delivers a growing recording with equal SHA-256 through connection drops, a receiver kill and a pusher kill' {
        $script:PusherPath = New-TestTunedPusherCopy -RecordingFilePath $script:RecordingPath -RelayPort $script:Proxy.Port -RelayProtocol 'confirmed' `
            -StateFilePath (Join-Path $script:Settings.StateDirectory 'offset.json') -ControlFilePath $script:Settings.ControlFilePath
        Start-Receiver
        Add-RandomBytes -Path $script:RecordingPath -Count 2000000
        Start-PusherProcess
        Wait-Until { (Get-StoredSegments -Receiver $script:Receiver).Length -gt 0 } 'the first bytes on the VPS'

        foreach ($drop in 1..4) {
            Add-RecordingFor -Seconds 1
            $script:Proxy.Control.IsCut = $true
            Add-RecordingFor -Seconds 0.4
            $script:Proxy.Control.IsCut = $false
        }

        Add-RecordingFor -Seconds 2
        Stop-RealDeliveryReceiver -Receiver $script:Receiver
        Add-RecordingFor -Seconds 1
        Start-Receiver

        Add-RecordingFor -Seconds 3
        Stop-Process -Id $script:PusherProcess.Id -Force
        $script:PusherProcess.WaitForExit()
        Add-RecordingFor -Seconds 1
        Start-PusherProcess
        Add-RecordingFor -Seconds 3
        Add-RandomBytes -Path $script:RecordingPath -Count 101

        Set-PusherDesiredState -ControlFilePath $script:Settings.ControlFilePath -DesiredState 'stopped'
        Wait-Until { (Get-StoredSegments -Receiver $script:Receiver).IsDone } 'FINISH' -TimeoutSeconds 60
        Set-EverythingPlayed
        $script:PusherProcess.WaitForExit(20000) | Should -BeTrue
        $script:PusherProcess.ExitCode | Should -Be 0

        $stored = @(Get-StoredSegments -Receiver $script:Receiver)
        $stored.Count | Should -Be 1
        $stored[0].Length | Should -Be (Get-Item -LiteralPath $script:RecordingPath).Length
        $stored[0].Sha256 | Should -BeExactly (Get-FileHash -LiteralPath $script:RecordingPath -Algorithm SHA256).Hash
    }

    It 'finishes a skipped, never sent segment with length 0, and a repeated FINISH is OK' {
        Add-RandomBytes -Path $script:RecordingPath -Count 300000
        $pusher = Start-ConfirmedPusherInBackground -Settings $script:Settings
        Wait-Until { (Read-DeliveryState -StateDirectory $script:Settings.StateDirectory).Segments.Count -eq 1 } 'the recording to be picked up'
        $pusher.PowerShell.Stop()
        $pusher.PowerShell.Dispose()
        Set-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive

        Start-Receiver
        $pusher = Start-ConfirmedPusherInBackground -Settings $script:Settings
        Wait-Until { -not (Test-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive) } 'the request to be taken'
        Add-RandomBytes -Path $script:RecordingPath -Count 50001
        Set-PusherDesiredState -ControlFilePath $script:Settings.ControlFilePath -DesiredState 'stopped'
        Wait-Until { @(Get-StoredSegments -Receiver $script:Receiver | Where-Object IsDone).Count -eq 2 } 'both segments to be done'
        Set-EverythingPlayed
        Wait-ConfirmedPusherExit -Pusher $pusher | Should -Be 0

        $stored = @(Get-StoredSegments -Receiver $script:Receiver)
        $stored[0].Length | Should -Be 0
        $stored[1].Length | Should -Be (350001 - (300000 - 300000 % 188))
        Get-FinishOutcome $stored[0].Id 0 | Should -Be 'OK'
        Get-FinishOutcome $stored[1].Id $stored[1].Length | Should -Be 'OK'
        Get-FinishOutcome $stored[1].Id 1 | Should -Be 'ERROR'
    }

    It 'a PC that lost its list goes on in the segment the real receiver names, without a replay' {
        Add-RandomBytes -Path $script:RecordingPath -Count 300000
        $firstId = (Add-DeliverySegment -DeliveryState (Read-DeliveryState -StateDirectory $script:WorkDirectory) -RecordingFilePath $script:RecordingPath).segmentId
        Start-Receiver
        $laterPath = Join-Path $script:Receiver.Directory "session-$($firstId.Substring(0, 25))00000000018800.ts"
        [System.IO.File]::WriteAllBytes($laterPath, [byte[]] [System.IO.File]::ReadAllBytes($script:RecordingPath)[18800..99999])
        $pusher = Start-ConfirmedPusherInBackground -Settings $script:Settings
        Wait-Until { (Get-Item -LiteralPath $laterPath).Length -eq 281200 } 'the rest of the recording'
        Set-PusherDesiredState -ControlFilePath $script:Settings.ControlFilePath -DesiredState 'stopped'
        Wait-Until { (Get-StoredSegments -Receiver $script:Receiver).IsDone } 'FINISH'
        Set-EverythingPlayed

        Wait-ConfirmedPusherExit -Pusher $pusher | Should -Be 0
        @(Get-StoredSegments -Receiver $script:Receiver).Count | Should -Be 1
    }

    It 'Stop now reaches the real receiver' {
        Start-Receiver
        Add-RandomBytes -Path $script:RecordingPath -Count 300000
        $pusher = Start-ConfirmedPusherInBackground -Settings $script:Settings
        Wait-Until { (Get-StoredSegments -Receiver $script:Receiver).Length -gt 0 } 'the upload'
        Set-PusherDesiredState -ControlFilePath $script:Settings.ControlFilePath -DesiredState 'stopped-now'

        Wait-ConfirmedPusherExit -Pusher $pusher | Should -Be 5
        (Get-StoredSegments -Receiver $script:Receiver).IsStopped | Should -BeTrue
    }
}
