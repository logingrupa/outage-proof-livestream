# Integration.ConfirmedPusher.Tests.ps1 (against the real receiver: Integration.RealReceiver)
# RELAY_PROTOCOL=confirmed end to end on this PC: the real loop (lib/ConfirmedPusher.psm1)
# against Start-FakeDeliveryReceiver, which follows docs/confirmed-delivery-plan.md. Every
# recording is random bytes, so SHA-256 equality proves that no byte was skipped, repeated
# or reordered. No ffmpeg. The hard-kill test runs the real pusher.ps1 as a process.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'DeliveryTestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Logging.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/ControlFlag.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryMarkers.psm1') -Force

    . (Join-Path $PSScriptRoot 'ConfirmedPusherScenario.ps1')
}

Describe 'Confirmed pusher' -Tag 'Integration' {

    BeforeEach { Open-Scenario }

    AfterEach { Close-Scenario }

    It 'sends a growing recording whose length is no multiple of 188, through split ACKs, and exits 0 only when all of it is confirmed' {
        Initialize-Scenario
        $script:Receiver.Control.SplitAnswers = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 500001
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        foreach ($round in 1..10) {
            Add-RandomBytes -Path $script:RecordingPath -Count 7777
            Start-Sleep -Milliseconds 100
        }
        Set-Request 'stopped'

        Wait-Exit | Should -Be 0

        $stored = Get-Stored
        $stored.Count | Should -Be 1
        $stored[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        $stored[0].IsDone | Should -BeTrue
        $delivery = Get-Delivery
        $delivery.phase | Should -Be 'finished'
        $delivery.confirmedBytes | Should -Be $stored[0].Length
        $delivery.recordedBytes | Should -Be $stored[0].Length
        $delivery.recordBytesPerSecond | Should -BeGreaterThan 0
        $delivery.channels.main.state | Should -Be 'sending'
    }

    It 'survives hard kills of the real pusher process at arbitrary moments with equal SHA-256' {
        Initialize-Scenario
        $pusherPath = New-TestTunedPusherCopy -RecordingFilePath $script:RecordingPath -RelayPort $script:Receiver.Port -RelayProtocol 'confirmed' `
            -StateFilePath (Join-Path $script:Settings.StateDirectory 'offset.json') -ControlFilePath $script:Settings.ControlFilePath
        $process = $null
        try {
            Add-RandomBytes -Path $script:RecordingPath -Count 3000000
            foreach ($killNumber in 1..3) {
                $lengthBefore = Get-StoredByteCount
                $process = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $pusherPath) -PassThru -WindowStyle Hidden
                Wait-Until { (Get-StoredByteCount) -gt $lengthBefore } "bytes from run $killNumber"
                Add-RandomBytes -Path $script:RecordingPath -Count 1500001
                Start-Sleep -Milliseconds (Get-Random -Minimum 20 -Maximum 400)
                Stop-Process -Id $process.Id -Force
                $process.WaitForExit()
            }

            Set-Request 'stopped'
            $process = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $pusherPath) -PassThru -WindowStyle Hidden
            $null = $process.Handle
            $process.WaitForExit(60000) | Should -BeTrue
            $process.ExitCode | Should -Be 0

            $stored = Get-Stored
            $stored.Count | Should -Be 1
            $stored[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        } finally {
            if ($process -and -not $process.HasExited) { Stop-Process -Id $process.Id -Force }
            Remove-Item -LiteralPath $pusherPath -Force
        }
    }

    It 'sends the final tail again when it left this PC but never arrived' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 900007
        $script:Receiver.Control.LoseDataFromByte = 860000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'

        Wait-Exit | Should -Be 0

        $script:Receiver.Control.LostByteCount | Should -BeGreaterThan 0
        (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
    }

    It 'reconnects when the relay accepts and then stays silent' {
        Initialize-Scenario -Overrides @{ SilenceTimeoutSeconds = 0.8 }
        Add-RandomBytes -Path $script:RecordingPath -Count 300001
        $script:Receiver.Control.IsSilent = $true
        Start-Scenario
        Wait-Until { (Get-PusherLog) -match 'no answer from the relay' } 'the silence to be noticed'
        (Get-Delivery).networkUp | Should -BeFalse

        $script:Receiver.Control.IsSilent = $false
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0
        (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
    }

    It 'takes over from a half-open upload of the same segment' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 300000
        $segmentId = Get-ExpectedSegmentId $script:RecordingPath
        $deadClient = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $script:Receiver.Port)
        try {
            $hello = [System.Text.Encoding]::ASCII.GetBytes("HELLO 1 $segmentId`n")
            $deadClient.GetStream().Write($hello, 0, $hello.Length)
            Wait-Until { $script:Receiver.Control.Commands.Count -gt 0 } 'the dead client to hold the slot'

            Start-Scenario
            Wait-Until { $script:Receiver.Control.Commands -contains "TAKEOVER $segmentId" } 'the takeover'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0
            (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        } finally {
            $deadClient.Dispose()
        }
    }

    It 'keeps two recordings from an outage on the list, across a kill, and sends them oldest first' {
        Initialize-Scenario
        $script:Receiver.Control.IsUnreachable = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 400001
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the first recording'
        $secondPath = Join-Path $script:Settings.RecordingFolderPath 'two.ts'
        Add-RandomBytes -Path $secondPath -Count 300005
        Wait-Until { (Get-Unfinished).Count -eq 2 } 'the second recording'
        Wait-Until { (Get-Delivery).queuedBytes -eq 300005 } 'the queued bytes in the stats'
        Stop-PusherAbruptly

        $script:Receiver.Control.IsUnreachable = $false
        $script:Receiver.Control.Commands.Clear()
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the first recording to be finished'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        $stored = Get-Stored
        $stored.Count | Should -Be 2
        $stored[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        $stored[1].Sha256 | Should -BeExactly (Get-Sha256 $secondPath)
        $commandWords = @($script:Receiver.Control.Commands | ForEach-Object { ($_ -split ' ')[0] })
        ($commandWords -join ' ') | Should -BeExactly 'HELLO FINISH HELLO FINISH'
    }

    It 'finds a recording that started and ended while the pusher was down' {
        Initialize-Scenario
        $script:Receiver.Control.IsUnreachable = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 100001
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the first recording'
        Stop-PusherAbruptly
        foreach ($name in @('two.ts', 'three.ts')) {
            Add-RandomBytes -Path (Join-Path $script:Settings.RecordingFolderPath $name) -Count 100003
        }

        $script:Receiver.Control.IsUnreachable = $false
        Start-Scenario
        Wait-Until { (Get-Stored).Count -eq 3 } 'all three recordings'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0
        @((Get-Stored) | Where-Object { $_.IsDone }).Count | Should -Be 3
    }

    It 'Skip to live finishes the old segment at the size the VPS has and continues at the 188-aligned live edge' {
        Initialize-Scenario
        $script:Receiver.Control.LoseDataFromByte = 200000
        Add-RandomBytes -Path $script:RecordingPath -Count 600000
        Start-Scenario
        Wait-Until { $script:Receiver.Control.LostByteCount -gt 0 } 'the outage'
        $script:Receiver.Control.IsUnreachable = $true
        Start-Sleep -Milliseconds 200
        Stop-PusherAbruptly
        $storedBeforeSkip = (Get-Stored)[0].Length
        Set-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive

        $script:Receiver.Control.IsUnreachable = $false
        Start-Scenario
        Wait-Until { -not (Test-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive) } 'the request to be taken'
        Add-RandomBytes -Path $script:RecordingPath -Count 50001
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        $liveBase = 600000 - (600000 % 188)
        $stored = Get-Stored
        $stored.Count | Should -Be 2
        $stored[0].Length | Should -Be $storedBeforeSkip
        $stored[0].IsDone | Should -BeTrue
        $stored[1].Id | Should -BeLike ('*-{0:D14}' -f $liveBase)
        $stored[1].Length | Should -Be (650001 - $liveBase)
        $stored[1].IsDone | Should -BeTrue
    }

    It 'Stop now retries through an outage, marks the segment, sends nothing more and exits 5' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 400000
        Start-Scenario
        Wait-Until { (Get-Stored).Count -eq 1 } 'the upload'
        $script:Receiver.Control.IsUnreachable = $true
        Set-Request 'stopped-now'
        Start-Sleep -Milliseconds 700
        $script:Receiver.Control.IsUnreachable = $false

        Wait-Exit | Should -Be 5

        (Get-Stored)[0].IsStopped | Should -BeTrue
        (Get-Stored)[0].IsDone | Should -BeFalse
        (Get-Unfinished).Count | Should -Be 0 -Because 'a stopped recording must not open the next service'
        (Get-Delivery).phase | Should -Be 'stopped'
    }

    It 'Stop now gives up on an unreachable VPS in bounded time and says so' {
        Initialize-Scenario -Overrides @{ StopNowMaxDurationSeconds = 1.0 }
        $script:Receiver.Control.IsUnreachable = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped-now'

        Wait-Exit | Should -Be 5

        (Get-Content -LiteralPath $script:Settings.StatsFilePath -Raw | ConvertFrom-Json).lastClassificationCause | Should -Be 'StopNotConfirmed'
    }

    It 'Stop now after Finish still reaches the VPS, because YouTube may be playing the buffer' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        Set-Request 'stopped-now'
        Start-Scenario
        Wait-Exit | Should -Be 5
        (Get-Stored)[0].IsStopped | Should -BeTrue
    }

    It 'Finish and Start on the same growing recording continues in a new segment without a gap' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Set-Request 'streaming'
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up again'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        $continuedBase = 100000 - (100000 % 188)
        $stored = Get-Stored
        $stored[0].Length | Should -Be 100000
        $stored[1].Id | Should -BeLike ('*-{0:D14}' -f $continuedBase)
        $stored[1].Length | Should -Be (200000 - $continuedBase)
    }

    It 'treats a segment as complete when the VPS has more than this PC, and never restarts it' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        $segmentId = Get-ExpectedSegmentId $script:RecordingPath
        Add-RandomBytes -Path (Join-Path $script:Receiver.Directory "session-$segmentId.ts") -Count 150000
        Start-Scenario

        Wait-Until { (Get-Stored)[0].IsDone } 'FINISH'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0
        (Get-Stored)[0].Length | Should -Be 150000
        (Get-Stored).Count | Should -Be 1 -Because 'the shorter local file is not a new recording'
    }

    It 'streams a new recording made after the clock was set back, <When>' -ForEach @(
        @{ When = 'while the pusher runs'; IsRestarted = $false }
        @{ When = 'when the pusher starts later'; IsRestarted = $true }
    ) {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 100001
        Start-Scenario
        Wait-Until { (Get-Stored).Count -eq 1 } 'the first recording'
        if ($IsRestarted) {
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0
            Set-Request 'streaming'
        }
        $secondPath = Join-Path $script:Settings.RecordingFolderPath 'two.ts'
        Add-RandomBytes -Path $secondPath -Count 1000
        [System.IO.File]::SetCreationTimeUtc($secondPath, [DateTime]::UtcNow.AddMinutes(-10))
        if ($IsRestarted) { Start-Scenario }
        Wait-Until {
            Add-RandomBytes -Path $secondPath -Count 5000
            [System.IO.File]::SetLastWriteTimeUtc($secondPath, [DateTime]::UtcNow.AddMinutes(-9))
            Start-Sleep -Milliseconds 200
            (Get-Stored).Count -eq 2
        } 'the second recording'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        $stored = Get-Stored
        $stored[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        $stored[1].Sha256 | Should -BeExactly (Get-Sha256 $secondPath)
        $stored[1].IsDone | Should -BeTrue
    }

    It 'gives the growing recording a new id when the VPS calls it superseded, and loses nothing' {
        Initialize-Scenario
        $newerId = '{0:yyyyMMdd-HHmmss}-ffffffff-00000000000000' -f [DateTime]::UtcNow.AddMinutes(30)
        [System.IO.File]::WriteAllBytes((Join-Path $script:Receiver.Directory "session-$newerId.ts"), [byte[]] @())
        Add-RandomBytes -Path $script:RecordingPath -Count 100001
        Start-Scenario
        Wait-Until {
            Add-RandomBytes -Path $script:RecordingPath -Count 5000
            Start-Sleep -Milliseconds 100
            (Get-Stored).Count -eq 2
        } 'an accepted id'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        $stored = Get-Stored
        $stored[0].Id | Should -BeExactly $newerId
        $stored[1].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        $stored[1].IsDone | Should -BeTrue
    }

    It 'drops an old recording the VPS refuses as superseded and does not pick it up again' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        [System.IO.File]::WriteAllBytes((Join-Path $script:Receiver.Directory 'session-99991231-235959-ffffffff-00000000000000.ts'), [byte[]] @())
        Start-Scenario

        Wait-Until { (Get-PusherLog) -match 'already has a newer one' } 'the refusal'
        $script:Receiver.Control.Commands.Clear()
        Start-Sleep -Seconds 2
        $script:Receiver.Control.Commands.Count | Should -Be 0
        (Get-Unfinished).Count | Should -Be 0
    }

    It 'ends by itself with exit 0 when OBS is gone and the recording stopped growing' {
        Initialize-Scenario -Overrides @{ GrowthStallSustainedWindowSeconds = 2; ObsLivenessProvider = { $false } }
        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Start-Scenario
        Wait-RecordingMeasured
        Add-RandomBytes -Path $script:RecordingPath -Count 100001

        Wait-Exit | Should -Be 0
        (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
    }

    It 'gives up with exit 3 when the VPS never returns after Finish, and the next Start delivers the rest' {
        Initialize-Scenario -Overrides @{ FinishMaxDurationSeconds = 1.5 }
        $script:Receiver.Control.IsUnreachable = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 100001
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 3
        (Get-Unfinished).Count | Should -Be 1

        $script:Receiver.Control.IsUnreachable = $false
        Start-Scenario
        Wait-Exit | Should -Be 0
        (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
    }

    It 'shows no channel before the first ACK, then exactly those the VPS reports, also when they change on a reconnect' {
        Initialize-Scenario
        $script:Receiver.Control.IsUnreachable = $true
        $script:Receiver.Control.ChannelNames = @('main')
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        Start-Scenario
        Wait-RecordingMeasured
        @((Get-Delivery).channels.PSObject.Properties).Count | Should -Be 0

        $script:Receiver.Control.IsUnreachable = $false
        Wait-Until { (Get-Delivery).channels.PSObject.Properties.Name -join ' ' -eq 'main' } 'one channel'
        $script:Receiver.Control.IsUnreachable = $true
        $script:Receiver.Control.ChannelNames = @('es', 'main', 'en', '4')
        Start-Sleep -Milliseconds 300
        $script:Receiver.Control.IsUnreachable = $false
        Wait-Until { (@((Get-Delivery).channels.PSObject.Properties.Name) -join ' ') -eq 'es main en 4' } 'four channels in the order of the VPS'
    }

    Context 'After the last FINISH, while YouTube plays the buffer' {

        BeforeEach {
            Initialize-Scenario -Overrides @{ PlayoutSilenceSeconds = 2.0 }
            $script:Receiver.Control.BufferedBytes = 5000
            Add-RandomBytes -Path $script:RecordingPath -Count 100001
            Start-Scenario
            Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
            Set-Request 'stopped'
            Wait-Until { (Get-Delivery).phase -eq 'finished' } 'the finished phase'
        }

        It 'stays connected, also across a drop, and exits 0 when both channels are empty' {
            $script:Receiver.Control.IsUnreachable = $true
            Start-Sleep -Milliseconds 300
            $script:Receiver.Control.IsUnreachable = $false
            Start-Sleep -Milliseconds 2500
            $script:Pusher.AsyncResult.IsCompleted | Should -BeFalse
            (Get-Delivery).channels.second.bufferedBytes | Should -Be 5000

            $script:Receiver.Control.BufferedBytes = 0
            Wait-Exit | Should -Be 0
            (Get-Delivery).channels.second.bufferedBytes | Should -Be 0
            (Get-Stored)[0].IsDone | Should -BeTrue
        }

        It 'exits 0 when the VPS stays silent' {
            $script:Receiver.Control.IsUnreachable = $true
            Wait-Exit | Should -Be 0
        }

        It 'exits 0 when a new recording starts, and leaves it to the supervisor' {
            Add-RandomBytes -Path (Join-Path $script:Settings.RecordingFolderPath 'two.ts') -Count 1000
            Wait-Exit | Should -Be 0
            (Get-Stored).Count | Should -Be 1
            (Get-Content -LiteralPath $script:Settings.StatsFilePath -Raw | ConvertFrom-Json).recordingFilePath | Should -Be $script:RecordingPath
        }

        It 'streams the next recording at once when Start is pressed' {
            Set-Request 'streaming'
            Wait-Until { (Get-Delivery).phase -eq 'waiting' } 'the waiting phase' -TimeoutSeconds 3
            Add-RandomBytes -Path (Join-Path $script:Settings.RecordingFolderPath 'two.ts') -Count 1000
            Wait-Until { (Get-Stored).Count -eq 2 } 'the next recording' -TimeoutSeconds 4
        }

        It 'Stop now still stops YouTube' {
            Set-Request 'stopped-now'
            Wait-Exit | Should -Be 5
            (Get-Stored)[0].IsStopped | Should -BeTrue
        }
    }

    It 'publishes stats at least once a second while <Command> is unanswered' -ForEach @(
        @{ Command = 'FINISH'; Request = 'stopped'; ExitCode = 0 }
        @{ Command = 'STOP'; Request = 'stopped-now'; ExitCode = 5 }
    ) {
        Initialize-Scenario
        $script:Receiver.Control.HoldCommands = $true
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request $Request
        Wait-Until { $script:Receiver.Control.Commands -like "$Command *" } $Command

        $updateTimes = foreach ($sample in 1..30) {
            (Get-Content -LiteralPath $script:Settings.StatsFilePath -Raw | ConvertFrom-Json).updatedEpochSeconds
            Start-Sleep -Milliseconds 100
        }
        $gaps = foreach ($index in 1..($updateTimes.Count - 1)) { $updateTimes[$index] - $updateTimes[$index - 1] }
        ($gaps | Measure-Object -Maximum).Maximum | Should -BeLessThan 1.0
        ($updateTimes[-1] - $updateTimes[0]) | Should -BeGreaterThan 2.0

        $script:Receiver.Control.HoldCommands = $false
        Wait-Exit | Should -Be $ExitCode
    }

    It 'waits instead of sending an old recording that was never on the list' {
        Initialize-Scenario
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        [System.IO.File]::SetLastWriteTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddDays(-7))
        Start-Scenario

        Wait-Until { (Test-Path -LiteralPath $script:Settings.StatsFilePath) -and (Get-Delivery).phase -eq 'waiting' } 'the waiting phase'
        Start-Sleep -Seconds 1
        $script:Receiver.Control.Commands.Count | Should -Be 0
    }
}
