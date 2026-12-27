# RelayReceiverHelpers.psm1
# The local ffmpeg receiver that stands in for the relay, over SRT or TCP, on a port that is
# verified free. TestHelpers.psm1 re-exports everything the tests need from here.
#
# Which one a test needs: when the sender closes an SRT session, ffmpeg's SRT receiver throws
# away what it has not read yet. Measured with two plain ffmpeg processes and no pusher, a
# 150 KB burst: 59 of 60 runs lost up to 110 KB at the end although the sender exited 0; over
# TCP 60 of 60 were complete. So a test about the END of a session uses Start-TcpListener.
#
# Exports: Get-FreeRelayPort, Start-SrtListener, Start-TcpListener, Stop-SrtListener,
#          Wait-ReceiverEnd

Set-StrictMode -Version Latest

function Test-PortInUse {
    param(
        [Parameter(Mandatory)] [ValidateSet('udp', 'tcp')] [string] $Protocol,
        [Parameter(Mandatory)] [int] $Port
    )

    $network = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
    $listeners = if ($Protocol -eq 'udp') { $network.GetActiveUdpListeners() } else { $network.GetActiveTcpListeners() }
    return $listeners.Port -contains $Port
}

function Get-FreeRelayPort {
    <#
    .SYNOPSIS
    A port nothing listens on, over UDP (SRT) or TCP, below the range Windows hands out by
    itself.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param()

    do {
        $port = Get-Random -Minimum 20000 -Maximum 40000
    } while ((Test-PortInUse -Protocol 'udp' -Port $port) -or (Test-PortInUse -Protocol 'tcp' -Port $port))
    return $port
}

function Start-ReceiverProcess {
    <#
    .SYNOPSIS
    Spawns a local ffmpeg receiver writing what it gets to disk, so byte-continuity is
    provable by file comparison (D-20).

    .OUTPUTS
    The receiver System.Diagnostics.Process, already started with async stderr/stdout
    draining (Pitfall 5 deadlock avoidance), carrying two added members: StderrTailLines
    (the retained receiver stderr) and ErrorSubscriptionId (unregistered by
    Stop-SrtListener). The Process itself is returned unchanged so every existing caller
    keeps working -- .HasExited, .WaitForExit(), .Id and `Stop-SrtListener -Process` are
    all untouched.

    .NOTES
    StderrTailLines exists because its absence cost a phase. This function used to call
    BeginErrorReadLine() with NO handler and no sink, which does not disable stderr --
    it actively drains it into the void. The RECEIVER's stderr is the only witness that
    can distinguish "the sender never emitted the tail" from "the sender emitted it and
    the transport dropped it": on the byte-losing runs the sender reported frame=783 /
    Lsize=348KiB while the receiver reported frame=721 / Lsize=318KiB, and that 30KiB
    difference is what finally located the loss in the SRT close rather than in
    Stop-FfmpegProcess, where it had been misattributed for a phase
    (.planning/debug/ffmpeg-tail-flush-on-stop.md). A test fixture that discards the
    evidence of the failure it exists to catch is not neutral -- it is a fixture that
    launders a real defect into "flakiness".

    Mirrors Start-FfmpegProcess's bounded synchronized ring buffer (T-02-BUF) rather
    than introducing a second stderr-retention pattern: the handler fires on a
    different thread than the caller that later reads the buffer, so the synchronized
    wrapper is required, and the ring trim keeps a chatty/looping ffmpeg from growing
    it without bound.
    #>
    param(
        [Parameter(Mandatory)] [string] $ListenerUrl,
        [Parameter(Mandatory)] [string] $OutputPath,
        [int] $MaxStderrTailLines = 20
    )

    $outputDirectory = Split-Path -Parent $OutputPath
    if ($outputDirectory -and -not (Test-Path -LiteralPath $outputDirectory)) {
        New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
    }

    $listenerArguments = @(
        '-y',
        '-i', $ListenerUrl,
        '-c', 'copy',
        # Without this ffmpeg writes the file in blocks of 256 KB, about 4 s of the test
        # stream, and a test that looks earlier sees 0 bytes although they have arrived.
        '-flush_packets', '1', $OutputPath
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'ffmpeg'
    foreach ($argumentValue in $listenerArguments) { $startInfo.ArgumentList.Add($argumentValue) }
    $startInfo.RedirectStandardError = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.UseShellExecute = $false

    $listenerProcess = [System.Diagnostics.Process]::new()
    $listenerProcess.StartInfo = $startInfo

    $stderrTailBuffer = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $errorSubscription = Register-ObjectEvent -InputObject $listenerProcess -EventName ErrorDataReceived -Action {
        if ($EventArgs.Data) {
            $null = $Event.MessageData.Buffer.Add($EventArgs.Data)
            while ($Event.MessageData.Buffer.Count -gt $Event.MessageData.MaxLines) {
                $Event.MessageData.Buffer.RemoveAt(0)
            }
        }
    } -MessageData ([PSCustomObject]@{ Buffer = $stderrTailBuffer; MaxLines = $MaxStderrTailLines })

    $listenerProcess.Start() | Out-Null
    $listenerProcess.BeginErrorReadLine()
    $listenerProcess.BeginOutputReadLine()

    Add-Member -InputObject $listenerProcess -MemberType NoteProperty -Name 'StderrTailLines' -Value $stderrTailBuffer
    Add-Member -InputObject $listenerProcess -MemberType NoteProperty -Name 'ErrorSubscriptionId' -Value $errorSubscription.Id

    return $listenerProcess
}

function Start-BoundReceiver {
    <#
    .SYNOPSIS
    Starts a receiver and returns once it listens on Port. Waits for a previous receiver to
    release the port first, because a second one on the same port exits at once (the running
    pusher keeps its port, so an outage test has to reuse it).
    #>
    param(
        [Parameter(Mandatory)] [ValidateSet('udp', 'tcp')] [string] $Protocol,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $ListenerUrl,
        [Parameter(Mandatory)] [string] $OutputPath,
        [int] $TimeoutSeconds = 60
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $failure = 'the port never became free'
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-PortInUse -Protocol $Protocol -Port $Port) {
            Start-Sleep -Milliseconds 50
            continue
        }
        $receiverProcess = Start-ReceiverProcess -ListenerUrl $ListenerUrl -OutputPath $OutputPath
        while (-not $receiverProcess.HasExited -and [DateTime]::UtcNow -lt $deadline) {
            if (Test-PortInUse -Protocol $Protocol -Port $Port) { return $receiverProcess }
            Start-Sleep -Milliseconds 25
        }
        Stop-SrtListener -Process $receiverProcess
        $failure = $receiverProcess.StderrTailLines -join "`n"
    }
    throw "No receiver on $Protocol port $Port after $TimeoutSeconds s: $failure"
}

function Start-SrtListener {
    <#
    .SYNOPSIS
    Starts an SRT receiver on 127.0.0.1 and returns its process once it listens. An empty
    host segment ("srt://:<port>?...") fails "Bad parameters" on this ffmpeg/libsrt build
    (Wave 1 spike deviation, 01-01-SUMMARY.md).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $OutputPath,
        [int] $LatencyMicroseconds = 500000,
        # Must mirror lib/FfmpegProcess.psm1's $script:DefaultSrtTransmissionType. This
        # fixture stands in for the relay VPS, and SRT REJECTS a file-mode caller against
        # a live-mode listener at handshake ("MessageAPI/StreamAPI collision"), so a
        # mismatch here does not quietly weaken the tests -- it fails every integration
        # test outright with an I/O error at connect. Kept as a parameter so a test can
        # deliberately pin 'live' to reproduce the discarded-in-flight-window defect.
        [ValidateSet('file', 'live')] [string] $TransmissionType = 'file'
    )

    # timeout: ends the receiver when the sender is silent this long, longer than any pause a test makes.
    $listenerUrl = "srt://127.0.0.1:$Port`?mode=listener&transtype=$TransmissionType&latency=$LatencyMicroseconds&timeout=60000000"
    return Start-BoundReceiver -Protocol 'udp' -Port $Port -ListenerUrl $listenerUrl -OutputPath $OutputPath
}

function Start-TcpListener {
    <#
    .SYNOPSIS
    Starts a TCP receiver on 127.0.0.1 for a pusher with RELAY_PROTOCOL=tcp and returns its
    process once it listens. It takes one connection and ends when that closes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $OutputPath
    )

    return Start-BoundReceiver -Protocol 'tcp' -Port $Port -ListenerUrl "tcp://127.0.0.1:$Port`?listen=1" -OutputPath $OutputPath
}

function Wait-ReceiverEnd {
    <#
    .SYNOPSIS
    Waits until the receiver has written everything and exited, which it does by itself when
    its sender closes the connection. Killing it instead would cut off the end of its file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Diagnostics.Process] $Process,
        [int] $TimeoutSeconds = 60
    )

    $hasEnded = $Process.WaitForExit($TimeoutSeconds * 1000)
    Stop-SrtListener -Process $Process
    if (-not $hasEnded) { throw "The receiver did not end within $TimeoutSeconds s of its sender." }
}

function Stop-SrtListener {
    <#
    .SYNOPSIS
    Stops a receiver from Start-SrtListener or Start-TcpListener, drains its outstanding
    async stderr, and unregisters the stderr event subscription.

    .NOTES
    The parameterless WaitForExit() is load-bearing, not defensive noise. WaitForExit(ms)
    returning $true only means the PROCESS is gone -- it explicitly does NOT guarantee
    the async ErrorDataReceived handlers have finished draining the pipe. Only the
    parameterless overload waits for that. Since the single most valuable line in the
    receiver's stderr is its LAST one (the terminal `Lsize=` muxing summary that says how
    many bytes it actually committed), skipping this drain would lose precisely the
    witness Start-SrtListener now exists to retain -- intermittently, which is the worst
    possible way to lose it. It is bounded here because the process is already confirmed
    exited before it is called.
    #>
    param(
        [Parameter(Mandatory)] [System.Diagnostics.Process] $Process
    )

    try {
        if (-not $Process.HasExited) {
            try {
                $Process.Kill($true)
                $Process.WaitForExit(5000) | Out-Null
            } catch {
                # Process already exited between the check and the kill — not an error.
            }
        }
        # Flush any stderr still in flight before the subscription goes away.
        try { $Process.WaitForExit() } catch { }
    } finally {
        if ($Process.PSObject.Properties.Name -contains 'ErrorSubscriptionId' -and $Process.ErrorSubscriptionId) {
            Unregister-Event -SubscriptionId $Process.ErrorSubscriptionId -ErrorAction SilentlyContinue
        }
    }
}

Export-ModuleMember -Function Get-FreeRelayPort, Start-SrtListener, Start-TcpListener, Stop-SrtListener, Wait-ReceiverEnd
