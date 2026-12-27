# Integration.ExplicitStop.Tests.ps1
# End-to-end proof for the locked design extension item 6: stop = DRAIN, then stop.
# Driven against the REAL wired pusher.ps1 (a test-tuned copy; production pusher.ps1
# is never modified) with a real ffmpeg receiver (see RelayReceiverHelpers.psm1) and a real
# OBS-simulating writer, mirroring tests/Integration.Rotation.Tests.ps1's structure.
#
# THE SCENARIO THIS FILE EXISTS FOR. stop.ps1 sets desired=stopped, but pusher.ps1
# only ever exits on its OWN end-of-service heuristics (OBS liveness + growth stall).
# Press Stop while OBS is still recording and today the pusher streams on regardless:
# Stop stops nothing. The fix must not be a kill, and that is load-bearing -- during
# catch-up the pusher is BEHIND LIVE (7689s behind in the phase-4 outage test), so a
# kill abandons the whole un-sent backlog. Deliberate content loss, in the one system
# whose entire reason to exist is zero content loss.
#
# HOW THE HEURISTICS ARE RULED OUT AS AN EXPLANATION. Every scenario here forces
# $obsLivenessOverride = { $true }: a live OBS is never end-of-service (D-07/D-08), so
# Get-EndOfServiceDecision returns Continue no matter how long growth stalls. The
# growth-stall windows are left at their production values (30s/90s) as well. That
# means NEITHER heuristic can fire, ever, in any test in this file -- so a pusher that
# drains and exits 0 here can only have done it because of the operator's explicit
# signal. Without that control, a passing test would prove nothing: it could just be
# end-detection firing on its own.
#
# The recording starts with a backlog, so the pusher is in sustained ReadFast when Stop is
# pressed -- the miniature of the 7689s-behind case, and the state in which
# BOTH existing call sites of the end-of-service gate are unreachable (the Wait-pacing
# branch and the no-stable-chunk branch are both idle-path only). A stop signal wired
# only into those two call sites passes every unit test and still hangs here.
#
# The cap is 1.5x, the shipped default. A cap under 1.0x is refused by the config, and the
# drain obeys the cap (15-01), so with one it could never catch up with a recording that is
# still growing. This file used 0.5x and passed only when the pusher overestimated the
# recording's rate more than twofold.

BeforeAll {
    $script:RepoRootPath          = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:LoggingModulePath     = Join-Path $script:RepoRootPath 'lib/Logging.psm1'
    $script:OffsetStoreModulePath = Join-Path $script:RepoRootPath 'lib/OffsetStore.psm1'
    $script:ControlFlagModulePath = Join-Path $script:RepoRootPath 'lib/ControlFlag.psm1'
    $script:StatsStoreModulePath  = Join-Path $script:RepoRootPath 'lib/StatsStore.psm1'
    $script:TestHelpersModulePath = Join-Path $PSScriptRoot 'TestHelpers.psm1'

    # One sample for all tests, longer than any recording here (see Integration.Rotation.Tests.ps1).
    Import-Module $script:TestHelpersModulePath -Force
    $script:SamplePath = New-SampleMpegtsFile -OutputPath (Join-Path $TestDrive 'sample.ts') -DurationSeconds 600
}

Describe 'Pusher explicit stop: drain the backlog, then exit 0 (locked extension item 6)' -Tag 'Integration' {

    BeforeEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module ControlFlag -ErrorAction SilentlyContinue
        Remove-Module StatsStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Set-LogDirectory (Join-Path $TestDrive 'state/logs')
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:ControlFlagModulePath -Force
        Import-Module $script:StatsStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module ControlFlag -ErrorAction SilentlyContinue
        Remove-Module StatsStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
    }

    It 'drains the un-sent backlog and exits 0 when the operator stops while OBS is still recording and the pusher is behind live' {
        $testWorkDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        New-Item -ItemType Directory -Path $testWorkDirectory -Force | Out-Null
        $recordingFolderPath = Join-Path $testWorkDirectory 'recordings'
        New-Item -ItemType Directory -Path $recordingFolderPath -Force | Out-Null
        $recordingPath = Join-Path $recordingFolderPath 'recording-001.ts'
        $receivedPath  = Join-Path $testWorkDirectory 'received.ts'
        $statePath     = Join-Path $testWorkDirectory 'offset.json'
        $controlPath   = Join-Path $testWorkDirectory 'control.json'
        $statsPath     = Join-Path $testWorkDirectory 'stats.json'
        $initialBacklogBytes = 20 * 18800   # about 6 s of recording
        $targetHighSeconds   = 2            # above this the pusher is in ReadFast

        $listenPort = Get-FreeRelayPort
        # The backlog exists from the start, and the writer outlives the whole assertion window:
        # OBS is STILL RECORDING when the operator presses Stop -- that is the gap being closed.
        $writer   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath `
            -InitialBytes $initialBacklogBytes
        $listener = Start-TcpListener -Port $listenPort -OutputPath $receivedPath

        # The pusher must be RUNNING, not idle, when the test starts: the supervisor is
        # the component that gates on 'streaming', so the flag starts at streaming here.
        Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'streaming'

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -RelayProtocol 'tcp' -StateFilePath $statePath -ControlFilePath $controlPath `
            -CatchUpMultiplier 1.5 -TargetHighSeconds $targetHighSeconds -ObsLivenessOverrideLiteral '{ $true }'
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            # Confirm real bytes are really flowing to the real listener before stopping.
            Wait-ForPusher -Pusher $pusherHandle -What 'the recording reaches the receiver' -Condition { (Get-FileLength $receivedPath) -ge 18800 }

            $lengthBeforeStop = (Get-Item -LiteralPath $recordingPath).Length
            $offsetBeforeStop = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetBeforeStop | Should -BeGreaterThan 0

            # The pusher must be BEHIND LIVE at the moment of the stop -- otherwise
            # there is no backlog and "drains the backlog" is vacuously true.
            $offsetBeforeStop | Should -BeLessThan $lengthBeforeStop -Because 'there must be un-sent bytes on disk at the instant Stop is pressed'
            (Read-PusherStats -StatsFilePath $statsPath).secondsBehindLive | Should -BeGreaterThan $targetHighSeconds -Because 'Stop must arrive during catch-up, where the idle-path gates are never reached'

            # THE OPERATOR PRESSES STOP. Same module, same flag, same seam stop.ps1 and
            # Phase 5's dashboard Stop button write.
            Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'stopped'

            # OBS is forced alive and the recording keeps growing, so neither heuristic can
            # account for this exit; the log names the signal that did.
            Wait-ForPusher -Pusher $pusherHandle -What 'an explicit operator stop winds the pusher down while OBS keeps recording' -Condition { $pusherHandle.Process.HasExited }
            $pusherHandle.Process.ExitCode | Should -Be 0 -Because 'a drained explicit stop is a clean end-of-service, and the supervisor stays down on exit 0'
            $pusherLog = Get-TestPusherLog -Pusher $pusherHandle
            $pusherLog | Should -Match 'Explicit operator stop'
            $pusherLog | Should -Not -Match 'End-of-service detected'

            # OBS was still recording the whole time -- proving no growth stall could
            # have driven this, and that the writer never had to die for Stop to work.
            $writer.Process.HasExited | Should -BeFalse -Because 'the whole gap is that Stop does nothing while OBS is still recording'
            (Get-Item -LiteralPath $recordingPath).Length | Should -BeGreaterThan $lengthBeforeStop -Because 'the recording kept growing across the stop, so growth never stalled'

            Wait-ReceiverEnd -Process $listener

            $committedState = Restore-PusherOffset -StateFilePath $statePath

            # ZERO CONTENT LOSS -- the assertion this entire extension exists for. A cut
            # (plain kill) leaves the offset exactly where it was when Stop was pressed;
            # a drain carries it past every byte that was already on disk at that moment.
            $committedState.byteOffset | Should -BeGreaterThan $offsetBeforeStop -Because 'a kill would abandon the un-sent backlog -- the drain must keep sending after the stop signal'
            $committedState.byteOffset | Should -BeGreaterOrEqual $lengthBeforeStop -Because 'every byte already recorded when the operator pressed Stop must reach the relay'

            # GAPLESS -- and actually SENT, not merely counted: what the listener received is
            # byte-identical to the source range the offset claims, up to the last stream
            # tables its own ffmpeg leaves out (see Test-DeliveredPrefixIntact).
            Test-DeliveredPrefixIntact -SourcePath $recordingPath -ReceivedPath $receivedPath -ExpectedDeliveredLength $committedState.byteOffset |
                Should -BeTrue -Because 'the drained bytes must arrive intact and in order, never skipped or reordered'

            $receivedProbe = & ffprobe -v error -show_entries stream=codec_type -of csv=p=0 $receivedPath 2>&1
            $LASTEXITCODE | Should -Be 0
            $receivedProbe | Should -Not -BeNullOrEmpty
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener
        }
    }

    It 'ends at the length the recording had at Stop, also when the send ceiling is below the recording rate' {
        # SEND_CEILING_BYTES_PER_SECOND may be any value; Config.psm1's own example, 2 MB/s,
        # is below a 26 Mbit/s recording. A drain that follows the growing file then never
        # ends, and Stop does nothing until OBS stops.
        $testWorkDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        $recordingPath = Join-Path $testWorkDirectory 'recordings/recording-001.ts'
        $receivedPath  = Join-Path $testWorkDirectory 'received.ts'
        $statePath     = Join-Path $testWorkDirectory 'offset.json'
        $controlPath   = Join-Path $testWorkDirectory 'control.json'
        $statsPath     = Join-Path $testWorkDirectory 'stats.json'
        $sendCeilingBytesPerSecond = 30000   # the writer records about 62000 a second

        $relayPort = Get-FreeRelayPort
        $listener = Start-TcpListener -Port $relayPort -OutputPath $receivedPath
        $writer   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'streaming'
        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $relayPort -RelayProtocol 'tcp' `
            -StateFilePath $statePath -ControlFilePath $controlPath -SendCeilingBytesPerSecond $sendCeilingBytesPerSecond
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath
            Wait-ForPusher -Pusher $pusherHandle -What 'the recording reaches the receiver' -Condition { (Get-FileLength $receivedPath) -gt 0 }

            $lengthBeforeStop = Get-FileLength $recordingPath
            Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'stopped'
            Wait-ForPusher -Pusher $pusherHandle -What 'the pusher ends although it cannot catch up with the recording' -Condition { $pusherHandle.Process.HasExited }
            $pusherHandle.Process.ExitCode | Should -Be 0
            $writer.Process.HasExited | Should -BeFalse -Because 'OBS must still be recording, or the drain could simply have reached the end of the file'
            Wait-ReceiverEnd -Process $listener

            $committedOffset = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $committedOffset | Should -BeGreaterOrEqual $lengthBeforeStop -Because 'every byte recorded before Stop must be sent'
            Test-DeliveredPrefixIntact -SourcePath $recordingPath -ReceivedPath $receivedPath -ExpectedDeliveredLength $committedOffset | Should -BeTrue
            $finalStats = Read-PusherStats -StatsFilePath $statsPath
            $finalStats.fileLengthBytes | Should -Be $finalStats.offsetBytes -Because 'nothing is pending after a drain that is complete'
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener
        }
    }

    It 'keeps streaming when no control file exists at all (a missing flag is not an operator stop)' {
        # THE REGRESSION GUARD for the whole existing integration suite. The control
        # flag's safe default is 'stopped' for a reason -- it answers "may the SUPERVISOR
        # start?", where refusing to stream unattended is the safe answer. It must NOT
        # be read as "the operator pressed Stop" by a RUNNING pusher: every existing
        # integration test (and any hand-run pusher.ps1) has no control file, and would
        # otherwise drain and exit 0 the instant it started, silently turning this suite
        # green for entirely the wrong reason. A transient unreadable flag must likewise
        # never end a live church service.
        $testWorkDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        New-Item -ItemType Directory -Path $testWorkDirectory -Force | Out-Null
        $recordingFolderPath = Join-Path $testWorkDirectory 'recordings'
        New-Item -ItemType Directory -Path $recordingFolderPath -Force | Out-Null
        $recordingPath = Join-Path $recordingFolderPath 'recording-001.ts'
        $receivedPath  = Join-Path $testWorkDirectory 'received.ts'
        $statePath     = Join-Path $testWorkDirectory 'offset.json'
        $controlPath   = Join-Path $testWorkDirectory 'control.json'

        $listenPort = Get-FreeRelayPort
        $writer   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        $listener = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        Test-Path -LiteralPath $controlPath | Should -BeFalse

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -StateFilePath $statePath -ControlFilePath $controlPath `
            -ObsLivenessOverrideLiteral '{ $true }'
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusher -Pusher $pusherHandle -What 'the recording reaches the receiver' -Condition { (Get-FileLength $receivedPath) -ge 18800 }

            # A stop would have shown by now: the pusher reads the flag in every pass, and all
            # that was received below was recorded after the first bytes had arrived.
            $recordedLength = Get-FileLength $recordingPath
            Wait-ForPusher -Pusher $pusherHandle -What 'the pusher goes on streaming without a control file' -Condition {
                (Get-FileLength $receivedPath) -ge ($recordedLength + 6 * 62667)
            }
            $pusherHandle.Process.HasExited | Should -BeFalse -Because 'no control file means the operator has said nothing -- it must never be read as an explicit stop'
            (Get-TestPusherLog -Pusher $pusherHandle) | Should -Not -Match 'operator stop'
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener
        }
    }
}
