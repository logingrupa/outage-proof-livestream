# SshCommand.psm1
# The one ssh.exe process seam in this repo (261101-yrc D-03). Invoke-SshCommand moved
# here VERBATIM from probes/vps.psm1 so two callers share one proven implementation
# instead of two copies that could drift:
#   - probes/vps.psm1 -- the read-only vps-relay probe (`systemctl is-active`, `ss`,
#     egress and reader-health reads), exactly as before the move;
#   - lib/YoutubeReconnect.psm1 -- the dashboard's per-channel YouTube reader restart.
# The only change made during the move is one ADDITIVE output field, ExitCode, which the
# reconnect action needs to tell a refused restart from a successful one. The probe
# reads ExitCode only to name an empty-reply failure (261206-kkm); its parsing of any
# reply that has output is unchanged.
#
# This module imports nothing and has no side effects on import (Clock.psm1 precedent),
# so it loads safely inside the probe host's throwaway child runspace as well as the
# dashboard runspace.
#
# Exports: Invoke-SshCommand

Set-StrictMode -Version Latest

function Invoke-SshCommand {
    <#
    .SYNOPSIS
    Process-invocation seam (CR-02): spawns ssh.exe as a plain external process via
    [System.Diagnostics.Process] + ProcessStartInfo.ArgumentList -- a real
    Collection<string>, each element preserved byte-for-byte with no shell-style
    re-joining -- NEVER Start-Process's -ArgumentList, which silently flattens an array
    into one space-joined string with no quoting (a long-standing, documented PowerShell
    behavior: https://github.com/PowerShell/PowerShell/issues/5576), mirroring
    lib/FfmpegProcess.psm1's Start-FfmpegProcess argument-construction discipline exactly.
    Every caller (probes/vps.psm1's Test-SmoothRelayHealth, lib/YoutubeReconnect.psm1's
    New-YoutubeReconnectSshArguments) is REQUIRED to place a '--' end-of-options
    separator before any positional/attacker-influenceable argument -- this function does
    not add one itself, since it has no opinion on which elements are positional.

    Stdout drain (260809-oc4, replacing an earlier BeginOutputReadLine + Register-
    ObjectEvent design): StandardOutput.ReadToEndAsync() is started immediately after
    Start(), BEFORE the timed WaitForExit(HardTimeoutMilliseconds) below -- a real
    Task[string] driven entirely by .NET's own I/O completion, reading until the child's
    stdout pipe reaches EOF (i.e. the child has exited and its stdout handle is closed).
    This is deliberately NOT a blocking ReadToEnd() call made BEFORE the timed wait (that
    would defeat the hard-timeout kill below, since it has no bound of its own) -- it is
    an ASYNC read raced against the SAME outer timeout via the Task's own bounded .Wait()
    after the process has already exited. This replaced the original
    BeginOutputReadLine()/Register-ObjectEvent(OutputDataReceived) design (still the
    right idiom for a LIVE stderr tail buffer read continuously while a long-running
    process is alive, e.g. lib/FfmpegProcess.psm1's stderr tail) because a live 2026-08-09
    post-bounce finding proved TWO independent races stack on top of each other for a
    short-lived, read-once-after-exit command like this one: (1) the documented .NET
    contract that a timed WaitForExit(ms) returning true does NOT guarantee the redirected
    -output events have finished delivering (Microsoft requires a follow-up parameterless
    WaitForExit() to force that drain) and (2) PowerShell's OWN Register-ObjectEvent
    subscription mechanism queues the .NET event onto the engine's separate PSEventManager
    queue, which is drained on its own schedule -- a SECOND, PowerShell-specific source of
    lag the .NET-level fix alone does not close. ReadToEndAsync() sidesteps both: there is
    no incremental per-line event delivery to race at all, only one Task whose completion
    IS "the entire stream has been read", confirmed empirically deterministic (the
    async-drain test in tests/ProbeVps.Tests.ps1 flaked ~1-in-20 with the
    Register-ObjectEvent design even after the WaitForExit()-after-WaitForExit(ms) fix,
    and is 20-for-20 with this design).

    ConnectTimeout (an -o option the caller supplies inside ArgumentList) bounds the
    TCP-connect phase only (Pitfall 2 -- a documented Win32-OpenSSH quirk means it is not
    a guaranteed hard ceiling on the whole invocation), so the OUTER
    WaitForExit(HardTimeoutMilliseconds) + Kill($true) here is the real safety net,
    mirroring lib/FfmpegProcess.psm1's Stop-FfmpegProcess TOCTOU-safe try/catch-every-call
    idiom -- the child can also finish or fault in the brief window between the check and
    the kill. Killing the LOCAL ssh.exe does not undo anything the remote command already
    started on the far side.

    ExitCode (261101-yrc, additive): the child's own exit code once it has exited within
    the hard timeout; $null on a timeout (killed, no code worth trusting) and on a start
    failure (no process ever ran) -- never a fabricated 0.

    ExecutableFileName defaults to 'ssh.exe' for every real caller -- it exists as a
    parameter (260809-oc4) purely as a test seam, so tests/ProbeVps.Tests.ps1 and
    tests/SshCommand.Tests.ps1 can point a REAL [System.Diagnostics.Process] at pwsh.exe
    (a short stub script) to exercise the actual stdout-drain and exit-code behavior
    below with a real process, rather than only ever mocking this function.

    .OUTPUTS
    PSCustomObject: TimedOut (bool), OutputLines (string[], trimmed non-blank stdout
    lines), Detail (string or $null -- non-null only when the process itself failed to
    start/run, distinct from a clean timeout or a clean exit with unexpected output),
    ExitCode (int or $null -- see above).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string[]] $ArgumentList,
        [Parameter(Mandatory)] [int] $HardTimeoutMilliseconds,
        [string] $ExecutableFileName = 'ssh.exe'
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $ExecutableFileName
    foreach ($argumentValue in $ArgumentList) { $startInfo.ArgumentList.Add($argumentValue) }
    $startInfo.RedirectStandardOutput = $true
    $startInfo.UseShellExecute = $false
    # The supervisor runs headless (a Scheduled Task, no interactive desktop session an
    # operator is expected to watch) -- a per-poll console window would steal operator
    # focus mid-service every time this leg fires (found live, 2026-08-09).
    $startInfo.CreateNoWindow = $true

    $sshProcess = [System.Diagnostics.Process]::new()
    $sshProcess.StartInfo = $startInfo

    try {
        $sshProcess.Start() | Out-Null

        # Started BEFORE the timed wait below -- see .SYNOPSIS. This Task completes once
        # the child's stdout reaches EOF; it is not bounded here, only raced via the
        # bounded .Wait() call below, AFTER the process itself has already been confirmed
        # exited (or killed) by the outer hard timeout.
        $outputReadTask = $sshProcess.StandardOutput.ReadToEndAsync()

        $exitedInTime = $false
        try { $exitedInTime = $sshProcess.WaitForExit($HardTimeoutMilliseconds) } catch { }

        if (-not $exitedInTime) {
            try { $sshProcess.Kill($true) } catch { }
            return [pscustomobject]@{ TimedOut = $true; OutputLines = @(); Detail = $null; ExitCode = $null }
        }

        # The process has exited, so its stdout handle is closed and $outputReadTask
        # should already be complete or complete within microseconds -- this bounded
        # .Wait() is defensive (never block the caller forever on a read task that, for
        # some unforeseen reason, never completes), not an expected-to-actually-wait
        # step. A task that fails to complete in time degrades to zero captured lines
        # (each caller already treats a missing reply as unaligned/unknown), never a
        # thrown exception out of this function.
        $rawOutput = ''
        try {
            if ($outputReadTask.Wait($HardTimeoutMilliseconds)) {
                $rawOutput = $outputReadTask.Result
            }
        } catch { }

        $exitCode = $null
        try { $exitCode = $sshProcess.ExitCode } catch { }

        $outputLines = @(($rawOutput -split "`r?`n") | Where-Object { $null -ne $_ -and $_.Trim().Length -gt 0 })
        return [pscustomobject]@{ TimedOut = $false; OutputLines = $outputLines; Detail = $null; ExitCode = $exitCode }
    } catch {
        return [pscustomobject]@{ TimedOut = $false; OutputLines = @(); Detail = "ssh probe failed to start: $($_.Exception.Message)"; ExitCode = $null }
    } finally {
        $sshProcess.Dispose()
    }
}

Export-ModuleMember -Function Invoke-SshCommand
