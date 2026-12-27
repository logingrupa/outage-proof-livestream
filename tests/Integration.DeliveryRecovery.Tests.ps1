# Integration.DeliveryRecovery.Tests.ps1
# What happens after something went wrong or the operator changed their mind: crashes while
# finishing, lost or unreadable files, old leftovers, overwritten recordings, and Start
# pressed while another request is still being carried out. Same setup as
# Integration.ConfirmedPusher.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'DeliveryTestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Logging.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/ControlFlag.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryStore.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/DeliveryMarkers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Clock.psm1') -Force
    . (Join-Path $PSScriptRoot 'ConfirmedPusherScenario.ps1')

    function Add-ListedRecording([string] $Path) {
        # A recording an earlier run left unfinished.
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        Add-RandomBytes -Path $Path -Count 100001
        $deliveryState = Read-DeliveryState -StateDirectory $script:Settings.StateDirectory
        Add-DeliverySegment -DeliveryState $deliveryState -RecordingFilePath $Path | Out-Null
        Save-DeliveryState -StateDirectory $script:Settings.StateDirectory -DeliveryState $deliveryState
    }

    function Set-ListedConfirmed([long] $ConfirmedBytes, $FinishOffset) {
        $deliveryState = Read-DeliveryState -StateDirectory $script:Settings.StateDirectory
        $deliveryState.Segments[0].confirmedBytes = $ConfirmedBytes
        $deliveryState.Segments[0].finishOffset = $FinishOffset
        Save-DeliveryState -StateDirectory $script:Settings.StateDirectory -DeliveryState $deliveryState
    }

    function Copy-ToRelay([string] $Path, [int] $ByteCount) {
        $storedPath = Join-Path $script:Receiver.Directory "session-$(Get-ExpectedSegmentId $Path).ts"
        [System.IO.File]::WriteAllBytes($storedPath, [byte[]] [System.IO.File]::ReadAllBytes($Path)[0..($ByteCount - 1)])
    }

    function Get-StateText { return Get-Content -LiteralPath (Join-Path $script:Settings.StateDirectory 'delivery.json') -Raw }
    function Get-Request { return Get-PusherOperatorRequest -ControlFilePath $script:Settings.ControlFilePath }

    function Get-Sha256From([string] $Path, [long] $Offset) {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([byte[]] $bytes[$Offset..($bytes.Length - 1)]))
    }
}

Describe 'Confirmed pusher recovery' -Tag 'Integration' {

    BeforeEach { Open-Scenario; Initialize-Scenario }

    AfterEach { Close-Scenario }

    Context 'Finish (its end point survives the pusher)' {

        BeforeEach {
            $script:Receiver.Control.IsUnreachable = $true
            Add-RandomBytes -Path $script:RecordingPath -Count 100001
            Start-Scenario
            Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
            Set-Request 'stopped'
            Wait-Until { (Get-Delivery).phase -eq 'finishing' } 'the finishing phase'
            Stop-PusherAbruptly
            Add-RandomBytes -Path $script:RecordingPath -Count 50000
            $script:Receiver.Control.IsUnreachable = $false
        }

        It 'a relaunched pusher sends exactly up to the moment Finish was pressed' {
            Start-Scenario
            Wait-Exit | Should -Be 0

            (Get-Stored).Count | Should -Be 1
            (Get-Stored)[0].Length | Should -Be 100001
            (Get-Stored)[0].IsDone | Should -BeTrue
        }

        It 'Start instead keeps that end, and the rest of the live recording follows as its own segment' {
            Set-Request 'streaming'
            Start-Scenario
            Wait-Until { Add-RandomBytes -Path $script:RecordingPath -Count 1000; (Get-Stored).Count -eq 2 } 'the second segment'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0

            (Get-Stored)[0].Length | Should -Be 100001
            (Get-Stored)[1].Id | Should -BeLike ('*-{0:D14}' -f (100001 - 100001 % 188))
        }
    }

    Context 'The list of recordings was lost' {

        BeforeEach {
            # The VPS already has a later part of this very recording.
            Add-RandomBytes -Path $script:RecordingPath -Count 188000
            $script:LaterId = (Get-ExpectedSegmentId $script:RecordingPath).Substring(0, 25) + '00000000018800'
            $laterPart = [System.IO.File]::ReadAllBytes($script:RecordingPath)[18800..99999]
            [System.IO.File]::WriteAllBytes((Join-Path $script:Receiver.Directory "session-$script:LaterId.ts"), [byte[]] $laterPart)
        }

        It 'continues where the VPS is, without a gap or a replay' {
            Start-Scenario
            Wait-Until { (Get-Stored)[0].Length -gt 81200 } 'sending to resume'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0

            (Get-Stored).Count | Should -Be 1
            (Get-Stored)[0].Id | Should -BeExactly $script:LaterId
            (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256From $script:RecordingPath 18800)
        }

        It 'continues at the live edge, never from byte 0, when the VPS does not name its segment' {
            $script:Receiver.Control.HidesNewestId = $true
            Start-Scenario
            Wait-Until { Add-RandomBytes -Path $script:RecordingPath -Count 1000; Start-Sleep -Milliseconds 100; (Get-Stored).Count -eq 2 } 'a new segment'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0

            [long] (Get-Stored)[1].Id.Substring(25) | Should -BeGreaterOrEqual (188000 - 188)
        }
    }

    Context 'A listed recording that cannot be sent' {

        It 'goes on with the newer recording when <Name>, and keeps the old one listed' -ForEach @(
            @{ Name = 'its folder is gone'; IsLocked = $false }
            @{ Name = 'another program locks it'; IsLocked = $true }
        ) {
            $oldFolder = Join-Path $script:WorkDirectory 'old-drive'
            Add-ListedRecording (Join-Path $oldFolder 'old.ts')
            $lock = if ($IsLocked) { [System.IO.File]::Open((Join-Path $oldFolder 'old.ts'), 'Open', 'Read', 'None') } else { $null }
            if (-not $IsLocked) { Rename-Item -LiteralPath $oldFolder -NewName 'unplugged' }
            try {
                Add-RandomBytes -Path $script:RecordingPath -Count 100001
                Start-Scenario
                Wait-Until { (Get-Stored).Count -eq 1 } 'the new recording'
                Set-Request 'stopped'
                Wait-Exit | Should -Be 0
            } finally {
                if ($lock) { $lock.Dispose() }
            }

            (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
            Get-StateText | Should -Match 'old\.ts'
            Get-PusherLog | Should -Match 'set aside'
        }

        It 'waits, without crashing, while the only recording cannot be read' {
            Add-ListedRecording (Join-Path $script:WorkDirectory 'old-drive/old.ts')
            Rename-Item -LiteralPath (Join-Path $script:WorkDirectory 'old-drive') -NewName 'unplugged'
            Start-Scenario
            Start-Sleep -Seconds 3

            $script:Pusher.AsyncResult.IsCompleted | Should -BeFalse
        }

        It 'does not send one that has not grown for 6 hours, <When>' -ForEach @(
            @{ When = 'before a new recording'; HasNewRecording = $true }
            @{ When = 'nor when it is the only one'; HasNewRecording = $false }
        ) {
            $oldPath = Join-Path $script:Settings.RecordingFolderPath 'old.ts'
            Add-ListedRecording $oldPath
            [System.IO.File]::SetLastWriteTimeUtc($oldPath, [DateTime]::UtcNow.AddHours(-7))
            if ($HasNewRecording) { Add-RandomBytes -Path $script:RecordingPath -Count 100001 }
            Start-Scenario
            if ($HasNewRecording) { Wait-Until { (Get-Stored).Count -eq 1 } 'the new recording' } else { Start-Sleep -Seconds 3 }
            Set-Request 'stopped'
            Wait-Exit | Out-Null

            $oldId = Get-ExpectedSegmentId $oldPath
            $script:Receiver.Control.Commands -match $oldId | Should -BeNullOrEmpty
            Get-StateText | Should -Match $oldId
            Get-PusherLog | Should -Match 'set aside'
        }
    }

    Context 'Second review of dade35a' {

        It 'continues a recording that was set aside when it grows again, without a replay' {
            Add-ListedRecording $script:RecordingPath
            Copy-ToRelay $script:RecordingPath 60000
            Set-ListedConfirmed 60000 $null
            [System.IO.File]::SetCreationTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddHours(-9))
            $stateText = (Get-StateText) -replace '"createdUtcTicks":\d+', "`"createdUtcTicks`":$([System.IO.File]::GetCreationTimeUtc($script:RecordingPath).Ticks)"
            Set-Content -LiteralPath (Join-Path $script:Settings.StateDirectory 'delivery.json') -Value $stateText
            [System.IO.File]::SetLastWriteTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddHours(-7))
            Start-Scenario
            Wait-Until { (Get-PusherLog) -match 'set aside' } 'the old recording to be set aside'

            Wait-Until { Add-RandomBytes -Path $script:RecordingPath -Count 1000; Start-Sleep -Milliseconds 100; (Get-Stored)[0].Length -gt 100001 } 'sending to go on'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0
            (Get-Stored).Count | Should -Be 1
            (Get-Stored)[0].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        }

        It 'finishes a recording that a power cut made shorter than its Finish point, and goes on' {
            Add-ListedRecording $script:RecordingPath
            Set-ListedConfirmed 0 ([long] 150000)
            $secondPath = Join-Path $script:Settings.RecordingFolderPath 'two.ts'
            Add-RandomBytes -Path $secondPath -Count 50000
            Start-Scenario
            Wait-Until { (Get-Stored).Count -eq 2 } 'the newer recording'

            (Get-Stored)[0].IsDone | Should -BeTrue
            (Get-Stored)[0].Length | Should -Be 100001
        }

        It 'sends FINISH for an old recording that was confirmed in full, instead of setting it aside' {
            Add-ListedRecording $script:RecordingPath
            Copy-ToRelay $script:RecordingPath 100001
            Set-ListedConfirmed 100001 $null
            [System.IO.File]::SetLastWriteTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddHours(-7))
            Start-Scenario
            Wait-Until { (Get-Stored)[0].IsDone } 'FINISH'

            Wait-Until { (Get-Unfinished).Count -eq 0 } 'the empty list'
            Get-PusherLog | Should -Not -Match 'set aside'
        }

        It 'counts the give-up time of a Finish across relaunches, but starts anew after a reboot' {
            $script:Settings.FinishMaxDurationSeconds = 20.0
            $script:Receiver.Control.IsUnreachable = $true
            Add-ListedRecording $script:RecordingPath
            Set-Request 'stopped'
            Set-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind FinishPending -EpochSeconds ((Get-MonotonicSeconds) + 5000)
            Start-Scenario
            Wait-Until { (Test-Path -LiteralPath $script:Settings.StatsFilePath) -and (Get-Delivery).phase -eq 'finishing' } 'the finishing phase'
            Start-Sleep -Seconds 10
            $script:Pusher.AsyncResult.IsCompleted | Should -BeFalse -Because 'a later time than now is from before a reboot'
            Stop-PusherAbruptly

            Start-Scenario
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Wait-Exit | Should -Be 3
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 20 -Because 'the 10 s of the first run count; a clock that starts anew takes the full 20 s'
        }

        It 'ignores and removes a Skip to live older than 5 minutes' {
            Add-RandomBytes -Path $script:RecordingPath -Count 100001
            Set-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive -EpochSeconds ((Get-MonotonicSeconds) - 301)
            Start-Scenario
            Wait-Until { (Get-Stored).Count -eq 1 -and (Get-Stored)[0].Length -eq 100001 } 'the whole recording'

            Test-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive | Should -BeFalse
        }

        It 'streams a recording that overwrote a finished one and is already longer' {
            Add-RandomBytes -Path $script:RecordingPath -Count 100000
            Start-Scenario
            Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0

            [System.IO.File]::Create($script:RecordingPath).Dispose()
            Add-RandomBytes -Path $script:RecordingPath -Count 200000
            Set-Request 'streaming'
            Start-Scenario
            Wait-Until { (Get-Stored).Count -eq 2 } 'the new recording'
            Set-Request 'stopped'
            Wait-Exit | Should -Be 0
            (Get-Stored)[1].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
        }
    }

    Context 'Start pressed while the pusher ends something else' {

        It 'Start during an unanswered Stop now resumes sending and is not overwritten' {
            Add-RandomBytes -Path $script:RecordingPath -Count 100001
            Start-Scenario
            Wait-Until { (Get-Stored).Count -eq 1 } 'the upload'
            $script:Receiver.Control.IsUnreachable = $true
            Set-Request 'stopped-now'
            Wait-Until { (Get-PusherLog) -match 'Stop now: not confirmed' } 'the first failed try'
            Set-Request 'streaming'
            Wait-Until { (Get-Delivery).phase -eq 'streaming' } 'the streaming phase' -TimeoutSeconds 5
            $script:Receiver.Control.IsUnreachable = $false
            Add-RandomBytes -Path $script:RecordingPath -Count 50000
            Wait-Until { (Get-Stored)[0].Length -eq 150001 } 'the rest'

            Get-Request | Should -BeExactly 'streaming'
            $script:Pusher.AsyncResult.IsCompleted | Should -BeFalse
        }

        It 'Start pressed while the VPS is just confirming Stop now is not overwritten' {
            Add-RandomBytes -Path $script:RecordingPath -Count 100001
            Start-Scenario
            Wait-Until { (Get-Stored).Count -eq 1 } 'the upload'
            $script:Receiver.Control.HoldCommands = $true
            Set-Request 'stopped-now'
            Wait-Until { $script:Receiver.Control.Commands -like 'STOP *' } 'STOP'
            Set-Request 'streaming'
            Wait-Until { (Get-PusherLog) -match 'Operator request: streaming' } 'the pusher to read Start'
            $script:Receiver.Control.HoldCommands = $false
            Add-RandomBytes -Path $script:RecordingPath -Count 50000

            Wait-Until { (Get-Stored)[0].Length -eq 150001 -and -not (Get-Stored)[0].IsStopped } 'sending to go on'
            Get-Request | Should -BeExactly 'streaming'
        }

        It 'the pusher itself sets the flag to stopped when it is done' {
            $script:Settings.GrowthStallSustainedWindowSeconds = 2
            $script:Settings.ObsLivenessProvider = { $false }
            Set-Request 'streaming'
            Add-RandomBytes -Path $script:RecordingPath -Count 1000
            Start-Scenario
            Wait-RecordingMeasured
            Add-RandomBytes -Path $script:RecordingPath -Count 1000

            Wait-Exit | Should -Be 0
            Get-Request | Should -BeExactly 'stopped'
        }
    }

    It 'streams an OBS restart during the playout after a natural end, without a new Start' {
        $script:Settings.GrowthStallSustainedWindowSeconds = 2
        $script:Settings.ObsLivenessProvider = { $false }
        $script:Receiver.Control.BufferedBytes = 5000
        Set-Request 'streaming'
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        Start-Scenario
        Wait-RecordingMeasured
        Add-RandomBytes -Path $script:RecordingPath -Count 1000
        Wait-Until { (Get-Delivery).phase -eq 'finished' } 'the playout'

        $secondPath = Join-Path $script:Settings.RecordingFolderPath 'two.ts'
        Add-RandomBytes -Path $secondPath -Count 100001
        Wait-Until { (Get-Stored).Count -eq 2 } 'the restarted recording'
        $script:Receiver.Control.BufferedBytes = 0
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0
        (Get-Stored)[1].Sha256 | Should -BeExactly (Get-Sha256 $secondPath)
    }

    It 'Skip to live after Finish continues at the live edge, not at the Finish point' {
        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        Add-RandomBytes -Path $script:RecordingPath -Count 100000
        Set-DeliveryMarker -StateDirectory $script:Settings.StateDirectory -Kind SkipToLive
        Set-Request 'streaming'
        Start-Scenario
        Wait-Until { (Get-Stored).Count -eq 2 } 'the live segment'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        (Get-Stored).Count | Should -Be 2
        (Get-Stored)[1].Id | Should -BeLike ('*-{0:D14}' -f (200000 - 200000 % 188))
    }

    It 'streams a recording that <Name> a finished one' -ForEach @(
        @{ Name = 'overwrote (same name and creation time)'; CreatedAgoMinutes = $null }
        @{ Name = 'replaced (same name, later creation time)'; CreatedAgoMinutes = 1 }
    ) {
        Add-RandomBytes -Path $script:RecordingPath -Count 300000
        [System.IO.File]::SetCreationTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddMinutes(-5))
        Start-Scenario
        Wait-Until { (Get-Unfinished).Count -eq 1 } 'the recording to be picked up'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        [System.IO.File]::Create($script:RecordingPath).Dispose()
        if ($CreatedAgoMinutes) { [System.IO.File]::SetCreationTimeUtc($script:RecordingPath, [DateTime]::UtcNow.AddMinutes(-$CreatedAgoMinutes)) }
        Set-Request 'streaming'
        Start-Scenario
        Wait-Until { Add-RandomBytes -Path $script:RecordingPath -Count 1000; Start-Sleep -Milliseconds 200; (Get-Stored).Count -eq 2 } 'the new recording'
        Set-Request 'stopped'
        Wait-Exit | Should -Be 0

        (Get-Stored)[1].Id | Should -BeLike '*-00000000000000'
        (Get-Stored)[1].Sha256 | Should -BeExactly (Get-Sha256 $script:RecordingPath)
    }
}
