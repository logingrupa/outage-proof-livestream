# ConfirmedDelivery.Tests.ps1
# Unit tests for lib/ConfirmedDelivery.psm1, the only owner of the confirmed-delivery socket.
# The test itself plays the VPS on a loopback listener and types every answer by hand, so
# split lines and forged ACKs are exact. No ffmpeg, no ssh, no fixed port.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'DeliveryTestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/ConfirmedDelivery.psm1') -Force
    $script:SegmentId = '20261227-100000-0123abcd-00000000000000'

    function Send-RelayText([string] $Text) {
        $script:RelaySocket.Send([System.Text.Encoding]::ASCII.GetBytes($Text)) | Out-Null
    }

    function Receive-RelayText {
        Wait-Until { $script:RelaySocket.Available -gt 0 } 'bytes at the relay'
        $buffer = [byte[]]::new(65536)
        return [System.Text.Encoding]::ASCII.GetString($buffer, 0, $script:RelaySocket.Receive($buffer))
    }

    function Wait-SessionUntil([scriptblock] $Condition, [string] $What) {
        Wait-Until { Update-DeliveryConfirmation -Session $script:Session | Out-Null; & $Condition } $What
    }

    function Open-ReadySession([long] $Offset = 0) {
        Wait-SessionUntil { $script:Listener.Pending() } 'the connection'
        $script:RelaySocket = $script:Listener.AcceptSocket()
        Wait-SessionUntil { $script:RelaySocket.Available -gt 0 } 'HELLO'
        Receive-RelayText | Should -BeExactly "HELLO 1 $script:SegmentId`n"
        Send-RelayText "OFFSET $Offset`n"
        Wait-SessionUntil { Test-DeliverySessionReady -Session $script:Session } 'OFFSET'
    }
}

Describe 'ConfirmedDelivery' -Tag 'Quick' {

    BeforeEach {
        $script:Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $script:Listener.Start()
        $script:Port = $script:Listener.LocalEndpoint.Port
        $script:RelaySocket = $null
        $script:Session = Connect-DeliverySession -HostName '127.0.0.1' -Port $script:Port -SegmentId $script:SegmentId -SilenceTimeoutSeconds 1.0
    }

    AfterEach {
        Close-DeliverySession -Session $script:Session
        if ($script:RelaySocket) { $script:RelaySocket.Dispose() }
        $script:Listener.Stop()
    }

    It 'resumes at the OFFSET the relay answers, and confirms only what an ACK names' {
        Open-ReadySession -Offset 1000
        $script:Session.SentBytes | Should -Be 1000

        Send-DeliveryChunk -Session $script:Session -Bytes ([byte[]]::new(500))
        $script:Session.SentBytes | Should -Be 1500
        $script:Session.ConfirmedBytes | Should -Be 1000

        Send-RelayText "ACK 1500 main=7:sending es=9:down`n"
        Wait-SessionUntil { $script:Session.ConfirmedBytes -eq 1500 } 'the ACK'
        @($script:Session.Channels.Keys) | Should -Be @('main', 'es')
        $script:Session.Channels.main.bufferedBytes | Should -Be 7
        $script:Session.Channels.main.state | Should -Be 'sending'
        $script:Session.Channels.es.bufferedBytes | Should -Be 9
        $script:Session.Channels.es.state | Should -Be 'down'
        $script:Session.LastAcknowledgementEpochSeconds | Should -Not -BeNullOrEmpty
    }

    It 'understands an ACK split across reads and two ACKs in one read' {
        Open-ReadySession
        Send-DeliveryChunk -Session $script:Session -Bytes ([byte[]]::new(300))

        foreach ($part in @('AC', 'K 10', '0 main=0:waiting es=0:wait')) {
            Send-RelayText $part
            Start-Sleep -Milliseconds 30
            Update-DeliveryConfirmation -Session $script:Session | Should -BeTrue
            $script:Session.ConfirmedBytes | Should -Be 0 -Because 'a line counts only when it is whole'
        }
        Send-RelayText "ing`nACK 200 main=0:waiting`nACK 300 main=0:waiting es=0:waiting`n"

        Wait-SessionUntil { $script:Session.ConfirmedBytes -eq 300 } 'the last ACK'
    }

    It 'fails the session on <Name>' -ForEach @(
        @{ Name = 'an ACK beyond the bytes sent'; Answer = "ACK 1501 main=0:waiting`n" }
        @{ Name = 'an ACK that goes backwards'; Answer = "ACK 999 main=0:waiting`n" }
        @{ Name = 'an unknown channel state'; Answer = "ACK 1000 main=0:playing`n" }
        @{ Name = 'an ACK without channels'; Answer = "ACK 1000`n" }
        @{ Name = 'five channels'; Answer = "ACK 1000 a=0:down b=0:down c=0:down d=0:down e=0:down`n" }
        @{ Name = 'the same channel twice'; Answer = "ACK 1000 main=0:down main=1:down`n" }
        @{ Name = 'a channel name in capitals'; Answer = "ACK 1000 Main=0:down`n" }
        @{ Name = 'a second OFFSET'; Answer = "OFFSET 1000`n" }
        @{ Name = 'an endless line'; Answer = 'x' * 300 }
    ) {
        Open-ReadySession -Offset 1000
        Send-DeliveryChunk -Session $script:Session -Bytes ([byte[]]::new(500))

        Send-RelayText $Answer

        Wait-Until { -not (Update-DeliveryConfirmation -Session $script:Session) } 'the failure'
        $script:Session.ConfirmedBytes | Should -Be 1000
        Test-DeliverySessionReady -Session $script:Session | Should -BeFalse
    }

    It 'accepts the longest possible ACK: four channels, long names, huge buffers' {
        Open-ReadySession -Offset 1000
        $names = 1..4 | ForEach-Object { "channel00$_$_$_" }
        Send-RelayText "ACK 1000 $(@($names | ForEach-Object { "$_=$('9' * 18):waiting" }) -join ' ')`n"

        Wait-SessionUntil { $null -ne $script:Session.Channels } 'the ACK'
        @($script:Session.Channels.Keys) | Should -Be $names
        $script:Session.Channels[$names[3]].bufferedBytes | Should -Be 999999999999999999
    }

    It 'keeps the relay''s reason when ERROR is followed by a close' {
        Wait-SessionUntil { $script:Listener.Pending() } 'the connection'
        $script:RelaySocket = $script:Listener.AcceptSocket()
        Wait-SessionUntil { $script:RelaySocket.Available -gt 0 } 'HELLO'
        Receive-RelayText | Out-Null
        Send-RelayText "ERROR superseded`n"
        $script:RelaySocket.Shutdown('Both')

        Wait-Until { -not (Update-DeliveryConfirmation -Session $script:Session) } 'the failure'
        $script:Session.RelayError | Should -BeExactly 'superseded'
    }

    It 'fails after the silence limit when the relay accepts and then says nothing' {
        Start-Sleep -Milliseconds 300
        Update-DeliveryConfirmation -Session $script:Session | Should -BeTrue

        Start-Sleep -Milliseconds 900
        Update-DeliveryConfirmation -Session $script:Session | Should -BeFalse
        $script:Session.Connection.FaultReason | Should -Match 'no answer'
    }

    It 'fails when nothing listens on the port' {
        $script:Listener.Stop()
        $refusedSession = Connect-DeliverySession -HostName '127.0.0.1' -Port $script:Port -SegmentId $script:SegmentId
        try {
            Wait-Until { -not (Update-DeliveryConfirmation -Session $refusedSession) } 'the failure'
        } finally {
            Close-DeliverySession -Session $refusedSession
        }
    }

    It 'does not block when the peer stops reading' {
        Open-ReadySession
        $chunk = [byte[]]::new(1MB)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        for ($index = 0; $index -lt 20 -and (Test-DeliverySessionReady -Session $script:Session); $index++) {
            Send-DeliveryChunk -Session $script:Session -Bytes $chunk -TimeoutMilliseconds 100
        }

        Test-DeliverySessionReady -Session $script:Session | Should -BeFalse -Because 'the last send is still waiting for the peer'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}

Describe 'ConfirmedDelivery commands' -Tag 'Quick' {

    BeforeEach {
        $script:Receiver = Start-FakeDeliveryReceiver -Directory (Join-Path $TestDrive ([Guid]::NewGuid()))
        $script:Target = @{ HostName = '127.0.0.1'; Port = $script:Receiver.Port; SegmentId = $script:SegmentId }
        [System.IO.File]::WriteAllBytes((Join-Path $script:Receiver.Directory "session-$script:SegmentId.ts"), [byte[]]::new(400))
    }

    AfterEach { Stop-FakeDeliveryReceiver -Receiver $script:Receiver }

    BeforeAll {
        function Wait-Answer($Command) {
            Wait-Until { $null -ne ($script:Answer = Receive-DeliveryAnswer -Command $Command) } 'an answer'
            return $script:Answer.Outcome
        }
    }

    It 'FINISH is OK only at the exact durable length' {
        Wait-Answer (Start-DeliveryFinish @script:Target -LengthBytes 401) | Should -Be 'ERROR'
        (Get-StoredSegments -Receiver $script:Receiver).IsDone | Should -BeFalse

        Wait-Answer (Start-DeliveryFinish @script:Target -LengthBytes 400) | Should -Be 'OK'
        (Get-StoredSegments -Receiver $script:Receiver).IsDone | Should -BeTrue
    }

    It 'STOP marks the segment, also when the answer arrives byte by byte' {
        $script:Receiver.Control.SplitAnswers = $true

        Wait-Answer (Start-DeliveryStop @script:Target) | Should -Be 'OK'

        (Get-StoredSegments -Receiver $script:Receiver).IsStopped | Should -BeTrue
        $script:Receiver.Control.Commands[-1] | Should -BeExactly "STOP 1 $script:SegmentId"
    }

    It 'a silent relay is Unreachable after the timeout, not an answer' {
        $script:Receiver.Control.IsSilent = $true

        Wait-Answer (Start-DeliveryStop @script:Target -TimeoutSeconds 0.5) | Should -Be 'Unreachable'
    }
}
