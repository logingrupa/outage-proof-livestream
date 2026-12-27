# Integration.KillAndResume.Tests.ps1
# End-to-end byte-continuity + hard-kill resume proof for pusher.ps1 (D-20/D-22,
# PUSH-01..PUSH-04). Runs pusher.ps1 itself (via a test-tuned copy with overridden
# top-of-script variables -- the production pusher.ps1 is never modified) against a
# growing-file writer and a local ffmpeg SRT mode=listener receiver, so byte
# continuity is provable by file comparison without needing OBS or a real relay.
#
# Growth-writer note: TestHelpers.psm1's Start-SyntheticMpegtsWriter fills its
# chunks with a repeated 0x47 byte for cheap byte-tracking tests (Tailer.Tests.ps1)
# -- that is not decodable MPEG-TS, so ffmpeg's demuxer can never find a PAT/PMT and
# silently produces no output at all when fed through the real pusher.ps1 -> ffmpeg
# -> SRT chain. This file's own Start-ValidMpegtsGrowthWriter instead replays
# 188-aligned slices of one real ffmpeg-encoded sample (New-SampleMpegtsFile) into
# the growing recording file, so ffmpeg can actually demux/remux/send it.
#
# Test-tuning note: pusher.ps1 deliberately maintains a healthy 5-10s buffer behind
# live before it ever sends its first byte (D-11/D-12 -- see pusher.ps1's pacing
# comments). The test copy overrides TargetLowSeconds/TargetHighSeconds to 1/2
# seconds so the mandatory startup buffering window is short enough for a fast test
# run, without touching the production 5-10s defaults.
#
# No test here sleeps for a guessed time: each waits for the bytes, the log line or the
# process exit it depends on, so a slow start under CPU load changes only the duration.
#
# Hard-kill note: the kill tests kill ONLY the pusher process (Stop-TestPusherProcess).
# That closes ffmpeg's stdin pipe (EOF), letting ffmpeg -c copy drain whatever it already
# accepted and exit on its own -- exactly the D-04 commit boundary being tested
# (offset means "accepted by ffmpeg stdin", not "confirmed sent over SRT").

BeforeAll {
    $script:RepoRootPath           = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:PusherSourcePath       = Join-Path $script:RepoRootPath 'pusher.ps1'
    $script:LoggingModulePath      = Join-Path $script:RepoRootPath 'lib/Logging.psm1'
    $script:OffsetStoreModulePath  = Join-Path $script:RepoRootPath 'lib/OffsetStore.psm1'
    $script:StatsStoreModulePath   = Join-Path $script:RepoRootPath 'lib/StatsStore.psm1'
    $script:ControlFlagModulePath  = Join-Path $script:RepoRootPath 'lib/ControlFlag.psm1'
    $script:TestHelpersModulePath  = Join-Path $PSScriptRoot 'TestHelpers.psm1'
    $script:TransportStreamPacketSizeBytes = 188

    # Mirrors of pusher.ps1's top-of-script Claude's-discretion constants (D-19,
    # 02-06-SUMMARY.md "key-decisions"), duplicated here (not imported) since they are
    # plain script config, not exported module functions -- keep in sync with
    # pusher.ps1 if those values ever change.
    $script:PusherChunkSizeBytes                        = 65424     # 348 * 188 bytes (D-14)
    $script:PusherSrtLatencySeconds                      = 0.5       # $latencyMicroseconds(500000)/1000000.0 (D-12/D-19)
    # Mirrors pusher.ps1's $networkDeathDetectionDelaySeconds -- an EMPIRICALLY-DERIVED
    # safety constant (not a configured/guaranteed bound; ffmpeg exposes no option that
    # actually controls this, confirmed by direct repro, RES-01 bug fix 02-07), set
    # comfortably above this build's measured ~5.4-5.5s dead-peer-detection ceiling.
    $script:PusherNetworkDeathDetectionDelaySeconds      = 10.0
    # Mirrors pusher.ps1's $resumeMarginLatencySeconds -- the resume margin's latency
    # input must cover the FULL undetected-dead-peer window (SRT buffering latency PLUS
    # the empirically-derived detection-delay ceiling), not just the buffering latency
    # alone (RES-01 bug fix, 02-07 -- see pusher.ps1's $resumeMarginLatencySeconds).
    $script:PusherResumeMarginLatencySeconds             = $script:PusherSrtLatencySeconds + $script:PusherNetworkDeathDetectionDelaySeconds
    $script:PusherResumeMarginFloorBytes                 = 65424     # >= one chunk (D-12)
    $script:PusherResumeMarginCeilingBytes               = 2097152   # 2 MB ceiling (D-12)
    $script:PusherColdStartResumeMarginBytes             = 65424     # cold-start fallback, no rate observed yet (D-12)

    function Get-MonotonicSecondsForTest {
        <#
        .SYNOPSIS
        Same Stopwatch-tick-origin formula as pusher.ps1's Get-MonotonicSeconds (never
        wall-clock, IN-01) -- used here only for relative growth-rate/window sampling in
        the test, not asserted against real time.
        #>
        return [System.Diagnostics.Stopwatch]::GetTimestamp() / [System.Diagnostics.Stopwatch]::Frequency
    }

    # One sample for all tests, longer than any recording here, because ffmpeg rewrites the
    # bytes after the point where the writer starts the sample again.
    Import-Module $script:TestHelpersModulePath -Force
    $script:SamplePath = New-SampleMpegtsFile -OutputPath (Join-Path $TestDrive 'sample.ts') -DurationSeconds 600
}

Describe 'Pusher end-to-end: byte continuity over local SRT (D-20, PUSH-02)' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'streams a growing recording to a local SRT listener and received bytes match the source over the committed range' {
        $recordingPath = Join-Path $TestDrive 'recording.ts'
        $receivedPath  = Join-Path $TestDrive 'received.ts'
        $statePath     = Join-Path $TestDrive 'offset.json'
        New-Item -ItemType File -Path $recordingPath -Force | Out-Null

        $listenPort = Get-FreeRelayPort
        $writer     = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        $listener   = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $listenPort -StateFilePath $statePath
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath
            Wait-ForPusher -Pusher $pusherHandle -What 'several chunks sent and their offset saved' -Condition {
                (Test-Path -LiteralPath $statePath) -and (Restore-PusherOffset -StateFilePath $statePath).byteOffset -ge (3 * $script:PusherChunkSizeBytes)
            }
            $committedOffset = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            ($committedOffset % $script:TransportStreamPacketSizeBytes) | Should -Be 0

            # Compared while the stream goes on, so nothing here depends on how the session ends.
            Wait-ForPusher -Pusher $pusherHandle -What 'every byte of the saved offset reaches the receiver' -Condition {
                (Get-FileLength $receivedPath) -ge $committedOffset
            }
            Test-ByteRangeEquality -SourcePath $recordingPath -ReceivedPath $receivedPath -StartOffset 0 -Length $committedOffset | Should -BeTrue
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener
        }
    }
}

Describe 'Pusher hard-kill resume: no skipped bytes across a taskkill /F (D-05/D-22, PUSH-03)' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'resumes from the last committed 188-aligned offset with no skipped bytes after a hard kill mid-cycle' {
        $recordingPath             = Join-Path $TestDrive 'recording.ts'
        $receivedBeforeKillPath    = Join-Path $TestDrive 'received-before-kill.ts'
        $receivedAfterResumePath   = Join-Path $TestDrive 'received-after-resume.ts'
        $statePath                 = Join-Path $TestDrive 'offset.json'
        New-Item -ItemType File -Path $recordingPath -Force | Out-Null

        $listenPortBeforeKill = Get-FreeRelayPort
        $writer               = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        $listenerBeforeKill   = Start-SrtListener -Port $listenPortBeforeKill -OutputPath $receivedBeforeKillPath

        $testPusherPath1 = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $listenPortBeforeKill -StateFilePath $statePath
        $testPusherPath2 = $null
        $pusherHandle1 = $null
        $pusherHandle2 = $null
        $listenerAfterResume = $null
        try {
            $pusherHandle1 = Start-TestPusherProcess -PusherScriptPath $testPusherPath1

            # Kill mid-cycle (D-22): the stream is running, an offset is saved, and the writer
            # keeps adding bytes the pusher has not read.
            Wait-ForPusher -Pusher $pusherHandle1 -What 'a saved offset and bytes at the receiver' -Condition {
                (Test-Path -LiteralPath $statePath) -and (Get-FileLength $receivedBeforeKillPath) -gt 0
            }
            Stop-TestPusherProcess -Pusher $pusherHandle1
            Wait-ReceiverEnd -Process $listenerBeforeKill

            $offsetBeforeKill = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetBeforeKill | Should -BeGreaterThan 0
            ($offsetBeforeKill % $script:TransportStreamPacketSizeBytes) | Should -Be 0

            # D-04's commit boundary is "accepted by ffmpeg stdin", not "confirmed sent
            # over SRT" -- ffmpeg can still be mid-flush of the last committed chunk's
            # tail at the instant of an abrupt kill, so the byte range actually visible
            # at the listener can trail the persisted offset by up to one chunk. What
            # DID arrive must still be byte-correct (no corruption/reorder) -- that is
            # the property proven here.
            $actualReceivedLengthBeforeKill = (Get-Item -LiteralPath $receivedBeforeKillPath -ErrorAction SilentlyContinue).Length
            $actualReceivedLengthBeforeKill | Should -BeGreaterThan 0
            Test-ByteRangeEquality -SourcePath $recordingPath -ReceivedPath $receivedBeforeKillPath -StartOffset 0 -Length $actualReceivedLengthBeforeKill | Should -BeTrue

            # Resume: a fresh ffmpeg session needs a fresh listener port, since ffmpeg's
            # SRT listener input session ends when the prior caller disconnects.
            $listenPortAfterResume = Get-FreeRelayPort
            $listenerAfterResume   = Start-SrtListener -Port $listenPortAfterResume -OutputPath $receivedAfterResumePath
            $testPusherPath2 = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $listenPortAfterResume -StateFilePath $statePath

            $pusherHandle2 = Start-TestPusherProcess -PusherScriptPath $testPusherPath2
            # The resumed session re-sends its cold-start margin before any new bytes.
            Wait-ForPusher -Pusher $pusherHandle2 -What 'the resumed session delivers bytes past the saved offset' -Condition {
                (Restore-PusherOffset -StateFilePath $statePath).byteOffset -gt $offsetBeforeKill -and
                    (Get-FileLength $receivedAfterResumePath) -gt $script:PusherColdStartResumeMarginBytes
            }

            Stop-TestPusherProcess -Pusher $pusherHandle2
            Wait-ReceiverEnd -Process $listenerAfterResume

            # pusher.ps1 resumes not at the literal persisted offset but rewound by a
            # bounded resume safety margin (D-05 -- see pusher.ps1's Start-Pusher),
            # specifically to guarantee full re-send coverage over the "accepted by
            # stdin but not yet confirmed sent" tail proven above. pusher2 is a totally
            # fresh process, so Start-Pusher's startup rewind always calls
            # Get-ResumeSafetyMarginBytes with ObservedBytesPerSecond=0 (no rate observed
            # yet) -- compute the SAME dynamic call here (D-14) rather than hardcoding
            # its cold-start-fallback result, so this assertion passes for the right
            # reason and keeps tracking pusher.ps1's real formula if its constants change.
            $dynamicResumeSafetyMarginBytes = Get-ResumeSafetyMarginBytes -SrtLatencySeconds $script:PusherResumeMarginLatencySeconds `
                -ObservedBytesPerSecond 0 -ChunkSizeBytes $script:PusherChunkSizeBytes `
                -FloorBytes $script:PusherResumeMarginFloorBytes -CeilingBytes $script:PusherResumeMarginCeilingBytes `
                -ColdStartMarginBytes $script:PusherColdStartResumeMarginBytes
            $expectedResumeSeekPosition = [Math]::Max(0, $offsetBeforeKill - $dynamicResumeSafetyMarginBytes)
            $expectedResumeSeekPosition -= ($expectedResumeSeekPosition % $script:TransportStreamPacketSizeBytes)

            # The safety margin must be wide enough to fully cover whatever tail was
            # left unconfirmed by session 1 -- i.e. the resume point must be at or
            # before everything session 1 actually delivered. This is the rigorous
            # "no permanent gap" proof: the union of [0, actualReceivedLengthBeforeKill)
            # (delivered by session 1) and [expectedResumeSeekPosition, ...) (re-read
            # and re-sent by session 2, since Read-StableChunk always reads forward from
            # the seeked FileStream.Position) covers every source byte with no hole,
            # regardless of what ffmpeg's own remux does to the container framing.
            $expectedResumeSeekPosition | Should -BeLessOrEqual $actualReceivedLengthBeforeKill

            # Byte-exact comparison is NOT used for the resumed session's output: ffmpeg
            # -c copy stream-copies the encoded video/audio essence but regenerates the
            # TS CONTAINER framing (continuity counters, PCR, PAT/PMT placement) for
            # every fresh input session -- confirmed empirically (a plain
            # `ffmpeg -c copy` remux of an arbitrary 188-aligned mid-stream slice is not
            # byte-identical to that slice, even though it decodes the same content).
            # Byte-for-byte equality only holds for a single unbroken session starting
            # at a genuine stream beginning (proven by the happy-path Describe block and
            # by the before-kill assertion above, both starting at source offset 0).
            # What resume must prove is exactly the arithmetic gap-coverage check above,
            # plus that the resumed session produces real, playable output.
            $receivedAfterResumeProbe = & ffprobe -v error -show_entries stream=codec_type -of csv=p=0 $receivedAfterResumePath 2>&1
            $LASTEXITCODE | Should -Be 0
            $receivedAfterResumeProbe | Should -Not -BeNullOrEmpty

            $offsetAfterResume = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetAfterResume | Should -BeGreaterThan $offsetBeforeKill
            ($offsetAfterResume % $script:TransportStreamPacketSizeBytes) | Should -Be 0
        } finally {
            Remove-TestPusher -Pusher $pusherHandle1 -PusherScriptPath $testPusherPath1
            Remove-TestPusher -Pusher $pusherHandle2 -PusherScriptPath $testPusherPath2
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listenerBeforeKill
            if ($listenerAfterResume) { Stop-SrtListener -Process $listenerAfterResume }
        }
    }
}

Describe 'Pusher network-outage resume: SRT listener killed mid-push, not the pusher (D-01/D-10/D-12, RES-01/RES-02/RES-03)' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'survives a mid-push SRT listener kill: classifies NetworkDeath, backs off, restarts ffmpeg against a fresh listener, resumes with no permanent gap, and caps the post-outage catch-up send rate' {
        $recordingPath            = Join-Path $TestDrive 'recording.ts'
        $receivedBeforeOutagePath = Join-Path $TestDrive 'received-before-outage.ts'
        $receivedAfterOutagePath  = Join-Path $TestDrive 'received-after-outage.ts'
        $statePath                = Join-Path $TestDrive 'offset.json'
        New-Item -ItemType File -Path $recordingPath -Force | Out-Null

        $catchUpMultiplier = 1.5
        $outagePort = Get-FreeRelayPort
        $writer     = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        $listener1  = Start-SrtListener -Port $outagePort -OutputPath $receivedBeforeOutagePath
        $listener2  = $null
        $pusherHandle = $null

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $outagePort -StateFilePath $statePath `
            -CatchUpMultiplier $catchUpMultiplier
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            # The outage must hit a session that is really streaming: killed before ffmpeg's SRT
            # caller has connected, the listener would cause a pre-connect failure instead of
            # the genuine mid-push "I/O error" this test needs.
            Wait-ForPusher -Pusher $pusherHandle -What 'a saved offset and a running stream' -Condition {
                (Test-Path -LiteralPath $statePath) -and (Get-FileLength $receivedBeforeOutagePath) -ge (2 * $script:PusherChunkSizeBytes)
            }
            $growthSampleStartLength = Get-FileLength $recordingPath
            $growthSampleStartEpoch  = Get-MonotonicSecondsForTest

            $pusherHandle.Process.HasExited | Should -BeFalse

            # The outage (SC #1, network pull simulation): kill the LISTENER, never the
            # pusher (D-01, prohibitions) -- ffmpeg's own SRT dial/submit now fails while
            # the pusher process itself keeps running completely untouched.
            Stop-SrtListener -Process $listener1

            $actualReceivedLengthBeforeOutage = (Get-Item -LiteralPath $receivedBeforeOutagePath -ErrorAction SilentlyContinue).Length
            $actualReceivedLengthBeforeOutage | Should -BeGreaterThan 0

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern 'classified as NetworkDeath'

            # The pusher must never exit on a network outage (D-10) -- it stays alive
            # through classify -> backoff -> reconnect entirely on its own.
            $pusherHandle.Process.HasExited | Should -BeFalse

            # The offset is FROZEN during the failed-write/backoff path (D-03/D-04,
            # pusher.ps1) -- reading it any time after the NetworkDeath log line is the
            # exact frozen last-accepted-by-stdin position.
            $frozenOffsetAtOutage = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $frozenOffsetAtOutage | Should -BeGreaterThan 0

            # No-permanent-gap arithmetic proof (RES-01): rather than externally
            # re-deriving pusher.ps1's internal restart-seek arithmetic (which depends on
            # its own in-process $fileStream.Position and rolling growth-rate sample,
            # neither directly observable from outside), parse the REAL, ACTUAL resume
            # position straight out of pusher.ps1's own restart-block log line ("resuming
            # from position N (margin M bytes)", pusher.ps1's Start-Pusher). This tests
            # the real system's real behavior with zero external-approximation error,
            # rather than a reconstruction that can diverge from the true in-process
            # values by exactly the kind of small margin this property is sensitive to.
            $combinedLogText = Get-TestPusherLog -Pusher $pusherHandle
            $resumePositionMatch = [regex]::Match($combinedLogText, 'resuming from position (\d+) \(margin (\d+) bytes\)')
            $resumePositionMatch.Success | Should -BeTrue
            $actualResumeSeekPosition  = [long] $resumePositionMatch.Groups[1].Value
            $actualDynamicMarginBytes  = [long] $resumePositionMatch.Groups[2].Value
            Write-Host "Test evidence: pusher.ps1 actually resumed from position $actualResumeSeekPosition using a $actualDynamicMarginBytes-byte dynamic margin"

            # The rigorous "no permanent gap" proof: the union of [0, actualReceivedLengthBeforeOutage)
            # (delivered by session 1) and [actualResumeSeekPosition, ...) (re-read and
            # re-sent by session 2, since Read-StableChunk always reads forward from the
            # seeked FileStream.Position) covers every source byte with no hole, exactly
            # the same proof shape as the hard-kill Describe.
            #
            # The receiver writes every packet to disk at once, so what it had received when it
            # was killed is what is measured here (Start-ReceiverProcess).
            $actualResumeSeekPosition | Should -BeLessOrEqual $actualReceivedLengthBeforeOutage

            # Fresh listener, SAME port: the running pusher's ffmpeg args (including
            # RelayPort) are fixed for its whole lifetime since it is never restarted
            # (D-10) -- a genuinely "fresh" listener session for it to reconnect to must
            # rebind the identical port.
            $listener2 = Start-SrtListener -Port $outagePort -OutputPath $receivedAfterOutagePath

            Wait-ForPusher -Pusher $pusherHandle -What 'the pusher reconnects and streams to the fresh receiver' -Condition {
                (Get-FileLength $receivedAfterOutagePath) -ge (2 * $script:PusherChunkSizeBytes)
            }
            $pusherHandle.Process.HasExited | Should -BeFalse

            # Byte-exact comparison is NOT used for the resumed session's output, for the
            # same reason as the hard-kill Describe: ffmpeg -c copy regenerates TS
            # container framing per fresh input session (Phase 1 note, lines 353-366).
            # Resume correctness is proven by the arithmetic gap-coverage above plus a
            # structural playability check.
            $receivedAfterOutageProbe = & ffprobe -v error -show_entries stream=codec_type -of csv=p=0 $receivedAfterOutagePath 2>&1
            $LASTEXITCODE | Should -Be 0
            $receivedAfterOutageProbe | Should -Not -BeNullOrEmpty

            # Capped catch-up send rate (RES-02): over ten seconds of catch-up the receiver must
            # not get more than the cap allows. The pusher's schedule may lag by up to one
            # second before it is reset, and a chunk is sent whole, so that much may come on
            # top. The recording's rate is measured on the file over the whole test, and the
            # pusher's own estimate of it may be off by the 15 percent Pacer.Tests.ps1 allows.
            $drainSampleStartLength = Get-FileLength $receivedAfterOutagePath
            $drainSampleStartEpoch  = Get-MonotonicSecondsForTest
            Start-Sleep -Seconds 10
            $drainSampleSeconds = (Get-MonotonicSecondsForTest) - $drainSampleStartEpoch
            $drainSampleBytes   = (Get-FileLength $receivedAfterOutagePath) - $drainSampleStartLength
            $drainSampleBytes | Should -BeGreaterThan 0

            $recordingBytesPerSecond = ((Get-FileLength $recordingPath) - $growthSampleStartLength) / ((Get-MonotonicSecondsForTest) - $growthSampleStartEpoch)
            $capBytesPerSecond = $catchUpMultiplier * $recordingBytesPerSecond * 1.15
            $allowedBytes = $capBytesPerSecond * ($drainSampleSeconds + 1) + $script:PusherChunkSizeBytes
            Write-Host "Test evidence: $drainSampleBytes bytes in $([Math]::Round($drainSampleSeconds, 1))s of catch-up, allowed $([Math]::Round($allowedBytes)) (recording ~$([Math]::Round($recordingBytesPerSecond))B/s)"
            $drainSampleBytes | Should -BeLessOrEqual $allowedBytes

            $offsetAfterResume = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetAfterResume | Should -BeGreaterOrEqual $frozenOffsetAtOutage
            ($offsetAfterResume % $script:TransportStreamPacketSizeBytes) | Should -Be 0
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener1
            if ($listener2) { Stop-SrtListener -Process $listener2 }
        }
    }
}

Describe 'SESS-01 session-aware start (05.1-02): stale prior-session skip + same-session crash-resume regression guard' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:OffsetStoreModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'ignores a stale prior-session persisted offset and follows todays newest recording at offset 0 instead (SESS-01, D-01/D-02)' {
        $workDirectory   = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $staleFilePath   = Join-Path $workDirectory 'recording-001.ts'
        $freshFilePath   = Join-Path $workDirectory 'recording-002.ts'
        $statePath       = Join-Path $workDirectory 'offset.json'

        # The STALE prior-session file: a finished, no-longer-growing recording from a
        # previous session, deliberately backdated (SESS-01) rather than actually waiting
        # -- the tuned SessionResumeStaleAfterSeconds below only needs to be shorter than
        # this backdate, never anything close to a real production window.
        Copy-Item -LiteralPath $script:SamplePath -Destination $staleFilePath -Force
        $staleFileLength = (Get-Item -LiteralPath $staleFilePath).Length
        $staleFileLength | Should -BeGreaterThan 0
        $staleFilePersistedOffset = [Math]::Floor(($staleFileLength / 2) / $script:TransportStreamPacketSizeBytes) * $script:TransportStreamPacketSizeBytes
        $staleFilePersistedOffset | Should -BeGreaterThan 0
        (Get-Item -LiteralPath $staleFilePath).LastWriteTimeUtc = ([DateTime]::UtcNow).AddSeconds(-30)

        # Persisted resume state points at the STALE file with a large committed offset --
        # exactly the "resume trusts a finished prior session" bug SESS-01 fixes.
        $persistedState = @{ file = $staleFilePath; byteOffset = $staleFilePersistedOffset } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($statePath, $persistedState)

        # The NEW (this-session) recording: created and actively growing right now, so its
        # LastWriteTime is always fresh regardless of wall-clock timing.
        New-Item -ItemType File -Path $freshFilePath -Force | Out-Null
        $writer = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $freshFilePath

        $listenPort = Get-FreeRelayPort
        $receivedPath = Join-Path $workDirectory 'received.ts'
        $listener = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        # Tuned staleness window (5s) is comfortably shorter than the stale file's 30s
        # backdate, and comfortably longer than this test's own real elapsed setup time,
        # so the classification is unambiguous either way (SESS-01 test-tuning guidance).
        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $freshFilePath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -StateFilePath $statePath -SessionResumeStaleAfterSeconds 5
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern 'Following recording file:'

            # Let the pusher actually commit at least one offset against the NEW file
            # (D-04) before stopping it, so the persisted state itself -- not just the
            # startup log line -- proves the stale file was never opened/tailed.
            Wait-ForPusher -Pusher $pusherHandle -What 'an offset saved for the recording it must follow' -Condition {
                if (-not (Test-Path -LiteralPath $statePath)) { return $false }
                $savedState = Restore-PusherOffset -StateFilePath $statePath
                $savedState.file -eq $freshFilePath -and $savedState.byteOffset -gt 0
            }

            Stop-TestPusherProcess -Pusher $pusherHandle

            $combinedLogText = Get-TestPusherLog -Pusher $pusherHandle

            # The SESS-01 warning must fire, naming the stale (prior-session) file.
            $combinedLogText | Should -Match ([regex]::Escape('(SESS-01)'))
            $combinedLogText | Should -Match ([regex]::Escape($staleFilePath))
            $combinedLogText | Should -Match 'prior session'

            # It must follow the NEW file, not the stale one.
            $combinedLogText | Should -Match ([regex]::Escape("Following recording file: $freshFilePath"))
            $combinedLogText | Should -Not -Match ([regex]::Escape("Following recording file: $staleFilePath"))

            # Final persisted state must point at the new file -- no persisted offset
            # carried over from the stale session (D-05 re-send bias, never skip bytes).
            (Restore-PusherOffset -StateFilePath $statePath).file | Should -Be $freshFilePath
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listener
        }
    }

    It 'still resumes from the persisted offset minus the resume safety margin after a same-session hard kill (D-03/RES-03 regression guard)' {
        $workDirectory   = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $recordingPath   = Join-Path $workDirectory 'recording.ts'
        $statePath       = Join-Path $workDirectory 'offset.json'
        New-Item -ItemType File -Path $recordingPath -Force | Out-Null

        $listenPortBeforeKill = Get-FreeRelayPort
        $writer             = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $recordingPath
        $listenerBeforeKill = Start-SrtListener -Port $listenPortBeforeKill -OutputPath (Join-Path $workDirectory 'received-before-kill.ts')

        # Tuned to a generous 120s -- comfortably above the real few-second gap this test
        # takes between the hard kill and the restart, so the "still same session" outcome
        # does not depend on whatever SessionResumeStaleAfterSeconds the ambient repo .env
        # (or the 1800s code default) happens to carry.
        $testPusherPath1 = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $listenPortBeforeKill -StateFilePath $statePath -SessionResumeStaleAfterSeconds 120
        $testPusherPath2 = $null
        $pusherHandle1 = $null
        $pusherHandle2 = $null
        $listenerAfterResume = $null
        try {
            $pusherHandle1 = Start-TestPusherProcess -PusherScriptPath $testPusherPath1

            Wait-ForPusher -Pusher $pusherHandle1 -What 'a saved offset' -Condition { Test-Path -LiteralPath $statePath }
            Stop-TestPusherProcess -Pusher $pusherHandle1

            $offsetBeforeKill = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetBeforeKill | Should -BeGreaterThan 0
            ($offsetBeforeKill % $script:TransportStreamPacketSizeBytes) | Should -Be 0

            # Recording file's LastWriteTime is naturally fresh here -- only real seconds
            # have elapsed since the writer last touched it, well inside the tuned 120s
            # window, proving SESS-01 correctly classifies this as the SAME session.
            $listenPortAfterResume = Get-FreeRelayPort
            $listenerAfterResume   = Start-SrtListener -Port $listenPortAfterResume -OutputPath (Join-Path $workDirectory 'received-after-resume.ts')
            $testPusherPath2 = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RelayPort $listenPortAfterResume -StateFilePath $statePath -SessionResumeStaleAfterSeconds 120

            $pusherHandle2 = Start-TestPusherProcess -PusherScriptPath $testPusherPath2

            Wait-ForPusherLog -Pusher $pusherHandle2 -Pattern 'Resume safety margin: seeking to'

            Stop-TestPusherProcess -Pusher $pusherHandle2

            $combinedLogText = Get-TestPusherLog -Pusher $pusherHandle2

            # SESS-01's stale-skip branch must NOT have fired -- this is the regression
            # guard: adding SESS-01 must not weaken the existing crash-resume guarantee.
            $combinedLogText | Should -Not -Match 'SESS-01'
            $combinedLogText | Should -Not -Match 'treating as a prior session'
            $combinedLogText | Should -Match ([regex]::Escape("Following recording file: $recordingPath"))

            # Resumed at persisted-offset-minus-margin, the same dynamic cold-start
            # formula pusher.ps1 itself computes (D-12) -- the exact "resumes from the
            # persisted offset minus the resume safety margin" property this guard exists
            # to prove.
            $resumeMarginMatch = [regex]::Match($combinedLogText, 'Resume safety margin: seeking to (\d+)')
            $resumeMarginMatch.Success | Should -BeTrue
            $actualResumeSeekPosition = [long] $resumeMarginMatch.Groups[1].Value

            $dynamicResumeSafetyMarginBytes = Get-ResumeSafetyMarginBytes -SrtLatencySeconds $script:PusherResumeMarginLatencySeconds `
                -ObservedBytesPerSecond 0 -ChunkSizeBytes $script:PusherChunkSizeBytes `
                -FloorBytes $script:PusherResumeMarginFloorBytes -CeilingBytes $script:PusherResumeMarginCeilingBytes `
                -ColdStartMarginBytes $script:PusherColdStartResumeMarginBytes
            $expectedResumeSeekPosition = [Math]::Max([long] 0, $offsetBeforeKill - $dynamicResumeSafetyMarginBytes)
            $expectedResumeSeekPosition -= ($expectedResumeSeekPosition % $script:TransportStreamPacketSizeBytes)

            $actualResumeSeekPosition | Should -Be $expectedResumeSeekPosition
            $actualResumeSeekPosition | Should -BeLessOrEqual $offsetBeforeKill

            $offsetAfterResume = (Restore-PusherOffset -StateFilePath $statePath).byteOffset
            $offsetAfterResume | Should -BeGreaterOrEqual $offsetBeforeKill
            ($offsetAfterResume % $script:TransportStreamPacketSizeBytes) | Should -Be 0
        } finally {
            Remove-TestPusher -Pusher $pusherHandle1 -PusherScriptPath $testPusherPath1
            Remove-TestPusher -Pusher $pusherHandle2 -PusherScriptPath $testPusherPath2
            Stop-ValidMpegtsGrowthWriter -Writer $writer
            Stop-SrtListener -Process $listenerBeforeKill
            if ($listenerAfterResume) { Stop-SrtListener -Process $listenerAfterResume }
        }
    }
}

Describe 'START-STALE-01 stale-file Start guard (260809-ow9)' -Tag 'Integration' {

    BeforeAll {
        function Start-G70NoFlushMpegtsGrowthWriter {
            <#
            .SYNOPSIS
            260816-g70 (START-STALE-02) fixture: a variant of TestHelpers.psm1's
            Start-ValidMpegtsGrowthWriter that deliberately never forces an OS-level
            disk flush (FlushFileBuffers) on the growing target file -- real OBS does
            not fsync every frame either, and it is precisely that deferred-flush
            behavior that leaves the NTFS directory entry (Get-ChildItem/FindFirstFile)
            frozen at its creation-time length/mtime while the file keeps growing
            underneath a still-open write handle.

            Measured directly on this machine (2026-08-16, this quick task): a writer
            calling FileStream.Flush($true) (Start-ValidMpegtsGrowthWriter's own
            behavior) forces the directory entry to stay current every poll -- it does
            NOT reproduce the incident. Dropping to a plain FileStream.Flush() (no
            forced disk sync -- .NET still pushes the write through to the OS cache,
            so a handle-based reader sees it immediately; only the MFT directory-entry
            refresh is deferred) reproduces the frozen Length=0 / frozen mtime pattern
            for the writer's entire run, exactly matching the PLAN.md incident
            measurement. This is why this test needs its OWN writer instead of reusing
            the shared TestHelpers.psm1 helper (not touched -- it is relied on by many
            other passing tests and changing its flush behavior is out of this plan's
            declared file scope).

            Same return shape as Start-ValidMpegtsGrowthWriter
            ([PSCustomObject]@{ Process; ScratchDirectory }), so the shared
            Stop-ValidMpegtsGrowthWriter teardown helper works unchanged.
            #>
            param(
                [Parameter(Mandatory)] [string] $SamplePath,
                [Parameter(Mandatory)] [string] $TargetFilePath,
                [int] $IntervalMilliseconds = 300,
                [int] $ChunkSizeBytes = 18800,
                [int] $TotalDurationSeconds = 45
            )

            $targetDirectory = Split-Path -Parent $TargetFilePath
            if ($targetDirectory -and -not (Test-Path -LiteralPath $targetDirectory)) {
                New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
            }

            $scratchDirectoryPath = Join-Path $env:TEMP ("g70-noflush-writer-{0}" -f ([Guid]::NewGuid()))
            New-Item -ItemType Directory -Path $scratchDirectoryPath -Force | Out-Null
            $writerScriptFilePath = Join-Path $scratchDirectoryPath 'Write-NoFlushGrowth.ps1'

            $writerScriptContent = @'
param(
    [Parameter(Mandatory)] [string] $SamplePath,
    [Parameter(Mandatory)] [string] $TargetFilePath,
    [Parameter(Mandatory)] [int] $IntervalMilliseconds,
    [Parameter(Mandatory)] [int] $ChunkSizeBytes,
    [Parameter(Mandatory)] [int] $TotalDurationSeconds
)
$ErrorActionPreference = 'Stop'

$sourceStream = [System.IO.FileStream]::new($SamplePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
$targetStream = [System.IO.FileStream]::new($TargetFilePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
try {
    $buffer = New-Object byte[] $ChunkSizeBytes
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $TotalDurationSeconds) {
        $bytesRead = $sourceStream.Read($buffer, 0, $buffer.Length)
        if ($bytesRead -le 0) {
            $sourceStream.Seek(0, [System.IO.SeekOrigin]::Begin) | Out-Null
            continue
        }
        $targetStream.Write($buffer, 0, $bytesRead)
        # Deliberately Flush() with NO forced-disk-sync argument (never Flush($true))
        # -- see this function's own header for why that is the whole point.
        $targetStream.Flush()
        Start-Sleep -Milliseconds $IntervalMilliseconds
    }
} finally {
    $sourceStream.Dispose()
    $targetStream.Dispose()
}
'@
            Set-Content -LiteralPath $writerScriptFilePath -Value $writerScriptContent -Encoding utf8

            $processArguments = @(
                '-NoProfile', '-NonInteractive', '-File', $writerScriptFilePath,
                '-SamplePath', $SamplePath,
                '-TargetFilePath', $TargetFilePath,
                '-IntervalMilliseconds', $IntervalMilliseconds,
                '-ChunkSizeBytes', $ChunkSizeBytes,
                '-TotalDurationSeconds', $TotalDurationSeconds
            )
            $writerProcess = Start-Process -FilePath 'pwsh' -ArgumentList $processArguments -WindowStyle Hidden -PassThru

            return [PSCustomObject]@{ Process = $writerProcess; ScratchDirectory = $scratchDirectoryPath }
        }
    }

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Remove-Module OffsetStore -ErrorAction SilentlyContinue
        Remove-Module ControlFlag -ErrorAction SilentlyContinue
        Remove-Module StatsStore -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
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
        Pop-Location
    }

    It 'holds while the newest recording is stale, then latches the fresh file at offset 0' {
        $workDirectory  = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $staleFilePath  = Join-Path $workDirectory 'recording-001.ts'
        $freshFilePath  = Join-Path $workDirectory 'recording-002.ts'
        $statePath      = Join-Path $workDirectory 'offset.json'
        # Sibling of the scratch state file, exactly like pusher.ps1's own
        # $statsFilePath = Join-Path (Split-Path -Parent $stateFilePath) 'stats.json'.
        $statsPath      = Join-Path $workDirectory 'stats.json'

        # The STALE newest-by-name candidate: a finished recording, backdated well past
        # the tuned 5s threshold below. No offset.json is written -- Resolve-ResumeOffset
        # yields a null file, so the null-resume start-pick guard branch under test is
        # the one Start-Pusher actually takes (never the SESS-01 resume path).
        Copy-Item -LiteralPath $script:SamplePath -Destination $staleFilePath -Force
        (Get-Item -LiteralPath $staleFilePath).LastWriteTimeUtc = ([DateTime]::UtcNow).AddSeconds(-120)

        $listenPort   = Get-FreeRelayPort
        $receivedPath = Join-Path $workDirectory 'received.ts'
        $listener     = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $staleFilePath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -StateFilePath $statePath -RecordingStartStaleAfterSeconds 5
        $writer = $null
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape('START-STALE-01: holding'))

            $combinedLogTextWhileWaiting = Get-TestPusherLog -Pusher $pusherHandle
            $combinedLogTextWhileWaiting | Should -Not -Match 'Following recording file:'
            (Test-Path -LiteralPath $statePath) | Should -BeFalse

            Wait-ForPusher -Pusher $pusherHandle -What 'stats that show the waiting state' -Condition {
                (Read-PusherStats -StatsFilePath $statsPath).pusherState -eq 'WaitingForRecording'
            }

            # Release the guard: a genuinely fresh sibling recording appears, growing now.
            New-Item -ItemType File -Path $freshFilePath -Force | Out-Null
            $writer = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $freshFilePath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape("Following recording file: $freshFilePath"))

            Wait-ForPusher -Pusher $pusherHandle -What 'an offset saved for the recording it must follow' -Condition {
                if (-not (Test-Path -LiteralPath $statePath)) { return $false }
                $savedState = Restore-PusherOffset -StateFilePath $statePath
                $savedState.file -eq $freshFilePath -and $savedState.byteOffset -gt 0
            }

            Stop-TestPusherProcess -Pusher $pusherHandle

            $combinedLogText = Get-TestPusherLog -Pusher $pusherHandle
            $combinedLogText | Should -Not -Match ([regex]::Escape("Following recording file: $staleFilePath"))
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer }
            Stop-SrtListener -Process $listener
        }
    }

    It 'latches the same file once it starts growing again (growth-arm proof)' {
        $workDirectory = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $staleFilePath = Join-Path $workDirectory 'recording-001.ts'
        $statePath     = Join-Path $workDirectory 'offset.json'
        $statsPath     = Join-Path $workDirectory 'stats.json'

        # A SINGLE backdated recording, no fresh sibling this time -- the only way this
        # guard can ever release is that SAME file resuming growth (the growth arm).
        Copy-Item -LiteralPath $script:SamplePath -Destination $staleFilePath -Force
        (Get-Item -LiteralPath $staleFilePath).LastWriteTimeUtc = ([DateTime]::UtcNow).AddSeconds(-120)

        $listenPort   = Get-FreeRelayPort
        $receivedPath = Join-Path $workDirectory 'received.ts'
        $listener     = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $staleFilePath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -StateFilePath $statePath -RecordingStartStaleAfterSeconds 5
        $writer = $null
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape('START-STALE-01: holding'))

            $combinedLogTextWhileWaiting = Get-TestPusherLog -Pusher $pusherHandle
            $combinedLogTextWhileWaiting | Should -Not -Match 'Following recording file:'

            # The latch below must be a reaction to growth, not the very first look at the file:
            # wait until the guard has polled the unchanged file again.
            $waitingEpochSeconds = [System.Collections.Generic.HashSet[double]]::new()
            Wait-ForPusher -Pusher $pusherHandle -What 'two published looks at the stale file' -Condition {
                $stats = Read-PusherStats -StatsFilePath $statsPath
                if ($stats) { $waitingEpochSeconds.Add($stats.updatedEpochSeconds) | Out-Null }
                $waitingEpochSeconds.Count -ge 2
            }

            $writer = Start-ValidMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $staleFilePath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape("Following recording file: $staleFilePath"))

            Wait-ForPusher -Pusher $pusherHandle -What 'an offset saved for the recording it must follow' -Condition {
                if (-not (Test-Path -LiteralPath $statePath)) { return $false }
                $savedState = Restore-PusherOffset -StateFilePath $statePath
                $savedState.file -eq $staleFilePath -and $savedState.byteOffset -gt 0
            }

            Stop-TestPusherProcess -Pusher $pusherHandle
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer }
            Stop-SrtListener -Process $listener
        }
    }

    It 'honors an operator stop while the guard is holding -- exits 0, never opens the stale file, and publishes an honest final state' {
        $workDirectory = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $staleFilePath = Join-Path $workDirectory 'recording-001.ts'
        $statePath     = Join-Path $workDirectory 'offset.json'
        # Sibling of the scratch state file, exactly like pusher.ps1's own
        # $statsFilePath = Join-Path (Split-Path -Parent $stateFilePath) 'stats.json'.
        $statsPath     = Join-Path $workDirectory 'stats.json'
        $controlPath   = Join-Path $workDirectory 'control.json'

        # A stale newest-by-name candidate -- the guard must be actively holding on it
        # (no offset.json, so the null-resume start-pick branch under test is the one
        # Start-Pusher takes) at the moment the operator's stop signal arrives.
        Copy-Item -LiteralPath $script:SamplePath -Destination $staleFilePath -Force
        (Get-Item -LiteralPath $staleFilePath).LastWriteTimeUtc = ([DateTime]::UtcNow).AddSeconds(-120)

        # The pusher must be RUNNING (desired=streaming) when it starts -- same control
        # channel and convention as Integration.ExplicitStop.Tests.ps1 -- before the
        # operator's later stop.
        Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'streaming'

        # No SRT listener is started here, deliberately: while the guard holds, the
        # wait loop never reaches Build-FfmpegArguments/Start-FfmpegProcess, so no
        # ffmpeg process is ever spawned and no listener is ever needed for this case.
        $listenPort = Get-FreeRelayPort

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $staleFilePath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort $listenPort -StateFilePath $statePath -ControlFilePath $controlPath -RecordingStartStaleAfterSeconds 5
        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape('START-STALE-01: holding'))
            $pusherHandle.Process.HasExited | Should -BeFalse -Because 'the pusher must still be alive and waiting at the moment the stop is pressed'

            # THE OPERATOR PRESSES STOP while the guard is still holding -- same control
            # channel Get-ResolvedExplicitStopRequest reads (via
            # Test-PusherExplicitStopRequested), the same seam stop.ps1 and Phase 5's
            # dashboard Stop button write (Integration.ExplicitStop.Tests.ps1 convention).
            Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'stopped'

            Wait-ForPusher -Pusher $pusherHandle -What 'an explicit operator stop ends a waiting pusher' -Condition { $pusherHandle.Process.HasExited }
            $pusherHandle.Process.ExitCode | Should -Be 0 -Because 'a stop while waiting is a clean end-of-service -- no FileStream/ffmpeg was ever opened to drain'

            $combinedLogText = Get-TestPusherLog -Pusher $pusherHandle
            # (b) never opened the stale file: the guard must never have latched, so
            # Open-TailerFileStream (and the "Following recording file:" log line that
            # immediately follows it) was never reached.
            $combinedLogText | Should -Not -Match 'Following recording file:' -Because 'the guard must never have latched onto the stale file before the stop arrived'
            $combinedLogText | Should -Match ([regex]::Escape('START-STALE-01: operator stop requested while waiting'))
            (Test-Path -LiteralPath $statePath) | Should -BeFalse -Because 'no offset was ever committed -- the pusher never opened a FileStream to read from'

            # Belt-and-suspenders proof the file was never opened by this process: an
            # exclusive-access FileStream (FileShare.None) against the exact stale path
            # succeeds immediately now that the pusher has exited -- if pusher.ps1 (or an
            # ffmpeg child it spawned) had ever held it open, this would still be
            # contended for a moment right after a graceful exit.
            $exclusiveStream = [System.IO.File]::Open($staleFilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $exclusiveStream.Dispose()

            # (c) final published state is honest -- never Streaming.
            (Test-Path -LiteralPath $statsPath) | Should -BeTrue -Because 'the wait loop publishes a terminal Stopped record before returning'
            $finalStats = Get-Content -LiteralPath $statsPath -Raw | ConvertFrom-Json
            $finalStats.pusherState | Should -Be 'Stopped'
            $finalStats.pusherState | Should -Not -Be 'Streaming'
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
        }
    }

    It 'latches a growing recording whose NTFS directory entry is frozen and stale (260816-g70, START-STALE-02)' {
        $workDirectory     = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
        $candidateFilePath = Join-Path $workDirectory 'recording-001.ts'
        $statePath         = Join-Path $workDirectory 'offset.json'

        $listenPort   = Get-FreeRelayPort
        $receivedPath = Join-Path $workDirectory 'received.ts'
        $listener     = Start-SrtListener -Port $listenPort -OutputPath $receivedPath

        $staleThresholdSeconds = 5
        $writer         = $null
        $testPusherPath = $null
        $pusherHandle   = $null
        try {
            # Order matters and is the entire point of the fixture: start the writer
            # FIRST, before the pusher and before the tuned staleness threshold has
            # elapsed, so at pusher-start time the candidate already looks (via
            # directory enumeration) like it has been sitting untouched past the
            # threshold -- exactly the 2026-08-16 incident's shape -- while it is in
            # fact growing right now under a still-open write handle.
            $writer = Start-G70NoFlushMpegtsGrowthWriter -SamplePath $script:SamplePath -TargetFilePath $candidateFilePath `
                -IntervalMilliseconds 300 -ChunkSizeBytes 18800 -TotalDurationSeconds 600

            # Fixture precondition, folder enumeration ONLY (Get-ChildItem over the
            # directory) -- never Get-Item, FileInfo.Refresh, or any handle open on the
            # candidate file itself before this assertion. Any per-file query (as
            # opposed to a directory-level enumeration) refreshes the very NTFS
            # directory-entry cache this fixture depends on staying stale, silently
            # turning this into a green test that proves nothing (confirmed live on
            # this machine: interleaving a handle-based read un-freezes the very next
            # enumeration).
            $preconditionSatisfied = $false
            $preconditionDeadline = [DateTime]::UtcNow.AddSeconds(60)
            while (-not $preconditionSatisfied -and [DateTime]::UtcNow -lt $preconditionDeadline) {
                Start-Sleep -Milliseconds 500
                $candidate = Get-ChildItem -LiteralPath $workDirectory -Filter 'recording-*.ts' -File | Select-Object -First 1
                $preconditionSatisfied = $candidate -and $candidate.Length -eq 0 -and
                    ([DateTime]::UtcNow - $candidate.LastWriteTimeUtc).TotalSeconds -ge ($staleThresholdSeconds + 4)
            }

            if (-not $preconditionSatisfied) {
                Set-ItResult -Inconclusive -Because 'the OS did not leave the directory entry frozen/stale this run (it may have refreshed the cache on its own timing) -- the START-STALE-02 condition could not be staged, so this run proves nothing either way'
                return
            }

            $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $candidateFilePath -RecordingFilenameGlob 'recording-*.ts' `
                -RelayPort $listenPort -StateFilePath $statePath -RecordingStartStaleAfterSeconds $staleThresholdSeconds
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            Wait-ForPusherLog -Pusher $pusherHandle -Pattern ([regex]::Escape("Following recording file: $candidateFilePath"))

            Wait-ForPusher -Pusher $pusherHandle -What 'an offset saved for the recording it must follow' -Condition {
                if (-not (Test-Path -LiteralPath $statePath)) { return $false }
                $savedState = Restore-PusherOffset -StateFilePath $statePath
                $savedState.file -eq $candidateFilePath -and $savedState.byteOffset -gt 0
            }

            Stop-TestPusherProcess -Pusher $pusherHandle
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            if ($writer) { Stop-ValidMpegtsGrowthWriter -Writer $writer }
            Stop-SrtListener -Process $listener
        }
    }
}
