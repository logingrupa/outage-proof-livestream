# ConfirmedPusherScenario.ps1
# Dot-sourced by the BeforeAll of the confirmed-pusher integration tests: one scenario is a
# work directory, a fake VPS receiver and a pusher on a background thread. The functions
# work on the test file's own $script: variables.

function Initialize-Scenario([hashtable] $Overrides = @{}) {
    $script:Settings = New-ConfirmedPusherTestSettings -WorkDirectory $script:WorkDirectory -RelayPort $script:Receiver.Port -Overrides $Overrides
    $script:RecordingPath = Join-Path $script:Settings.RecordingFolderPath 'one.ts'
}

function Start-Scenario { $script:Pusher = Start-ConfirmedPusherInBackground -Settings $script:Settings }

function Stop-PusherAbruptly {
    $script:Pusher.PowerShell.Stop()
    $script:Pusher.PowerShell.Dispose()
    $script:Pusher = $null
}

function Wait-Exit {
    $exitCode = Wait-ConfirmedPusherExit -Pusher $script:Pusher
    $script:Pusher = $null
    return $exitCode
}

function Set-Request([string] $DesiredState) {
    Set-PusherDesiredState -ControlFilePath $script:Settings.ControlFilePath -DesiredState $DesiredState
}

function Get-Stored { return , @(Get-StoredSegments -Receiver $script:Receiver) }
function Get-StoredByteCount { return [long] ((Get-Stored) | Measure-Object -Property Length -Sum).Sum }
function Get-Sha256([string] $Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Get-Unfinished { return , (Read-DeliveryState -StateDirectory $script:Settings.StateDirectory).Segments.ToArray() }
function Get-ExpectedSegmentId([string] $Path) {
    return (Add-DeliverySegment -DeliveryState (Read-DeliveryState -StateDirectory (Join-Path $script:WorkDirectory 'no-state')) -RecordingFilePath $Path).segmentId
}
function Get-PusherLog { return [string] (Get-Content -LiteralPath (Join-Path $script:Settings.StateDirectory 'logs/pusher.log') -Raw -ErrorAction SilentlyContinue) }
function Get-Delivery { return (Get-Content -LiteralPath $script:Settings.StatsFilePath -Raw | ConvertFrom-Json).delivery }

function Wait-RecordingMeasured {
    # The recording is on the list a moment before the pusher measures its length, and only
    # growth after that counts as growth. The stats are published after the measurement.
    Wait-Until { (Test-Path -LiteralPath $script:Settings.StatsFilePath) -and (Get-Delivery).recordedBytes -gt 0 } 'the recording to be measured'
}

function Open-Scenario {
    $script:WorkDirectory = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N').Substring(0, 8))
    Set-LogDirectory (Join-Path $script:WorkDirectory 'test-logs')
    $script:Receiver = Start-FakeDeliveryReceiver -Directory (Join-Path $script:WorkDirectory 'vps')
    $script:Pusher = $null
}

function Close-Scenario {
    if ($script:Pusher) { Stop-PusherAbruptly }
    Stop-FakeDeliveryReceiver -Receiver $script:Receiver
    $script:Receiver.Control.Errors | Should -BeNullOrEmpty
}
