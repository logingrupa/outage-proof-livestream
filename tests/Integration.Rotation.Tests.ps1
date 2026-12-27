# Integration.Rotation.Tests.ps1
# End-to-end proof for ROT-01 (file-rotation drain-and-switch byte order) and ROT-02
# (two-signal end-of-service, pause-not-stop, clean-finish-exit-0) against the REAL
# wired pusher.ps1: a test-tuned copy (production pusher.ps1 is never modified) driven
# against a local ffmpeg receiver and a synthetic OBS-like writer. The tests that check the
# last byte of a session run over TCP, the others over SRT (see RelayReceiverHelpers.psm1).
#
# No test here sleeps for a guessed time. The recording goes on until the pusher has done
# what the test needs, and the test then ends or pauses it, so a slow start under CPU load
# changes the duration and not the outcome.
#
# Hard-kill note: the kill-at-rotation-instant scenario kills ONLY the pusher process.
# That closes ffmpeg's stdin pipe (EOF), letting the orphaned ffmpeg drain whatever it
# already accepted and exit on its own -- exactly the D-04 commit boundary being tested.
#
# Writer-stop note: a recording is ended with Complete-ValidMpegtsGrowthWriter, never by
# killing its writer, so it always ends at a whole 188-byte packet.

BeforeAll {
    $script:RepoRootPath           = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:LoggingModulePath      = Join-Path $script:RepoRootPath 'lib/Logging.psm1'
    $script:OffsetStoreModulePath  = Join-Path $script:RepoRootPath 'lib/OffsetStore.psm1'
    $script:StatsStoreModulePath   = Join-Path $script:RepoRootPath 'lib/StatsStore.psm1'
    $script:TestHelpersModulePath  = Join-Path $PSScriptRoot 'TestHelpers.psm1'
    $script:TransportStreamPacketSizeBytes = 188
    $script:WriterChunkSizeBytes           = 18800

    # Mirrors of pusher.ps1's top-of-script Claude's-discretion constants (D-19,
    # 02-06-SUMMARY.md "key-decisions"), duplicated here (not imported) since they are
    # plain script config, not exported module functions -- keep in sync with
    # pusher.ps1 if those values ever change. Only Scenario B (kill-at-rotation-instant)
    # needs the dynamic resume-margin constants, mirrored from
    # Integration.KillAndResume.Tests.ps1's own BeforeAll.
    $script:PusherChunkSizeBytes                        = 65424     # 348 * 188 bytes (D-14)
    $script:PusherSrtLatencySeconds                      = 0.5       # $latencyMicroseconds(500000)/1000000.0 (D-12/D-19)
    $script:PusherNetworkDeathDetectionDelaySeconds      = 10.0
    $script:PusherResumeMarginLatencySeconds             = $script:PusherSrtLatencySeconds + $script:PusherNetworkDeathDetectionDelaySeconds
    $script:PusherResumeMarginFloorBytes                 = 65424     # >= one chunk (D-12)
    $script:PusherResumeMarginCeilingBytes               = 2097152   # 2 MB ceiling (D-12)
    $script:PusherColdStartResumeMarginBytes             = 65424     # cold-start fallback, no rate observed yet (D-12)

    # One sample for all tests. The writer replays it from the start when it runs out, and
    # ffmpeg rewrites the bytes after that seam, so a byte comparison needs a sample longer
    # than any recording here: 600 s of video are about 110 s of writing.
    Import-Module $script:TestHelpersModulePath -Force
    $script:SamplePath = New-SampleMpegtsFile -OutputPath (Join-Path $TestDrive 'sample.ts') -DurationSeconds 600

    function New-RotationCase {
        <#
        .SYNOPSIS
        The paths of one scenario, in a directory of its own.
        #>
        $caseDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        $recordingDirectory = Join-Path $caseDirectory 'recordings'
        New-Item -ItemType Directory -Path $recordingDirectory -Force | Out-Null
        return [pscustomobject]@{
            Recording001Path = Join-Path $recordingDirectory 'recording-001.ts'
            Recording002Path = Join-Path $recordingDirectory 'recording-002.ts'
            Received001Path  = Join-Path $caseDirectory 'received-001.ts'
            Received002Path  = Join-Path $caseDirectory 'received-002.ts'
            StatePath        = Join-Path $caseDirectory 'offset.json'
            StatsPath        = Join-Path $caseDirectory 'stats.json'
            ObsClosedPath    = Join-Path $caseDirectory 'obs-closed'
            RelayPort        = Get-FreeRelayPort
        }
    }

    function Assert-PlayableStream {
        param([Parameter(Mandatory)] [string] $Path)

        $probe = & ffprobe -v error -show_entries stream=codec_type -of csv=p=0 $Path 2>&1
        $LASTEXITCODE | Should -Be 0
        $probe | Should -Not -BeNullOrEmpty
    }

    function Add-PartialPacket {
        <#
        .SYNOPSIS
        Appends fewer bytes than one TS packet, like a recorder that died in mid-flush.
        #>
        param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [int] $Count)

        $file = [System.IO.File]::Open($Path, 'Append', 'Write', 'ReadWrite')
        try { $file.Write([byte[]] (@(0x47) * $Count), 0, $Count) } finally { $file.Dispose() }
    }

    function Assert-RotationDrainsThenSwitches {
        <#
        .SYNOPSIS
        Plays one rotation and asserts the drain-old-before-new contract. PartialPacketBytes
        is what the old file ends with after its last whole packet.
        #>
        param([Parameter(Mandatory)] [int] $PartialPacketBytes)

        $case = New-RotationCase
        $writer1 = $null; $writer2 = $null; $listener1 = $null; $listener2 = $null; $pusher = $null
        $pusherScriptPath = New-TestTunedPusherCopy -RecordingFilePath $case.Recording001Path -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $case.RelayPort -RelayProtocol 'tcp' -StateFilePath $case.StatePath -ObsLivenessOverrideLiteral '{ $true }'
        try {
            $listener1 = Start-TcpListener -Port $case.RelayPort -OutputPath $case.Received001Path
            $writer1   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording001Path
            $pusher    = Start-TestPusherProcess -PusherScriptPath $pusherScriptPath
            Wait-ForPusher -Pusher $pusher -What 'the old recording reaches the receiver' -Condition {
                (Get-FileLength $case.Received001Path) -ge $script:WriterChunkSizeBytes
            }

            # OBS closes the old recording and opens the next one (D-02 positive signal,
            # never a growth-timeout).
            Complete-ValidMpegtsGrowthWriter -Writer $writer1
            $wholePacketLength = Get-FileLength $case.Recording001Path
            ($wholePacketLength % $script:TransportStreamPacketSizeBytes) | Should -Be 0
            if ($PartialPacketBytes) { Add-PartialPacket -Path $case.Recording001Path -Count $PartialPacketBytes }
            $writer2 = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording002Path

            Wait-ForPusherLog -Pusher $pusher -Pattern 'Rotation detected'
            Wait-ForPusherLog -Pusher $pusher -Pattern 'Rotation switch complete'

            # The switch closed the old file's session, so its receiver ends by itself.
            # The new session goes to the same port: the pusher's relay address is fixed for
            # its whole life.
            Wait-ReceiverEnd -Process $listener1
            $listener2 = Start-TcpListener -Port $case.RelayPort -OutputPath $case.Received002Path
            Wait-ForPusher -Pusher $pusher -What 'the new recording reaches the receiver' -Condition {
                (Get-FileLength $case.Received002Path) -ge (4 * $script:WriterChunkSizeBytes)
            }
            (Restore-PusherOffset -StateFilePath $case.StatePath).file | Should -Be $case.Recording002Path

            Stop-TestPusherProcess -Pusher $pusher
            Wait-ReceiverEnd -Process $listener2

            # Drain-old-before-new, byte order preserved (D-04/D-13): every whole packet of
            # the old file was sent before the switch, byte-exact and in order. The partial
            # packet at its end was never deliverable, so not sending it is no skip (D-05).
            # The receiver's own ffmpeg leaves out the last stream tables, see
            # Test-DeliveredPrefixIntact.
            Test-DeliveredPrefixIntact -SourcePath $case.Recording001Path -ReceivedPath $case.Received001Path -ExpectedDeliveredLength $wholePacketLength | Should -BeTrue

            # No interleaving (D-06): the new file only ever reached the second receiver,
            # whose session started after the first one had ended.
            Assert-PlayableStream -Path $case.Received002Path
        } finally {
            Remove-TestPusher -Pusher $pusher -PusherScriptPath $pusherScriptPath
            foreach ($writer in @($writer1, $writer2)) { if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer } }
            foreach ($listener in @($listener1, $listener2)) { if ($listener) { Stop-SrtListener -Process $listener } }
        }
    }
}

Describe 'Pusher rotation + end-of-service: real drain/switch and end-detection over local SRT (ROT-01/ROT-02, D-02/D-07/D-13)' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers, OffsetStore, StatsStore, Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:StatsStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers, OffsetStore, StatsStore, Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'drains old file before new: byte order preserved across a real rotation, no interleave (ROT-01)' {
        Assert-RotationDrainsThenSwitches -PartialPacketBytes 0
    }

    It 'switches rotation even when the old file''s final length is NOT 188-aligned -- no infinite hang (CR-01 regression)' {
        # Read-StableChunk only ever advances in whole 188-byte packets, so a partial packet
        # at the end of the OLD file (OBS crashed in mid-flush) can never be read. Before the
        # CR-01 fix the switch waited for it forever.
        Assert-RotationDrainsThenSwitches -PartialPacketBytes 100
    }

    It 'kill at rotation instant resumes correctly with no skipped old-file bytes (D-13)' {
        $case = New-RotationCase
        $writer1 = $null; $writer2 = $null; $listenerBeforeKill = $null; $listenerAfterResume = $null; $pusher1 = $null; $pusher2 = $null
        $pusherScriptPath = New-TestTunedPusherCopy -RecordingFilePath $case.Recording001Path -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $case.RelayPort -StateFilePath $case.StatePath -ObsLivenessOverrideLiteral '{ $true }'
        try {
            $listenerBeforeKill = Start-SrtListener -Port $case.RelayPort -OutputPath $case.Received001Path
            $writer1 = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording001Path
            $pusher1 = Start-TestPusherProcess -PusherScriptPath $pusherScriptPath
            Wait-ForPusher -Pusher $pusher1 -What 'the old recording reaches the receiver' -Condition {
                (Get-FileLength $case.Received001Path) -ge $script:WriterChunkSizeBytes
            }

            Complete-ValidMpegtsGrowthWriter -Writer $writer1
            $writer2 = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording002Path

            # Kill as close to the rotation instant as the harness can time it: right after
            # the detection, before the switch is confirmed.
            Wait-ForPusherLog -Pusher $pusher1 -Pattern 'Rotation detected'
            Stop-TestPusherProcess -Pusher $pusher1

            $stateAfterKill = Restore-PusherOffset -StateFilePath $case.StatePath
            $stateAfterKill.file | Should -BeIn @($case.Recording001Path, $case.Recording002Path)
            Wait-ReceiverEnd -Process $listenerBeforeKill

            # Whatever DID arrive before the kill must be byte-correct (no corruption or
            # reorder), the same D-04 commit-boundary property proven by the hard-kill
            # Describe in Integration.KillAndResume.Tests.ps1.
            $receivedLengthBeforeKill = Get-FileLength $case.Received001Path
            $receivedLengthBeforeKill | Should -BeGreaterThan 0
            Test-ByteRangeEquality -SourcePath $case.Recording001Path -ReceivedPath $case.Received001Path -StartOffset 0 -Length $receivedLengthBeforeKill | Should -BeTrue

            # Resume: a fresh pusher against a fresh receiver.
            $listenerAfterResume = Start-SrtListener -Port $case.RelayPort -OutputPath $case.Received002Path
            $pusher2 = Start-TestPusherProcess -PusherScriptPath $pusherScriptPath

            if ($stateAfterKill.file -eq $case.Recording001Path) {
                # The kill landed mid-drain (D-13's primary case): the restarted pusher must
                # resume the OLD file, detect the pending rotation again, drain and switch --
                # never skip straight to file 002 and never lose the undrained tail.
                Wait-ForPusherLog -Pusher $pusher2 -Pattern 'Rotation switch complete'
                (Get-TestPusherLog -Pusher $pusher2) | Should -Match ([regex]::Escape("Following recording file: $($case.Recording001Path)"))
                Wait-ReceiverEnd -Process $listenerAfterResume

                # No permanent gap (D-13): the resume position, computed the way pusher.ps1
                # does on a cold start, is at or before the end of what session 1 delivered.
                $resumeSafetyMarginBytes = Get-ResumeSafetyMarginBytes -SrtLatencySeconds $script:PusherResumeMarginLatencySeconds `
                    -ObservedBytesPerSecond 0 -ChunkSizeBytes $script:PusherChunkSizeBytes `
                    -FloorBytes $script:PusherResumeMarginFloorBytes -CeilingBytes $script:PusherResumeMarginCeilingBytes `
                    -ColdStartMarginBytes $script:PusherColdStartResumeMarginBytes
                $expectedResumeSeekPosition = [Math]::Max(0, $stateAfterKill.byteOffset - $resumeSafetyMarginBytes)
                $expectedResumeSeekPosition -= ($expectedResumeSeekPosition % $script:TransportStreamPacketSizeBytes)
                $expectedResumeSeekPosition | Should -BeLessOrEqual $receivedLengthBeforeKill
            } else {
                # The kill landed after the switch had committed file 002. The commit order
                # (D-05) guarantees file 001 was fully drained before that, so the restarted
                # pusher simply resumes file 002.
                Wait-ForPusher -Pusher $pusher2 -What 'the new recording reaches the receiver' -Condition {
                    (Get-FileLength $case.Received002Path) -ge (4 * $script:WriterChunkSizeBytes)
                }
            }
            Stop-TestPusherProcess -Pusher $pusher2

            # ffmpeg -c copy regenerates TS framing for every fresh session, so the resumed
            # output is checked for being playable, not byte by byte.
            Get-FileLength $case.Received002Path | Should -BeGreaterThan 0
            Assert-PlayableStream -Path $case.Received002Path

            # Whichever path was taken, the resumed session ends up on file 002 with a
            # well-formed committed offset.
            $finalState = Restore-PusherOffset -StateFilePath $case.StatePath
            $finalState.file | Should -Be $case.Recording002Path
            ($finalState.byteOffset % $script:TransportStreamPacketSizeBytes) | Should -Be 0
        } finally {
            Remove-TestPusher -Pusher $pusher1 -PusherScriptPath $null
            Remove-TestPusher -Pusher $pusher2 -PusherScriptPath $pusherScriptPath
            foreach ($writer in @($writer1, $writer2)) { if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer } }
            foreach ($listener in @($listenerBeforeKill, $listenerAfterResume)) { if ($listener) { Stop-SrtListener -Process $listener } }
        }
    }

    It 'pause not stop: a brief growth stall with OBS reported alive does NOT trigger end-of-service (ROT-02)' {
        $case = New-RotationCase
        $growthStallSustainedWindowSeconds = 2
        $writer = $null; $listener = $null; $pusher = $null
        $pusherScriptPath = New-TestTunedPusherCopy -RecordingFilePath $case.Recording001Path -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $case.RelayPort -StateFilePath $case.StatePath -GrowthStallSustainedWindowSeconds $growthStallSustainedWindowSeconds `
            -ObsLivenessOverrideLiteral '{ $true }'
        try {
            $listener = Start-SrtListener -Port $case.RelayPort -OutputPath $case.Received001Path
            $writer   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording001Path
            $pusher   = Start-TestPusherProcess -PusherScriptPath $pusherScriptPath
            Wait-ForPusher -Pusher $pusher -What 'the recording reaches the receiver' -Condition {
                (Get-FileLength $case.Received001Path) -ge $script:WriterChunkSizeBytes
            }

            # The stall has to last three times the window on the pusher's OWN clock, which it
            # publishes with its stats: if pause-not-stop were broken, it would have declared
            # end-of-service and exited by then.
            Suspend-ValidMpegtsGrowthWriter -Writer $writer
            $pausedLength = Get-FileLength $case.Recording001Path
            $pauseStartEpochSeconds = (Read-PusherStats -StatsFilePath $case.StatsPath).updatedEpochSeconds
            Wait-ForPusher -Pusher $pusher -What 'the pusher lives through a stall longer than its window' -Condition {
                $stats = Read-PusherStats -StatsFilePath $case.StatsPath
                $stats -and ($stats.updatedEpochSeconds - $pauseStartEpochSeconds) -ge (3 * $growthStallSustainedWindowSeconds)
            }
            Get-FileLength $case.Recording001Path | Should -Be $pausedLength -Because 'the growth must really have stalled'
            $writer.Process.HasExited | Should -BeFalse -Because 'OBS itself never stops during a pause'
            (Read-PusherStats -StatsFilePath $case.StatsPath).pusherState | Should -Be 'Streaming' -Because 'a growth stall with OBS alive must never be treated as end-of-service (D-07/D-08)'

            # Actively streaming afterwards, not just idly alive.
            Resume-ValidMpegtsGrowthWriter -Writer $writer
            Wait-ForPusher -Pusher $pusher -What 'bytes recorded after the pause reach the receiver' -Condition {
                (Get-FileLength $case.Received001Path) -gt $pausedLength
            }
            $pusher.Process.HasExited | Should -BeFalse
        } finally {
            Remove-TestPusher -Pusher $pusher -PusherScriptPath $pusherScriptPath
            if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer }
            if ($listener) { Stop-SrtListener -Process $listener }
        }
    }

    It 'clean finish: pusher drains the final tail and exits with exit 0 at true end-of-service (ROT-02)' {
        $case = New-RotationCase
        $writer = $null; $listener = $null; $pusher = $null
        # OBS counts as alive until this test closes it, so that a slow moment of the writer
        # cannot look like the end of the service.
        $pusherScriptPath = New-TestTunedPusherCopy -RecordingFilePath $case.Recording001Path -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $case.RelayPort -RelayProtocol 'tcp' -StateFilePath $case.StatePath -GrowthStallSustainedWindowSeconds 2 `
            -ObsLivenessOverrideLiteral "{ -not (Test-Path -LiteralPath '$($case.ObsClosedPath)') }"
        try {
            $listener = Start-TcpListener -Port $case.RelayPort -OutputPath $case.Received001Path
            $writer   = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $case.Recording001Path
            $pusher   = Start-TestPusherProcess -PusherScriptPath $pusherScriptPath
            Wait-ForPusher -Pusher $pusher -What 'the recording reaches the receiver' -Condition {
                (Get-FileLength $case.Received001Path) -ge $script:WriterChunkSizeBytes
            }

            # True end-of-service: the recording ends and OBS is gone (D-07).
            Complete-ValidMpegtsGrowthWriter -Writer $writer
            $finalFileLength = Get-FileLength $case.Recording001Path
            New-Item -ItemType File -Path $case.ObsClosedPath | Out-Null

            # The pusher must notice this itself and exit ON ITS OWN (D-11/Pitfall 1).
            Wait-ForPusher -Pusher $pusher -What 'the pusher exits by itself at end-of-service' -Condition { $pusher.Process.HasExited }
            $pusher.Process.ExitCode | Should -Be 0
            Wait-ReceiverEnd -Process $listener

            $committedState = Restore-PusherOffset -StateFilePath $case.StatePath
            $committedState.file | Should -Be $case.Recording001Path
            $committedState.byteOffset | Should -Be $finalFileLength -Because 'the final tail must be fully drained before a clean exit (D-11)'
            Test-DeliveredPrefixIntact -SourcePath $case.Recording001Path -ReceivedPath $case.Received001Path -ExpectedDeliveredLength $finalFileLength | Should -BeTrue
            Assert-PlayableStream -Path $case.Received001Path
        } finally {
            Remove-TestPusher -Pusher $pusher -PusherScriptPath $pusherScriptPath
            if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer }
            if ($listener) { Stop-SrtListener -Process $listener }
        }
    }
}
