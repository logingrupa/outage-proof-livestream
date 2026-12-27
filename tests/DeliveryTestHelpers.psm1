# DeliveryTestHelpers.psm1
# Fixtures for RELAY_PROTOCOL=confirmed: a stand-in VPS receiver with switchable faults, the
# real smooth-receiver.py as a process, a TCP proxy in place of the ssh tunnel, and the
# confirmed pusher on a background thread. Loopback and free ports only.
#
# Exports: every function in this file, and Get-FreeRelayPort. A port from the range Windows
# hands out by itself will not do for a receiver that is stopped and started again: any
# outgoing connection, even the proxy's own attempt to reach it, can take the port meanwhile.

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'RelayReceiverHelpers.psm1')

$script:FakeDeliveryReceiverLoop = {
    param($Listener, $Directory, $Control)

    $ErrorActionPreference = 'Stop'
    $clients = [System.Collections.Generic.List[object]]::new()
    $nextAcknowledgement = [DateTime]::UtcNow
    $receiveBuffer = [byte[]]::new(262144)

    function Get-StoredPath([string] $SegmentId, [string] $Extension) { Join-Path $Directory "session-$SegmentId.$Extension" }

    function Get-StoredLength([string] $SegmentId) {
        $file = [System.IO.FileInfo]::new((Get-StoredPath $SegmentId 'ts'))
        if ($file.Exists) { return $file.Length }
        return [long] 0
    }

    function Remove-Client($Client) {
        $Client.Socket.Dispose()
        $clients.Remove($Client) | Out-Null
    }

    function Send-Answer($Client, [string] $Line) {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("$Line`n")
        if (-not $Control.SplitAnswers) {
            $Client.Socket.Send($bytes) | Out-Null
            return
        }
        foreach ($byte in $bytes) {
            $Client.Socket.Send([byte[]] @($byte)) | Out-Null
            Start-Sleep -Milliseconds 1
        }
    }

    function Start-Upload($Client, [string] $SegmentId) {
        $newestId = Get-ChildItem -LiteralPath $Directory -Filter 'session-*.ts' | Sort-Object Name | Select-Object -Last 1 |
            ForEach-Object { $_.BaseName.Substring('session-'.Length) }
        if ($newestId -and [string]::CompareOrdinal($SegmentId, $newestId) -lt 0) {
            Send-Answer $Client $(if ($Control.HidesNewestId) { 'ERROR superseded' } else { "ERROR superseded $newestId" })
            Remove-Client $Client
            return
        }
        foreach ($olderUpload in @($clients | Where-Object { $_.SegmentId })) {
            $Control.Commands.Add("TAKEOVER $($olderUpload.SegmentId)") | Out-Null
            Remove-Client $olderUpload
        }
        $storedPath = Get-StoredPath $SegmentId 'ts'
        if (-not (Test-Path -LiteralPath $storedPath)) { [System.IO.File]::WriteAllBytes($storedPath, [byte[]] @()) }
        Remove-Item -LiteralPath (Get-StoredPath $SegmentId 'stopped') -ErrorAction SilentlyContinue
        $Client.SegmentId = $SegmentId
        Send-Answer $Client "OFFSET $(Get-StoredLength $SegmentId)"
    }

    function Complete-Command($Client, [string[]] $Words) {
        $segmentId = $Words[2]
        $hasFile = Test-Path -LiteralPath (Get-StoredPath $segmentId 'ts')
        $isAccepted = $hasFile -and ($Words[0] -eq 'STOP' -or (Get-StoredLength $segmentId) -eq [long] $Words[3])
        if ($isAccepted) {
            $markerExtension = if ($Words[0] -eq 'STOP') { 'stopped' } else { 'done' }
            [System.IO.File]::WriteAllText((Get-StoredPath $segmentId $markerExtension), '')
        }
        Send-Answer $Client $(if ($isAccepted) { 'OK' } else { 'ERROR refused' })
        Remove-Client $Client
    }

    function Read-FirstLine($Client) {
        # Only the first line has to be separated from data, and data follows only after OFFSET.
        $count = $Client.Socket.Receive($receiveBuffer)
        $Client.Text += [System.Text.Encoding]::ASCII.GetString($receiveBuffer, 0, $count)
        if (-not $Client.Text.EndsWith("`n")) { return }
        $line = $Client.Text.TrimEnd("`n")
        $Control.Commands.Add($line) | Out-Null
        $words = $line.Split(' ')
        if ($words[0] -eq 'HELLO') { Start-Upload $Client $words[2]; return }
        $Client.CommandWords = $words
    }

    function Save-UploadData($Client) {
        $count = $Client.Socket.Receive($receiveBuffer)
        $storedLength = Get-StoredLength $Client.SegmentId
        if ($Control.LoseDataFromByte -ge 0 -and ($storedLength + $count) -gt $Control.LoseDataFromByte) {
            # The bytes left the PC and never arrived, like ssh's buffer when the link dies.
            $Control.LoseDataFromByte = -1
            $Control.LostByteCount += $count
            Remove-Client $Client
            return
        }
        $file = [System.IO.File]::Open((Get-StoredPath $Client.SegmentId 'ts'), 'Append', 'Write', 'ReadWrite')
        try { $file.Write($receiveBuffer, 0, $count) } finally { $file.Dispose() }
    }

    function Invoke-ClientTurn($Client, [bool] $IsAcknowledgementDue) {
        $isReadable = $Client.Socket.Poll(0, 'SelectRead')
        if ($isReadable -and $Client.Socket.Available -eq 0) { Remove-Client $Client; return }
        if ($isReadable -and $Client.SegmentId) { Save-UploadData $Client }
        if ($isReadable -and -not $Client.SegmentId) { Read-FirstLine $Client }
        if ($Client.CommandWords -and -not $Control.HoldCommands) { Complete-Command $Client $Client.CommandWords; return }
        if (-not $IsAcknowledgementDue -or -not $Client.SegmentId -or -not $clients.Contains($Client)) { return }
        Send-Answer $Client "ACK $(Get-StoredLength $Client.SegmentId) $(@($Control.ChannelNames | ForEach-Object { "$_=$($Control.BufferedBytes):sending" }) -join ' ')"
    }

    while (-not $Control.IsStopRequested) {
        while ($Listener.Pending()) {
            $clients.Add([pscustomobject]@{ Socket = $Listener.AcceptSocket(); Text = ''; SegmentId = ''; CommandWords = $null })
        }
        if ($Control.IsUnreachable) {
            foreach ($client in @($clients)) { Remove-Client $client }
        }
        $isAcknowledgementDue = [DateTime]::UtcNow -ge $nextAcknowledgement
        if ($isAcknowledgementDue) { $nextAcknowledgement = [DateTime]::UtcNow.AddMilliseconds($Control.AcknowledgementMilliseconds) }

        $answeredClients = if ($Control.IsSilent) { @() } else { @($clients) }
        foreach ($client in $answeredClients) {
            try {
                Invoke-ClientTurn $client $isAcknowledgementDue
            } catch [System.Net.Sockets.SocketException], [System.ObjectDisposedException] {
                Remove-Client $client
            } catch {
                $Control.Errors.Add($_.ToString()) | Out-Null
                Remove-Client $client
            }
        }
        Start-Sleep -Milliseconds 2
    }
    foreach ($client in @($clients)) { Remove-Client $client }
}

function Start-FakeDeliveryReceiver {
    <#
    .SYNOPSIS
    Stands in for the VPS receiver of docs/confirmed-delivery-plan.md on a free loopback
    port, inside this process. Stores session-<segmentId>.ts/.done/.stopped in Directory,
    so a receiver started again on the same Directory remembers what it had.

    .OUTPUTS
    PSCustomObject: Port, Directory, and Control, a synchronized hashtable a test changes
    while it runs:
      IsUnreachable      every connection is dropped (network outage)
      IsSilent           connections are accepted but nothing is read or answered
      HoldCommands       FINISH and STOP are answered only once this is $false again
      HidesNewestId      a refused HELLO is not told which newer segment the VPS has
      BufferedBytes      what every ACK reports as not yet played, for every channel
      ChannelNames       the channels every ACK reports, one to four
      SplitAnswers       answers arrive one byte at a time
      LoseDataFromByte   data that would pass this stored size is lost once, with the
                         connection (-1 = off); LostByteCount counts it
      Commands           every first line received, plus 'TAKEOVER <id>'
      Errors             unexpected faults of the stand-in itself; assert it is empty
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [int] $Port = 0,
        [int] $AcknowledgementMilliseconds = 100
    )

    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
    $control = [hashtable]::Synchronized(@{
            IsStopRequested             = $false
            IsUnreachable               = $false
            IsSilent                    = $false
            HoldCommands                = $false
            HidesNewestId               = $false
            BufferedBytes               = [long] 0
            ChannelNames                = @('main', 'second')
            SplitAnswers                = $false
            LoseDataFromByte            = [long] -1
            LostByteCount               = [long] 0
            AcknowledgementMilliseconds = $AcknowledgementMilliseconds
            Commands                    = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
            Errors                      = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
        })
    $powerShell = [powershell]::Create()
    $powerShell.AddScript($script:FakeDeliveryReceiverLoop.ToString()).AddArgument($listener).AddArgument($Directory).AddArgument($control) | Out-Null
    return [pscustomobject]@{
        Port        = $listener.LocalEndpoint.Port
        Directory   = $Directory
        Control     = $control
        Listener    = $listener
        PowerShell  = $powerShell
        AsyncResult = $powerShell.BeginInvoke()
    }
}

function Stop-FakeDeliveryReceiver {
    [CmdletBinding()]
    param([AllowNull()] $Receiver)

    if ($null -eq $Receiver) { return }
    $Receiver.Control.IsStopRequested = $true
    $Receiver.AsyncResult.AsyncWaitHandle.WaitOne(5000) | Out-Null
    $Receiver.PowerShell.Dispose()
    $Receiver.Listener.Stop()
}

function New-ConfirmedPusherTestSettings {
    <#
    .SYNOPSIS
    Settings for Start-ConfirmedPusher with short time limits. Everything lives in
    WorkDirectory (recordings/, state/), never in the repository's own state.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $WorkDirectory,
        [Parameter(Mandatory)] [int] $RelayPort,
        [hashtable] $Overrides = @{}
    )

    $recordingFolderPath = Join-Path $WorkDirectory 'recordings'
    $stateDirectory = Join-Path $WorkDirectory 'state'
    New-Item -ItemType Directory -Path $recordingFolderPath, $stateDirectory -Force | Out-Null
    $settings = [pscustomobject]@{
        RecordingFolderPath               = $recordingFolderPath
        RecordingFilenameGlob             = '*.ts'
        RelayHost                         = '127.0.0.1'
        RelayPort                         = $RelayPort
        StateDirectory                    = $stateDirectory
        StatsFilePath                     = Join-Path $stateDirectory 'stats.json'
        ControlFilePath                   = Join-Path $stateDirectory 'control.json'
        EnvPath                           = Join-Path $WorkDirectory 'no-such.env'
        ChunkSizeBytes                    = 65424
        PollIntervalMilliseconds          = 50
        TargetLowSeconds                  = 0.0
        TargetHighSeconds                 = 0.1
        CatchUpMultiplier                 = 1.5
        SendCeilingBytesPerSecond         = [long] 20000000
        ColdStartCeilingBytesPerSecond    = [long] 20000000
        GrowthRateSmoothingSeconds        = 1.0
        BackoffBaseMilliseconds           = 50
        BackoffCeilingMilliseconds        = 200
        SilenceTimeoutSeconds             = 2.0
        SessionResumeStaleAfterSeconds    = 1800.0
        RecordingStartStaleAfterSeconds   = 300.0
        GrowthStallSustainedWindowSeconds = 30
        GrowthStallDegradedWindowSeconds  = 90
        FinishMaxDurationSeconds          = 20.0
        StopNowMaxDurationSeconds         = 10.0
        PlayoutSilenceSeconds             = 10.0
        ObsLivenessProvider               = { $true }
    }
    foreach ($settingName in $Overrides.Keys) { $settings.$settingName = $Overrides[$settingName] }
    return $settings
}

function Start-ConfirmedPusherInBackground {
    <#
    .SYNOPSIS
    Runs Start-ConfirmedPusher on its own thread so a test can change the world around it.
    Wait-ConfirmedPusherExit returns its exit code.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [pscustomobject] $Settings)

    $powerShell = [powershell]::Create()
    $powerShell.AddScript({
            param($LibraryPath, $Settings, $LogDirectory, $LivenessText)
            Import-Module (Join-Path $LibraryPath 'Logging.psm1')
            Set-LogDirectory -Path $LogDirectory
            Import-Module (Join-Path $LibraryPath 'ConfirmedPusher.psm1')
            # A scriptblock belongs to the runspace that created it, so rebuild it here.
            $Settings.ObsLivenessProvider = [scriptblock]::Create($LivenessText)
            Start-ConfirmedPusher -Settings $Settings
        }.ToString()).AddArgument((Join-Path $PSScriptRoot '../lib')).AddArgument($Settings).
        AddArgument((Join-Path $Settings.StateDirectory 'logs')).AddArgument($Settings.ObsLivenessProvider.ToString()) | Out-Null
    return [pscustomobject]@{ PowerShell = $powerShell; AsyncResult = $powerShell.BeginInvoke() }
}

function Wait-ConfirmedPusherExit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Pusher,
        [int] $TimeoutSeconds = 30
    )

    try {
        if (-not $Pusher.AsyncResult.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000)) {
            $Pusher.PowerShell.Stop()
            throw "The confirmed pusher did not exit within $TimeoutSeconds s"
        }
        return $Pusher.PowerShell.EndInvoke($Pusher.AsyncResult) | Select-Object -Last 1
    } finally {
        $Pusher.PowerShell.Dispose()
    }
}

function Start-RealDeliveryReceiver {
    <#
    .SYNOPSIS
    Runs the real tools/smooth-relay/smooth-receiver.py as its own process. Restarting it
    with the same Directory and Port is a receiver crash and recovery. Only its directory
    fsync is replaced, because Windows cannot open a directory.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [int] $Port
    )

    $offsetDirectory = Join-Path $Directory 'offsets'
    $stateDirectory = Join-Path $Directory 'states'
    New-Item -ItemType Directory -Path $offsetDirectory, $stateDirectory -Force | Out-Null
    $launcher = "import importlib.util, sys; spec = importlib.util.spec_from_file_location('receiver', sys.argv[1]); " +
        "module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module); module.sync_directory = lambda directory: None; module.main()"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new((Get-Command -Name 'python' -CommandType Application | Select-Object -First 1).Source)
    foreach ($argument in @('-B', '-c', $launcher, (Resolve-Path (Join-Path $PSScriptRoot '../tools/smooth-relay/smooth-receiver.py')).Path)) { $startInfo.ArgumentList.Add($argument) }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.Environment['INGEST_TCP_LISTEN_HOST'] = '127.0.0.1'
    $startInfo.Environment['INGEST_TCP_LISTEN_PORT'] = "$Port"
    $startInfo.Environment['INGEST_SESSION_DIR'] = $Directory
    $startInfo.Environment['READER_OFFSET_DIR'] = $offsetDirectory
    $startInfo.Environment['READER_STATE_DIR'] = $stateDirectory
    $startInfo.Environment['YOUTUBE_CHANNELS'] = 'main second'
    $process = [System.Diagnostics.Process]::Start($startInfo)
    Wait-Until {
        if ($process.HasExited) { throw "smooth-receiver.py exited with $($process.ExitCode)" }
        $probe = [System.Net.Sockets.TcpClient]::new()
        try { $probe.Connect('127.0.0.1', $Port); $true } catch { $false } finally { $probe.Dispose() }
    } 'smooth-receiver.py to listen'
    return [pscustomobject]@{ Port = $Port; Directory = $Directory; OffsetDirectory = $offsetDirectory; Process = $process }
}

function Stop-RealDeliveryReceiver {
    <#
    .SYNOPSIS
    Kills the receiver without any warning, like kill -9.
    #>
    [CmdletBinding()]
    param([AllowNull()] $Receiver)

    if ($null -eq $Receiver) { return }
    if (-not $Receiver.Process.HasExited) { $Receiver.Process.Kill() }
    $Receiver.Process.WaitForExit()
}

$script:TcpProxyLoop = {
    param($Listener, $TargetPort, $Control)

    $pairs = [System.Collections.Generic.List[object]]::new()
    $buffer = [byte[]]::new(65536)

    function Close-Pair($Pair) {
        $Pair.Client.Dispose()
        $Pair.Target.Dispose()
        $pairs.Remove($Pair) | Out-Null
    }

    function Open-Pair($Client) {
        $target = [System.Net.Sockets.Socket]::new('InterNetwork', 'Stream', 'Tcp')
        try {
            if ($Control.IsCut) { throw 'the line is cut' }
            $target.Connect('127.0.0.1', $TargetPort)
            $target.SendTimeout = 5000
            $pairs.Add([pscustomobject]@{ Client = $Client; Target = $target })
        } catch {
            # Nothing behind the proxy, or a cut line: the client sees a dropped connection.
            $Client.Dispose()
            $target.Dispose()
        }
    }

    function Copy-Available($Source, $Destination) {
        if (-not $Source.Poll(0, 'SelectRead')) { return $true }
        $count = $Source.Receive($buffer)
        if ($count -eq 0) { return $false }
        $Destination.Send($buffer, 0, $count, 'None') | Out-Null
        $Control.CopiedByteCount += $count
        return $true
    }

    while (-not $Control.IsStopRequested) {
        if ($Control.IsCut) { foreach ($pair in @($pairs)) { Close-Pair $pair } }
        while ($Listener.Pending()) { Open-Pair $Listener.AcceptSocket() }
        foreach ($pair in @($pairs)) {
            $isAlive = try { (Copy-Available $pair.Client $pair.Target) -and (Copy-Available $pair.Target $pair.Client) } catch { $false } # a broken socket is a closed one
            if (-not $isAlive) { Close-Pair $pair }
        }
        Start-Sleep -Milliseconds 1
    }
    foreach ($pair in @($pairs)) { Close-Pair $pair }
}

function Start-TcpProxy {
    <#
    .SYNOPSIS
    A loopback TCP proxy in front of TargetPort, standing in for the ssh tunnel. While
    Control.IsCut is $true every connection is dropped, together with the bytes in it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [int] $TargetPort)

    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $control = [hashtable]::Synchronized(@{ IsStopRequested = $false; IsCut = $false; CopiedByteCount = [long] 0 })
    $powerShell = [powershell]::Create()
    $powerShell.AddScript($script:TcpProxyLoop.ToString()).AddArgument($listener).AddArgument($TargetPort).AddArgument($control) | Out-Null
    return [pscustomobject]@{ Port = $listener.LocalEndpoint.Port; Control = $control; Listener = $listener; PowerShell = $powerShell; AsyncResult = $powerShell.BeginInvoke() }
}

function Stop-TcpProxy {
    [CmdletBinding()]
    param([AllowNull()] $Proxy)

    # Same shape as the fake receiver, so the same shutdown applies.
    Stop-FakeDeliveryReceiver -Receiver $Proxy
}

function Add-RandomBytes {
    <#
    .SYNOPSIS
    Appends Count random bytes to Path the way OBS does: the file stays readable by others.
    Random content makes any skipped or repeated byte change the SHA-256.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [int] $Count
    )

    $bytes = [byte[]]::new($Count)
    [System.Random]::Shared.NextBytes($bytes)
    $file = [System.IO.File]::Open($Path, 'Append', 'Write', 'ReadWrite')
    try { $file.Write($bytes, 0, $Count) } finally { $file.Dispose() }
}

function Wait-Until {
    <#
    .SYNOPSIS
    Waits for Condition to return true; throws naming What after the timeout.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [scriptblock] $Condition,
        [Parameter(Mandatory)] [string] $What,
        [int] $TimeoutSeconds = 20
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 25
    }
    throw "Timed out after $TimeoutSeconds s waiting for: $What"
}

function Get-StoredSegments {
    <#
    .SYNOPSIS
    What a fake receiver has stored, oldest first: Id, Length, Sha256, IsDone, IsStopped.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Receiver)

    foreach ($file in (Get-ChildItem -LiteralPath $Receiver.Directory -Filter 'session-*.ts' | Sort-Object Name)) {
        $pathWithoutExtension = Join-Path $Receiver.Directory $file.BaseName
        # Get-FileHash would lock the receiver out of its own file.
        $stream = [System.IO.File]::Open($file.FullName, 'Open', 'Read', 'ReadWrite')
        try { $sha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($stream)) } finally { $stream.Dispose() }
        [pscustomobject]@{
            Id        = $file.BaseName.Substring('session-'.Length)
            Length    = $file.Length
            Sha256    = $sha256
            IsDone    = Test-Path -LiteralPath "$pathWithoutExtension.done"
            IsStopped = Test-Path -LiteralPath "$pathWithoutExtension.stopped"
        }
    }
}

Export-ModuleMember -Function Start-FakeDeliveryReceiver, Stop-FakeDeliveryReceiver, New-ConfirmedPusherTestSettings, Start-ConfirmedPusherInBackground, Wait-ConfirmedPusherExit, Start-RealDeliveryReceiver, Stop-RealDeliveryReceiver, Get-FreeRelayPort, Start-TcpProxy, Stop-TcpProxy, Add-RandomBytes, Wait-Until, Get-StoredSegments
