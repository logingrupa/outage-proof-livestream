# DeliveryStore.Tests.ps1
# Unit tests for lib/DeliveryStore.psm1: segment ids, the list of unfinished recordings that
# has to survive a crash.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../lib/Logging.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1') -Force
}

Describe 'DeliveryStore' -Tag 'Quick' {

    BeforeEach {
        Set-LogDirectory (Join-Path $TestDrive 'logs')
        $script:StateDirectory = Join-Path $TestDrive ([Guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:StateDirectory | Out-Null
        $script:RecordingPath = Join-Path $script:StateDirectory 'recording.ts'
        [System.IO.File]::WriteAllBytes($script:RecordingPath, [byte[]]::new(1000))
        $script:EmptyState = Read-DeliveryState -StateDirectory $script:StateDirectory
        $script:OtherState = Read-DeliveryState -StateDirectory $script:StateDirectory
        [System.IO.File]::SetCreationTimeUtc($script:RecordingPath, [DateTime]::new(2026, 12, 27, 8, 5, 9, [DateTimeKind]::Utc))
    }

    Context 'Segment ids' {

        It 'match the protocol pattern, start with the UTC creation time and end with the base' {
            $segmentId = (Add-DeliverySegment -DeliveryState $script:EmptyState -RecordingFilePath $script:RecordingPath -BaseOffset 188).segmentId

            $segmentId | Should -MatchExactly '^\d{8}-\d{6}-[0-9a-f]{8}-\d{14}$'
            $segmentId | Should -BeLike '20261227-080509-*-00000000000188'
        }

        It 'stay the same while the recording grows, and differ by base only after Skip to live' {
            $first = Add-DeliverySegment -DeliveryState $script:EmptyState -RecordingFilePath $script:RecordingPath
            [System.IO.File]::AppendAllText($script:RecordingPath, 'more')
            $again = Add-DeliverySegment -DeliveryState (Read-DeliveryState -StateDirectory $script:StateDirectory) -RecordingFilePath $script:RecordingPath
            $live = Add-DeliverySegment -DeliveryState $script:EmptyState -RecordingFilePath $script:RecordingPath -BaseOffset 940

            $again.segmentId | Should -BeExactly $first.segmentId
            $live.segmentId | Should -BeExactly ($first.segmentId.Substring(0, 25) + '00000000000940')
        }

        It 'rise past the newest id used, also after a restart, when the clock was set back' {
            $deliveryState = $script:EmptyState
            $first = Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $script:RecordingPath
            Close-DeliverySegment -DeliveryState $deliveryState -Segment $first -Outcome 'finished'
            $deliveryState.History.Clear()
            Save-DeliveryState -StateDirectory $script:StateDirectory -DeliveryState $deliveryState
            $earlierPath = Join-Path $script:StateDirectory 'earlier.ts'
            [System.IO.File]::WriteAllText($earlierPath, 'x')
            [System.IO.File]::SetCreationTimeUtc($earlierPath, [DateTime]::new(2026, 12, 27, 7, 0, 0, [DateTimeKind]::Utc))
            $realHash = (Add-DeliverySegment -DeliveryState $script:OtherState -RecordingFilePath $earlierPath).segmentId.Substring(16, 8)

            $second = Add-DeliverySegment -DeliveryState (Read-DeliveryState -StateDirectory $script:StateDirectory) -RecordingFilePath $earlierPath

            $second.segmentId | Should -BeExactly "20261227-080510-$realHash-00000000000000"
        }

        It 'keep a stored id when a known segment is resumed, and jump past NotBeforeUtc when asked' {
            $storedId = '20260101-000000-0123abcd-00000000000000'
            (Add-DeliverySegment -DeliveryState $script:EmptyState -RecordingFilePath $script:RecordingPath -SegmentId $storedId).segmentId | Should -BeExactly $storedId

            $jumped = Add-DeliverySegment -DeliveryState $script:EmptyState -RecordingFilePath $script:RecordingPath -NotBeforeUtc ([DateTime]::new(2027, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
            $jumped.segmentId | Should -BeLike '20270101-000000-*'
        }
    }

    Context 'The persisted list' {

        It 'is empty on a first start' {
            (Read-DeliveryState -StateDirectory $script:StateDirectory).Segments.Count | Should -Be 0
        }

        It 'round-trips segments beyond 4 GB in order, together with the history' {
            $deliveryState = Read-DeliveryState -StateDirectory $script:StateDirectory
            $first = Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $script:RecordingPath
            $second = Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $script:RecordingPath -BaseOffset 5000000088
            $second.confirmedBytes = [long] 6000000000
            $second.finishOffset = [long] 11000000000
            Close-DeliverySegment -DeliveryState $deliveryState -Segment $first -Outcome 'finished'
            Save-DeliveryState -StateDirectory $script:StateDirectory -DeliveryState $deliveryState

            $restored = Read-DeliveryState -StateDirectory $script:StateDirectory

            $restored.Segments.Count | Should -Be 1
            $restored.Segments[0].segmentId | Should -BeExactly $second.segmentId
            $restored.Segments[0].baseOffset | Should -Be 5000000088
            $restored.Segments[0].confirmedBytes | Should -Be 6000000000
            $restored.Segments[0].finishOffset | Should -Be 11000000000
            $recording = @{ DeliveryState = $restored; RecordingFilePath = $script:RecordingPath }
            (Get-LatestDeliveryHistoryEntry @recording -CreatedUtcTicks $first.createdUtcTicks).outcome | Should -Be 'finished'
            Get-LatestDeliveryHistoryEntry @recording -CreatedUtcTicks ($first.createdUtcTicks + 1) | Should -BeNullOrEmpty -Because 'the same path can later hold another recording'
            @(Get-ChildItem -LiteralPath $script:StateDirectory -Filter '*.tmp').Count | Should -Be 0
        }

        It 'keeps a corrupt list aside instead of throwing or deleting it (<Name>)' -ForEach @(
            @{ Name = 'broken JSON'; Content = '{ not json' }
            @{ Name = 'an invalid segment id'; Content = '{"segments":[{"segmentId":"../evil"}],"setAside":[],"history":[]}' }
            @{ Name = 'a negative offset'; Content = '{"segments":[{"segmentId":"20260101-000000-0123abcd-00000000000000","recordingFilePath":"a.ts","createdUtcTicks":1,"baseOffset":-1,"confirmedBytes":0,"isAbandoned":false,"finishOffset":null}],"setAside":[],"history":[]}' }
            @{ Name = 'an unknown outcome'; Content = '{"segments":[],"setAside":[],"history":[{"segmentId":"20260101-000000-0123abcd-00000000000000","recordingFilePath":"a.ts","createdUtcTicks":1,"baseOffset":0,"endOffset":0,"endedUtcTicks":1,"outcome":"banana"}]}' }
        ) {
            [System.IO.File]::WriteAllText((Join-Path $script:StateDirectory 'delivery.json'), $Content)

            (Read-DeliveryState -StateDirectory $script:StateDirectory).Segments.Count | Should -Be 0

            @(Get-ChildItem -LiteralPath $script:StateDirectory -Filter 'delivery.json.corrupt-*').Count | Should -Be 1
        }
    }

    Context 'Reading while the pusher saves (finding 1 of the 4d5cc01 review)' {

        BeforeEach {
            $deliveryState = Read-DeliveryState -StateDirectory $script:StateDirectory
            Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $script:RecordingPath | Out-Null
            Save-DeliveryState -StateDirectory $script:StateDirectory -DeliveryState $deliveryState
            $script:StatePath = Join-Path $script:StateDirectory 'delivery.json'
        }

        It 'never comes back empty and never moves a good file away' {
            $writer = [powershell]::Create()
            $writer.AddScript({
                    param($ModulePath, $StateDirectory)
                    Import-Module $ModulePath
                    $deliveryState = Read-DeliveryState -StateDirectory $StateDirectory
                    $end = [DateTime]::UtcNow.AddSeconds(4)
                    $refusedCount = 0
                    while ([DateTime]::UtcNow -lt $end) {
                        # A reader can hold the file through all rename attempts; the pusher
                        # logs that and saves again a second later.
                        try { Save-DeliveryState -StateDirectory $StateDirectory -DeliveryState $deliveryState } catch { $refusedCount++ }
                    }
                    $refusedCount
                }.ToString()).AddArgument((Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1')).AddArgument($script:StateDirectory) | Out-Null
            $running = $writer.BeginInvoke()

            $emptyCount = 0
            while (-not $running.IsCompleted) {
                if ((Read-DeliveryState -StateDirectory $script:StateDirectory).Segments.Count -eq 0) { $emptyCount++ }
            }
            $writer.EndInvoke($running) | Out-Null
            $writer.Dispose()

            $emptyCount | Should -Be 0
            @(Get-ChildItem -LiteralPath $script:StateDirectory -Filter '*.corrupt-*').Count | Should -Be 0
        }

        It 'throws, and leaves the file in place, when it stays locked' {
            $lock = [System.IO.File]::Open($script:StatePath, 'Open', 'Read', 'None')
            try {
                { Read-DeliveryState -StateDirectory $script:StateDirectory } | Should -Throw
            } finally {
                $lock.Dispose()
            }

            (Read-DeliveryState -StateDirectory $script:StateDirectory).Segments.Count | Should -Be 1
        }
    }
}
