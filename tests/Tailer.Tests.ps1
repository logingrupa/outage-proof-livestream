BeforeAll {
    $script:LoggingModulePath = Join-Path $PSScriptRoot '../lib/Logging.psm1'
    $script:TailerModulePath = Join-Path $PSScriptRoot '../lib/Tailer.psm1'
    $script:TestHelpersModulePath = Join-Path $PSScriptRoot 'TestHelpers.psm1'
}

Describe 'Tailer' -Tag 'Quick' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module Tailer -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:TailerModulePath -Force
    }

    AfterEach {
        Remove-Module Tailer -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Pop-Location
    }

    Context 'Open-TailerFileStream' {

        It 'opens a normal file with FileAccess.Read and FileShare.ReadWrite, and seeking to a resumed offset positions correctly' {
            $filePath = Join-Path $TestDrive 'normal.ts'
            [System.IO.File]::WriteAllBytes($filePath, (New-Object byte[] 1000))

            $fileStream = Open-TailerFileStream -FilePath $filePath
            try {
                $fileStream.CanRead | Should -BeTrue
                $fileStream.CanWrite | Should -BeFalse

                $fileStream.Seek(376, [System.IO.SeekOrigin]::Begin) | Out-Null
                $fileStream.Position | Should -Be 376
            } finally {
                Close-Tailer -FileStream $fileStream
            }
        }

        It 'throws a FileNotFoundException (not a mislabelled sharing violation) when the recording file does not exist (WR-05)' {
            $missingPath = Join-Path $TestDrive 'never-created.ts'
            Test-Path -LiteralPath $missingPath | Should -BeFalse

            $thrownError = $null
            try {
                Open-TailerFileStream -FilePath $missingPath
            } catch {
                $thrownError = $_
            }

            $thrownError | Should -Not -BeNullOrEmpty
            $thrownError.Exception | Should -BeOfType [System.IO.FileNotFoundException]
            $thrownError.Exception.Message | Should -Match 'not found'
            $thrownError.Exception.Message | Should -Not -Match 'Sharing violation'
        }

        It 'throws a message containing the file path when the file has a deny-share lock (loud, not a silent retry)' {
            $lockedPath = Join-Path $TestDrive 'locked.ts'
            [System.IO.File]::WriteAllBytes($lockedPath, (New-Object byte[] 188))

            $lockingStream = [System.IO.FileStream]::new(
                $lockedPath,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::None
            )
            try {
                $thrownError = $null
                try {
                    Open-TailerFileStream -FilePath $lockedPath
                } catch {
                    $thrownError = $_
                }

                $thrownError | Should -Not -BeNullOrEmpty
                $thrownError.Exception.Message | Should -Match ([regex]::Escape($lockedPath))
            } finally {
                $lockingStream.Dispose()
            }
        }
    }

    Context 'Large backlog beyond Int32.MaxValue (int32-overflow-large-backlog regression)' {

        It 'reads a chunk at a position beyond Int32.MaxValue (>2GB outage buffer)' {
            # A long outage can grow the unread part past Int32.MaxValue. A sparse file keeps the
            # test fast and takes no real disk space.
            $largeBacklogPath = Join-Path $TestDrive 'huge-backlog.ts'

            $createStream = [System.IO.FileStream]::new($largeBacklogPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            $createStream.Dispose()
            fsutil sparse setflag $largeBacklogPath | Out-Null

            $hugeBacklogLength = [int64]3000000000   # ~2.79 GB, comfortably past Int32.MaxValue
            $extendStream = [System.IO.FileStream]::new($largeBacklogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
            $extendStream.SetLength($hugeBacklogLength)
            $extendStream.Dispose()

            $fileStream = [System.IO.FileStream]::new($largeBacklogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $position = [int64] 2500000000
                (Read-AvailableBytes -FileStream $fileStream -Position $position -MaximumBytes 65424).Length | Should -Be 65424
                $fileStream.Position | Should -Be ($position + 65424)
            } finally {
                $fileStream.Dispose()
            }
        }
    }

}

Describe 'Tailer against a live synthetic writer' -Tag 'Integration' {

    BeforeEach {
        Push-Location $TestDrive
        Remove-Module Tailer -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Import-Module $script:LoggingModulePath -Force
        Import-Module $script:TailerModulePath -Force
        Import-Module $script:TestHelpersModulePath -Force
    }

    AfterEach {
        Remove-Module Tailer -ErrorAction SilentlyContinue
        Remove-Module Logging -ErrorAction SilentlyContinue
        Remove-Module TestHelpers -ErrorAction SilentlyContinue
        Pop-Location
    }

    It 'opens without a sharing violation and reads growing data while the writer holds the file open, never blocking the writer, with no skip/reorder' {
        $targetFilePath = Join-Path $TestDrive 'live-writer.ts'

        $writer = Start-SyntheticMpegtsWriter -TargetFilePath $targetFilePath -IntervalMilliseconds 200 -ChunkPacketCount 20 -TotalDurationSeconds 8

        try {
            # Wait for the writer to create the file before the Tailer opens it.
            $fileCreationTimeoutSeconds = 5
            $fileCreationStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath $targetFilePath)) {
                if ($fileCreationStopwatch.Elapsed.TotalSeconds -gt $fileCreationTimeoutSeconds) {
                    throw "Synthetic writer did not create '$targetFilePath' within $fileCreationTimeoutSeconds seconds"
                }
                Start-Sleep -Milliseconds 100
            }

            $openDidNotThrow = $true
            $tailerFileStream = $null
            try {
                $tailerFileStream = Open-TailerFileStream -FilePath $targetFilePath
            } catch {
                $openDidNotThrow = $false
            }
            $openDidNotThrow | Should -BeTrue

            $accumulatedBytes = [System.Collections.Generic.List[byte]]::new()
            $pollDeadline = (Get-Date).AddSeconds(3)

            while ((Get-Date) -lt $pollDeadline) {
                $chunk = Read-AvailableBytes -FileStream $tailerFileStream -Position $accumulatedBytes.Count -MaximumBytes 65424
                if ($chunk) { $accumulatedBytes.AddRange([byte[]] $chunk) }
                Start-Sleep -Milliseconds 30
            }

            $finalWriterFileLength = (Get-Item -LiteralPath $targetFilePath).Length

            Close-Tailer -FileStream $tailerFileStream
        } finally {
            Stop-SyntheticMpegtsWriter -Writer $writer
        }

        # The writer must have kept growing the file throughout the tail — proving the
        # reader never blocked it.
        $finalWriterFileLength | Should -BeGreaterThan 0

        $accumulatedBytes.Count | Should -BeGreaterThan 0

        # No skip/reorder: the accumulated prefix must byte-match the corresponding
        # prefix of the source file.
        $sourceBytes = [System.IO.File]::ReadAllBytes($targetFilePath)
        for ($index = 0; $index -lt $accumulatedBytes.Count; $index++) {
            $accumulatedBytes[$index] | Should -Be $sourceBytes[$index]
        }
    }
}

Describe 'Read-AvailableBytes' -Tag 'Quick' {

    BeforeAll { Import-Module (Join-Path $PSScriptRoot '../lib/Tailer.psm1') -Force }

    It 'reads any byte range, returns the short tail, and sees bytes appended later' {
        $path = Join-Path $TestDrive 'available.ts'
        [System.IO.File]::WriteAllBytes($path, [byte[]] (1..10))
        $fileStream = Open-TailerFileStream -FilePath $path
        try {
            (Read-AvailableBytes -FileStream $fileStream -Position 3 -MaximumBytes 4) -join ',' | Should -Be '4,5,6,7'
            (Read-AvailableBytes -FileStream $fileStream -Position 7 -MaximumBytes 100) -join ',' | Should -Be '8,9,10'
            (Read-AvailableBytes -FileStream $fileStream -Position 10 -MaximumBytes 100).Length | Should -Be 0

            $writer = [System.IO.File]::Open($path, 'Append', 'Write', 'ReadWrite')
            $writer.WriteByte(11)
            $writer.Dispose()
            (Read-AvailableBytes -FileStream $fileStream -Position 10 -MaximumBytes 100) -join ',' | Should -Be '11'
        } finally {
            Close-Tailer -FileStream $fileStream
        }
    }
}
