# TestHelpers.psm1
# Shared Pester fixtures: a growing recording file, a copy of pusher.ps1 tuned for a test, a
# stand-in pusher process and a free port. The confirmed-delivery fixtures are in
# DeliveryTestHelpers.psm1.
#
# Exports: see the end of this file.

Set-StrictMode -Version Latest

# Re-exported at the end of this file, so a test imports only TestHelpers.psm1.
Import-Module (Join-Path $PSScriptRoot 'RelayReceiverHelpers.psm1') -Force

$script:TransportStreamPacketSizeBytes = 188

function Start-SyntheticMpegtsWriter {
    <#
    .SYNOPSIS
    Starts a background writer that appends 188-byte-multiple chunks to TargetFilePath
    on a bounded interval while holding the file handle open — simulates OBS's
    hold-file-open-while-writing behavior for tests, without needing a real OBS install.

    .OUTPUTS
    A handle object (Process, ScriptFilePath, LogFilePath, TargetFilePath) to pass to
    Stop-SyntheticMpegtsWriter.
    #>
    param(
        [Parameter(Mandatory)] [string] $TargetFilePath,
        [int] $IntervalMilliseconds = 250,
        [int] $ChunkPacketCount = 10,
        [int] $TotalDurationSeconds = 30
    )

    $targetDirectory = Split-Path -Parent $TargetFilePath
    if ($targetDirectory -and -not (Test-Path -LiteralPath $targetDirectory)) {
        New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
    }

    $scratchDirectoryPath = Join-Path $env:TEMP ("gapless-srt-pusher-synthetic-writer-{0}" -f ([Guid]::NewGuid()))
    New-Item -ItemType Directory -Path $scratchDirectoryPath -Force | Out-Null
    $writerScriptFilePath = Join-Path $scratchDirectoryPath 'Write-SyntheticMpegtsChunks.ps1'
    $logFilePath = Join-Path $scratchDirectoryPath 'writer.log'

    # Self-contained script FILE (not an inline -Command string) run in a detached pwsh
    # process — matches the pattern proven in spike/Confirm-FileShareTail.ps1. Deliberately
    # keeps the write handle open across the whole loop, the concurrent-writer condition
    # PUSH-01's tests need to exercise.
    $writerScriptContent = @'
param(
    [Parameter(Mandatory)] [string] $TargetFilePath,
    [Parameter(Mandatory)] [int] $IntervalMilliseconds,
    [Parameter(Mandatory)] [int] $ChunkPacketCount,
    [Parameter(Mandatory)] [int] $PacketSizeBytes,
    [Parameter(Mandatory)] [int] $TotalDurationSeconds,
    [Parameter(Mandatory)] [string] $LogPath
)

$ErrorActionPreference = 'Stop'

$writerFileStream = [System.IO.FileStream]::new(
    $TargetFilePath,
    [System.IO.FileMode]::Create,
    [System.IO.FileAccess]::Write,
    [System.IO.FileShare]::ReadWrite
)
try {
    $chunkSizeBytes = $ChunkPacketCount * $PacketSizeBytes
    $chunkBuffer = New-Object byte[] $chunkSizeBytes
    $fillByteValue = 0x47   # MPEG-TS sync byte, cosmetic realism only
    for ($index = 0; $index -lt $chunkBuffer.Length; $index++) { $chunkBuffer[$index] = $fillByteValue }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $chunksWritten = 0
    while ($stopwatch.Elapsed.TotalSeconds -lt $TotalDurationSeconds) {
        $writerFileStream.Write($chunkBuffer, 0, $chunkBuffer.Length)
        $writerFileStream.Flush($true)
        $chunksWritten++
        Start-Sleep -Milliseconds $IntervalMilliseconds
    }
    $totalBytesWritten = $writerFileStream.Length
    "writer done: $chunksWritten chunks, $totalBytesWritten bytes total" | Out-File -FilePath $LogPath -Encoding utf8
}
finally {
    $writerFileStream.Dispose()
}
'@

    Set-Content -LiteralPath $writerScriptFilePath -Value $writerScriptContent -Encoding utf8

    $processArguments = @(
        '-NoProfile', '-NonInteractive', '-File', $writerScriptFilePath,
        '-TargetFilePath', $TargetFilePath,
        '-IntervalMilliseconds', $IntervalMilliseconds,
        '-ChunkPacketCount', $ChunkPacketCount,
        '-PacketSizeBytes', $script:TransportStreamPacketSizeBytes,
        '-TotalDurationSeconds', $TotalDurationSeconds,
        '-LogPath', $logFilePath
    )

    $writerProcess = Start-Process -FilePath 'pwsh' -ArgumentList $processArguments -WindowStyle Hidden -PassThru

    return [PSCustomObject]@{
        Process           = $writerProcess
        ScratchDirectory  = $scratchDirectoryPath
        ScriptFilePath    = $writerScriptFilePath
        LogFilePath       = $logFilePath
        TargetFilePath    = $TargetFilePath
    }
}

function Stop-SyntheticMpegtsWriter {
    <#
    .SYNOPSIS
    Stops a writer handle returned by Start-SyntheticMpegtsWriter and cleans up its
    scratch directory.
    #>
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Writer
    )

    if ($null -ne $Writer.Process -and -not $Writer.Process.HasExited) {
        try {
            $Writer.Process.Kill($true)
            $Writer.Process.WaitForExit(5000) | Out-Null
        } catch {
            # Process already exited between the check and the kill — not an error.
        }
    }

    if ($Writer.ScratchDirectory -and (Test-Path -LiteralPath $Writer.ScratchDirectory)) {
        Remove-Item -LiteralPath $Writer.ScratchDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Set-TunedPusherVariable {
    <#
    .SYNOPSIS
    Rewrites exactly one top-of-script `$name = ...` assignment line in a pusher.ps1
    source string, and THROWS when no such line exists.

    The throw is the entire point. A plain -replace whose pattern matches nothing is a
    SILENT no-op: the tuned copy keeps whatever production value the variable already
    had, and the test then runs against production config while looking perfectly
    healthy. That is not hypothetical -- it is what actually happened here. This
    function never rewrote $relayHost at all, so every tuned pusher copy inherited the
    operator's real RELAY_HOST from the (gitignored) .env after Phase 4 UAT configured
    a live relay, pushed to that real relay instead of the loopback SRT listener the
    test had just started, looped on NetworkDeath forever, never reached end-detection,
    and never exited. Eight integration tests went red and were misfiled for a whole
    phase as "pre-existing real-ffmpeg/SRT failures worth their own debug session".
    They were a missing regex. Failing loudly on an unmatched rewrite makes that class
    of misdiagnosis impossible to repeat.
    #>
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $VariableName,
        [Parameter(Mandatory)] [string] $ValueLiteral
    )

    $assignmentPattern = "(?m)^\`$$VariableName\s*=.*$"
    if ($Source -notmatch $assignmentPattern) {
        throw "New-TestTunedPusherCopy: pusher.ps1 has no top-of-script '`$$VariableName = ...' line to rewrite. Refusing to return a tuned copy that silently keeps the production value -- that is how a test ends up asserting against production config."
    }

    return ($Source -replace $assignmentPattern, "`$$VariableName = $ValueLiteral")
}

function New-TestTunedPusherCopy {
    <#
    .SYNOPSIS
    Writes a scratch copy of pusher.ps1 into the repo root (so $PSScriptRoot still
    resolves lib/* correctly) with select top-of-script variables overridden for
    fast, deterministic tests. Caller must Remove-Item the returned path when done.

    -RelayHost and -ControlFilePath are NOT optional-by-omission: both default to a
    safe value and are rewritten unconditionally. Every caller starts its own local
    receiver on loopback, so a tuned copy must never inherit .env's real RELAY_HOST; and
    every caller runs against this repo's own root, so a tuned copy must never read the
    real state/control.json the operator's Start/Stop/Cut buttons write. Both leaks have
    already happened once each -- see Set-TunedPusherVariable's header for what the
    first one cost, and the -ControlFilePath note below for the second.

    Resolves the repo root / pusher source path internally from this module's own
    $PSScriptRoot (tests/, repo root is its parent) rather than requiring the
    caller's script-scoped $script:RepoRootPath/$script:PusherSourcePath -- moved
    here (Phase 3, 03-04) from Integration.KillAndResume.Tests.ps1's local BeforeAll
    so a second integration file (Plan 05) can reuse it without duplicating logic.

    Phase 3 (03-03) folder+glob refactor: pusher.ps1 no longer has a single
    $recordingFilePath -- it follows a folder + filename glob (D-01). Given a
    single -RecordingFilePath, this derives the parent folder + exact basename
    (unless -RecordingFilenameGlob is supplied) so the tuned copy tails exactly
    that one file, and pins an OBS-liveness override (default "always alive") so
    the two-signal end-of-service gate (D-07) never self-terminates a
    byte-continuity/hard-kill/outage resume test mid-run. Pass
    -ObsLivenessOverrideLiteral '{ $false }' to force "OBS is gone" deterministically
    for end-detection tests (Plan 05).

    #>
    param(
        [Parameter(Mandatory)] [string] $RecordingFilePath,
        [Parameter(Mandatory)] [int] $RelayPort,
        [Parameter(Mandatory)] [string] $StateFilePath,
        [string] $RelayHost = '127.0.0.1',
        [int] $PollIntervalMilliseconds = 150,
        [string] $RecordingFilenameGlob,
        # An absolute cap instead of the multiplier; 0 = off, whatever the live .env says.
        [long] $SendCeilingBytesPerSecond = 0,
        # Defaults to a scratch path that DOES NOT EXIST, and is rewritten
        # unconditionally -- exactly like -RelayHost, and for exactly the same reason.
        # The tuned copy lives in the repo root, so an unrewritten $controlFilePath
        # resolves to the REAL state/control.json this machine's supervisor uses: the
        # test would then read the operator's live control flag and could "pass" (or
        # fail) for a reason it never arranged. A non-existent path is the correct
        # default rather than merely a safe one -- a missing flag means the operator has
        # said nothing, which is precisely the state every test that is not about
        # stopping wants to be in.
        [string] $ControlFilePath = (Join-Path ([System.IO.Path]::GetTempPath()) ("pusher-test-control-{0}.json" -f ([Guid]::NewGuid()))),
        [string] $ObsLivenessOverrideLiteral = '{ $true }',
        # Fourth instance of the leak class this helper's header/Set-TunedPusherVariable's
        # own header document (CHUR-01, 15-01 Task 2): DIAL-01's live-tunable repoll
        # (pusher.ps1's hot loop) reads CatchUpMultiplier/SendCeilingBytesPerSecond back
        # from $envPath ('.env' beside the running script) roughly once a second. The
        # tuned copy lives in the repo root, so an unrewritten $envPath resolves to the
        # REAL, gitignored .env this machine's operator maintains -- silently overwriting
        # -CatchUpMultiplier/whatever absolute ceiling a test just pinned with the
        # operator's live production dials within the first second of every run. This was
        # invisible for as long as nothing downstream of these two dials was pacing-
        # sensitive during a short test; Task 2 (Draining now honors the SAME ceiling
        # dials as live) made it visible: Scenario 3 silently read the operator's live
        # SEND_CEILING_BYTES_PER_SECOND instead of the test's own -CatchUpMultiplier 0.5.
        # A scratch path that DOES NOT EXIST is the correct default -- Read-LiveTunableOverrides'
        # own contract already treats a missing file as "no override signal" (both
        # properties $null), which safely keeps the tuned copy's pinned values.
        [string] $EnvFilePath = (Join-Path ([System.IO.Path]::GetTempPath()) ("pusher-test-env-{0}.env" -f ([Guid]::NewGuid()))),
        # Fifth instance of the leak class: pusher.ps1 names its per-install Pusher mutex
        # from $pusherSingleInstanceScopeRoot (default: its own directory). The tuned copy
        # lives in the repo root, so an unrewritten scope would take the PRODUCTION Pusher
        # mutex whenever the suite runs from the live install, and the live supervisor's
        # orphan probe would then refuse to launch its pusher. Always rewritten to a unique
        # path that never needs to exist (the mutex name is only a hash of it).
        [string] $SingleInstanceScopeRoot = (Join-Path ([System.IO.Path]::GetTempPath()) ("pusher-test-scope-{0}" -f ([Guid]::NewGuid())))
    )

    $repoRootPathForCopy = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $pusherSourcePathForCopy = Join-Path $repoRootPathForCopy 'pusher.ps1'

    $recordingFolderForCopy = Split-Path -Parent $RecordingFilePath
    $recordingGlobForCopy = if ($PSBoundParameters.ContainsKey('RecordingFilenameGlob')) { $RecordingFilenameGlob } else { Split-Path -Leaf $RecordingFilePath }

    $pusherSource = Get-Content -LiteralPath $pusherSourcePathForCopy -Raw
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'recordingFolderPath' -ValueLiteral "'$recordingFolderForCopy'"
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'recordingFilenameGlob' -ValueLiteral "'$recordingGlobForCopy'"
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'obsLivenessOverride' -ValueLiteral $ObsLivenessOverrideLiteral
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'relayHost' -ValueLiteral "'$RelayHost'"
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'relayPort' -ValueLiteral $RelayPort
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'absoluteSendCeilingBytesPerSecond' -ValueLiteral $SendCeilingBytesPerSecond
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'stateFilePath' -ValueLiteral "'$StateFilePath'"
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'pollIntervalMilliseconds' -ValueLiteral $PollIntervalMilliseconds

    # ALWAYS rewritten, never opt-in -- see the -ControlFilePath parameter's note and
    # Set-TunedPusherVariable's header. This is the $relayHost leak's twin, and it was
    # not hypothetical either: leaving it opt-in made eight integration tests fail the
    # moment pusher.ps1 started reading the flag, because this repo's REAL
    # state/control.json still said {"desired":"stopped"} from an operator smoke test.
    # Every tuned copy that had not opted in read that as an explicit operator stop and
    # drained and exited within a tick -- "pause not stop" saw the pusher exit, "clean
    # finish" drained 112800 of 376000 bytes, and rotation was never detected because
    # the pusher was already gone.
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'controlFilePath' -ValueLiteral "'$ControlFilePath'"
    # ALWAYS rewritten, never opt-in -- see -EnvFilePath's own parameter comment above.
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'envPath' -ValueLiteral "'$EnvFilePath'"
    # ALWAYS rewritten, never opt-in -- see -SingleInstanceScopeRoot's own parameter comment above.
    $pusherSource = Set-TunedPusherVariable -Source $pusherSource -VariableName 'pusherSingleInstanceScopeRoot' -ValueLiteral "'$SingleInstanceScopeRoot'"

    $testPusherPath = Join-Path $repoRootPathForCopy (".pusher.integrationtest.{0}.ps1" -f ([Guid]::NewGuid()))
    Set-Content -LiteralPath $testPusherPath -Value $pusherSource -Encoding utf8
    return $testPusherPath
}

function New-FakePusherProcess {
    <#
    .SYNOPSIS
    A duck-typed stand-in for the System.Diagnostics.Process that
    Start-PusherProcess (supervisor.ps1) returns, so Invoke-Supervisor tests can
    mock the spawn and still run the REAL Wait-PusherProcessExit loop (261018).

    .DESCRIPTION
    Exposes only what Wait-PusherProcessExit touches: WaitForExit (timed and
    parameterless), ExitCode and Dispose. Kill exists purely so a test can assert
    it was NEVER called. AlivePollCount is how many timed waits report "still
    running" before the fake exits. MaximumTimedWaitCount turns a wait loop that
    never ends into a failing test instead of a hung Pester run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [int] $ExitCode,
        [int] $AlivePollCount = 0,
        [int] $MaximumTimedWaitCount = 10000
    )

    $fakePusherProcess = [pscustomobject]@{
        ExitCode                      = $ExitCode
        RemainingAlivePollCount       = $AlivePollCount
        MaximumTimedWaitCount         = $MaximumTimedWaitCount
        TimedWaitTimeoutsMilliseconds = [System.Collections.Generic.List[int]]::new()
        HasExited                     = $false
        FinalWaitCount                = 0
        DisposeCount                  = 0
        KillCount                     = 0
    }
    $fakePusherProcess | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
        if ($args.Count -eq 0) {
            $this.FinalWaitCount++
            return
        }
        if ($this.TimedWaitTimeoutsMilliseconds.Count -ge $this.MaximumTimedWaitCount) {
            throw 'fake pusher polled too many times -- the wait loop never ended'
        }
        $this.TimedWaitTimeoutsMilliseconds.Add([int] $args[0])
        if ($this.RemainingAlivePollCount -gt 0) {
            $this.RemainingAlivePollCount--
            return $false
        }
        $this.HasExited = $true
        return $true
    }
    $fakePusherProcess | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.DisposeCount++ }
    $fakePusherProcess | Add-Member -MemberType ScriptMethod -Name Kill -Value { $this.KillCount++ }
    return $fakePusherProcess
}

Export-ModuleMember -Function @(
    'Start-SyntheticMpegtsWriter', 'Stop-SyntheticMpegtsWriter'
    'New-TestTunedPusherCopy', 'New-FakePusherProcess', 'Get-FreeRelayPort'
)
