# Integration.SrtBackpressure.Tests.ps1
# Front A failure-injection proof (260718-j58/HARDEN-A): the PRIMARY destabilizer fix.
#
# THE DEFECT THIS FILE PROVES FIXED. Under bond congestion ffmpeg's SRT send buffer
# fills, so its stdin write stalls -- BEFORE this fix, Write-FfmpegStdin unconditionally
# killed ffmpeg on the first stdin-write timeout and the loop classified it as
# NetworkDeath and reconnected, tearing the session down every ~8-10s under load. In
# file mode a full send buffer is NORMAL, TCP-like backpressure that self-heals when the
# bond drains; killing on it was the destabilizer.
#
# WHY THIS FILE DOES NOT INDUCE REAL SRT BOND CONGESTION. A genuine SRT-listener-side
# receive stall proved too fragile to reproduce deterministically against this
# ffmpeg/libsrt build in isolation from a real bonded WAN. Per the plan's own documented
# fallback, this file drives the stall through the FfmpegProcess seam instead: a small
# pwsh stand-in "ffmpeg" (New-StdinStallStandinFfmpeg, TestHelpers.psm1) that simply does
# not drain its own stdin for a controlled window -- the OS pipe buffer genuinely fills
# and a real Write-FfmpegStdin call genuinely times out, with no fabrication inside
# FfmpegProcess.psm1 itself. This proves the PUSHER's hold/escalate decision end-to-end
# against a real stdin pipe, without requiring a real SRT connection at all.
#
# tests/Integration.KillAndResume.Tests.ps1 (genuine ffmpeg-exit/pipe-fault death) is
# NOT modified by this file and must stay green -- proving Front A changed nothing about
# how a real death is handled.

BeforeAll {
    $script:RepoRootPath          = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:LoggingModulePath     = Join-Path $script:RepoRootPath 'lib/Logging.psm1'
    $script:OffsetStoreModulePath = Join-Path $script:RepoRootPath 'lib/OffsetStore.psm1'
    $script:ControlFlagModulePath = Join-Path $script:RepoRootPath 'lib/ControlFlag.psm1'
    $script:StatsStoreModulePath  = Join-Path $script:RepoRootPath 'lib/StatsStore.psm1'
    $script:TestHelpersModulePath = Join-Path $PSScriptRoot 'TestHelpers.psm1'
}

Describe 'Front A: pusher holds ONE SRT session through transient backpressure (260718-j58)' -Tag 'Integration' {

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

    It 'Scenario 1: a transient stall below SRT_STALL_TOLERANCE_SECONDS holds the session -- no restart, offset frozen, then resumes byte-exact' {
        $testWorkDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        New-Item -ItemType Directory -Path $testWorkDirectory -Force | Out-Null
        $samplePath          = Join-Path $testWorkDirectory 'sample.ts'
        $recordingFolderPath = Join-Path $testWorkDirectory 'recordings'
        New-Item -ItemType Directory -Path $recordingFolderPath -Force | Out-Null
        $recordingPath = Join-Path $recordingFolderPath 'recording-001.ts'
        $receivedPath  = Join-Path $testWorkDirectory 'received.ts'
        $statePath     = Join-Path $testWorkDirectory 'offset.json'
        $controlPath   = Join-Path $testWorkDirectory 'control.json'
        $statsPath     = Join-Path $testWorkDirectory 'stats.json'
        New-SampleMpegtsFile -OutputPath $samplePath -DurationSeconds 20 -VideoSize '320x240' -FrameRate 25 | Out-Null

        # The stand-in does not drain until this test says so, well inside the tuned stall
        # tolerance below, so the pusher must never escalate to a reconnect.
        $releaseFilePath = Join-Path $testWorkDirectory 'release'
        $standin = New-StdinStallStandinFfmpeg -ScratchDirectory (Join-Path $testWorkDirectory 'standin') `
            -ReceivedFilePath $receivedPath -ReleaseFilePath $releaseFilePath

        Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'streaming'

        $writer = Start-ValidMpegtsGrowthWriter -SamplePath $samplePath -TargetFilePath $recordingPath

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort 19999 -StateFilePath $statePath -ControlFilePath $controlPath -ObsLivenessOverrideLiteral '{ $true }' `
            -FfmpegPath $standin.WrapperPath -WatchdogTimeoutMilliseconds 300 -SrtStallToleranceSeconds 60

        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            # The stall is real once the pusher reports it. Then it must hold: the same session,
            # no reconnect, and the offset frozen at the last accepted byte.
            Wait-ForPusherLog -Pusher $pusherHandle -Pattern 'SRT send buffer backpressure -- holding the session'
            $lastEpochSecondsBeforeStall = (Read-PusherStats -StatsFilePath $statsPath).updatedEpochSeconds
            Wait-ForPusher -Pusher $pusherHandle -What 'stats published during the stall' -Condition {
                $stats = Read-PusherStats -StatsFilePath $statsPath
                $stats -and $stats.updatedEpochSeconds -gt $lastEpochSecondsBeforeStall
            }
            $statsAtStallStart = Read-PusherStats -StatsFilePath $statsPath
            Wait-ForPusher -Pusher $pusherHandle -What 'the pusher holds the stalled session for 3 s' -Condition {
                $stats = Read-PusherStats -StatsFilePath $statsPath
                $stats -and ($stats.updatedEpochSeconds - $statsAtStallStart.updatedEpochSeconds) -ge 3
            }
            $statsDuringStall = Read-PusherStats -StatsFilePath $statsPath
            $statsDuringStall.cumulativeReconnectCount | Should -Be 0 -Because 'a transient stall below tolerance must never reconnect'
            $statsDuringStall.offsetBytes | Should -Be $statsAtStallStart.offsetBytes -Because 'bytes the peer has not accepted must never count as sent (D-04)'

            New-Item -ItemType File -Path $releaseFilePath | Out-Null
            Wait-ForPusherLog -Pusher $pusherHandle -Pattern 'Held SRT session resumed'
            Wait-ForPusher -Pusher $pusherHandle -What 'the held session delivers' -Condition { (Get-FileLength $receivedPath) -gt 18800 }

            $statsAfterResume = Read-PusherStats -StatsFilePath $statsPath
            $statsAfterResume | Should -Not -BeNullOrEmpty
            $statsAfterResume.cumulativeReconnectCount | Should -Be 0 -Because 'a transient backpressure stall must resolve WITHOUT any reconnect (Front A)'

            $receivedLength = (Get-Item -LiteralPath $receivedPath).Length
            $sampleLength = (Get-Item -LiteralPath $samplePath).Length
            $compareLength = [Math]::Min($receivedLength, $sampleLength)
            $compareLength | Should -BeGreaterThan 18800 -Because 'the byte-identity check must cover a substantial range'
            Test-ByteRangeEquality -SourcePath $recordingPath -ReceivedPath $receivedPath -StartOffset 0 -Length $compareLength |
                Should -BeTrue -Because 'a held-then-resumed session must deliver byte-exact, in-order data -- no skip, no reorder'
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
        }
    }

    It 'Scenario 2: a stall past SRT_STALL_TOLERANCE_SECONDS escalates to exactly one reconnect, then resumes byte-exact' {
        $testWorkDirectory = Join-Path $TestDrive ("case-{0}" -f ([Guid]::NewGuid().ToString('N').Substring(0, 8)))
        New-Item -ItemType Directory -Path $testWorkDirectory -Force | Out-Null
        $samplePath          = Join-Path $testWorkDirectory 'sample.ts'
        $recordingFolderPath = Join-Path $testWorkDirectory 'recordings'
        New-Item -ItemType Directory -Path $recordingFolderPath -Force | Out-Null
        $recordingPath = Join-Path $recordingFolderPath 'recording-001.ts'
        $receivedPath  = Join-Path $testWorkDirectory 'received.ts'
        $statePath     = Join-Path $testWorkDirectory 'offset.json'
        $controlPath   = Join-Path $testWorkDirectory 'control.json'
        $statsPath     = Join-Path $testWorkDirectory 'stats.json'
        $attemptCounterPath = Join-Path $testWorkDirectory 'attempt-counter.txt'
        New-SampleMpegtsFile -OutputPath $samplePath -DurationSeconds 20 -VideoSize '320x240' -FrameRate 25 | Out-Null

        # Attempt 1 (the initial ffmpeg launch) NEVER drains -- simulating a genuinely
        # dead/stuck peer. Attempt 2 (the reconnect Front A must perform once the
        # 10s tolerance is exceeded) drains as soon as its pwsh has started, so the pusher can
        # be observed recovering cleanly after exactly one reconnect. The tolerance has to be
        # longer than that start: with 2s a loaded machine turned it into a second stall and a
        # second, legitimate reconnect.
        $standin = New-StdinStallStandinFfmpeg -ScratchDirectory (Join-Path $testWorkDirectory 'standin') `
            -ReceivedFilePath $receivedPath -AttemptCounterFilePath $attemptCounterPath -StallForeverOnAttempts @(1)

        Set-PusherDesiredState -ControlFilePath $controlPath -DesiredState 'streaming'

        $writer = Start-ValidMpegtsGrowthWriter -SamplePath $samplePath -TargetFilePath $recordingPath

        $testPusherPath = New-TestTunedPusherCopy -RecordingFilePath $recordingPath -RecordingFilenameGlob 'recording-*.ts' `
            -RelayPort 19998 -StateFilePath $statePath -ControlFilePath $controlPath -ObsLivenessOverrideLiteral '{ $true }' `
            -FfmpegPath $standin.WrapperPath -WatchdogTimeoutMilliseconds 300 -SrtStallToleranceSeconds 10 `
            -BackoffBaseMilliseconds 100 -BackoffCeilingMilliseconds 500

        $pusherHandle = $null
        try {
            $pusherHandle = Start-TestPusherProcess -PusherScriptPath $testPusherPath

            # The tolerance-exceeded escalation must reconnect to a fresh ffmpeg instance
            # (attempt 2), which drains -- bytes must start flowing.
            Wait-ForPusher -Pusher $pusherHandle -What 'the reconnected session delivers' -Condition { (Get-FileLength $receivedPath) -gt 18800 }

            $stats = Read-PusherStats -StatsFilePath $statsPath
            $stats | Should -Not -BeNullOrEmpty
            $stats.cumulativeReconnectCount | Should -Be 1 -Because 'exactly one reconnect must fire -- neither zero (never escalated) nor more than one (a second, unnecessary reconnect)'

            $receivedLength = (Get-Item -LiteralPath $receivedPath).Length
            $sampleLength = (Get-Item -LiteralPath $samplePath).Length
            $compareLength = [Math]::Min($receivedLength, $sampleLength)
            $compareLength | Should -BeGreaterThan 18800 -Because 'the byte-identity check must cover a substantial range'
            Test-ByteRangeEquality -SourcePath $recordingPath -ReceivedPath $receivedPath -StartOffset 0 -Length $compareLength |
                Should -BeTrue -Because 'the reconnect must resume byte-exact from the persisted offset (D-05 margin only) -- no permanent gap'
        } finally {
            Remove-TestPusher -Pusher $pusherHandle -PusherScriptPath $testPusherPath
            Stop-ValidMpegtsGrowthWriter -Writer $writer
        }
    }
}
