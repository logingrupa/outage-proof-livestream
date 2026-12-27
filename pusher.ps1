<#
.SYNOPSIS
Sends the recording OBS is writing to the relay, and exits when the service is over.

.DESCRIPTION
Reads .env, checks it, makes sure that no other pusher of this install runs, and hands over to
Start-ConfirmedPusher (lib/ConfirmedPusher.psm1): it sends the raw bytes of the recording and
counts only what the relay confirms (docs/confirmed-delivery-plan.md).

supervisor.ps1 starts this script and reads its exit code. The variables below are one
assignment per line on purpose: the tests rewrite them in a copy of this file.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Exit-code contract (D-12/SVC-01): 0 = clean end-of-service -- the Scheduled Task must NOT relaunch after a
# legitimate service end. $script:ExitCodeConfigError (2) = config validation
# failure (D-08), distinct from an unexpected crash (any other non-zero exit,
# e.g. an uncaught exception) so a config-error restart storm is
# distinguishable from a transient crash in Task Scheduler's history (T-04-13).
# Code 4 (261018) = another pusher of this install holds the per-install Pusher mutex;
# this one stood down before it touched the control flag or the recording, so the supervisor waits instead of counting a crash.
# Code 5 = Stop now was carried out (lib/ConfirmedPusher.psm1): nothing more is sent, and
# the recording was not delivered in full, so it is not a clean finish.
# ---------------------------------------------------------------------------
$script:ExitCodeConfigError = 2
# Another pusher for this install is already running (261018, B6): the per-install Pusher
# mutex is held. Exiting here, before any state is touched, is what makes a supervisor
# relaunch safe next to a pusher that outlived its supervisor.
$script:ExitCodeAnotherPusherRunning = 4
# How long a starting pusher waits for the Pusher mutex before standing down. Long enough
# for a predecessor that is still releasing it (a cut and an immediate start); short
# enough that a genuine duplicate does not linger.
$script:PusherSingleInstanceWaitSeconds = 15
# The directory that names this install's Pusher mutex. Production: the script's own
# directory, the same root the supervisor derives its probe name from. A single
# top-of-script line so tests that run a scratch copy of this script from the repo root
# can point it at a throwaway path and never take the production mutex.
$pusherSingleInstanceScopeRoot = $PSScriptRoot

# ---------------------------------------------------------------------------
# Config + Logging module imports (CFG-01/D-08) -- these two must be available
# BEFORE the config load/validate decision, so a bad .env fails fast, before the
# recording file is ever touched.
# ---------------------------------------------------------------------------
Import-Module (Join-Path $PSScriptRoot 'lib/Logging.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'lib/Config.psm1') -Force

# ---------------------------------------------------------------------------
# Load + validate .env (CFG-01/D-08/D-19's graduation to real config, Phase 4).
# $envPath stays a single top-of-script assignment line, mirroring the pattern
# New-TestTunedPusherCopy already uses for other tuning vars (tests/TestHelpers.psm1).
# ---------------------------------------------------------------------------
$envPath = Join-Path $PSScriptRoot '.env'
$config = Read-PusherConfig -Path $envPath

# Anchor CWD-relative .env-sourced paths to the script directory (D-04) BEFORE
# validating, so Test-PusherConfig checks the same resolved path the hot loop
# will actually use -- a Scheduled Task launches with CWD = %windir%\system32,
# so a relative recording/state path must never be trusted, or validated, as-is
# (replaces the old WR-03 literal block; the anchoring now lives in Config.psm1).
$config = Resolve-PusherConfigPaths -Config $config -ScriptRoot $PSScriptRoot

$configProblems = Test-PusherConfig -Config $config
if ($configProblems.Count -gt 0) {
    foreach ($configProblem in $configProblems) {
        Write-Log -Level Error -Message "Config validation failed: $configProblem"
    }
    exit $script:ExitCodeConfigError
}

# Inject the loaded log directory + size/count into Logging (D-14/D-15) before
# any further logging, so logs are bounded and Session-0-safe from the first
# real log line onward. The log directory is anchored the same way as the
# recording/state paths above (D-04) -- it is not itself an .env override
# (D-06 keeps the log location off the operator-facing surface), so this stays
# a fixed script-root-relative path, wired explicitly here rather than relying
# on Logging.psm1's own internal default.
Set-LogDirectory -Path (Join-Path $PSScriptRoot 'state/logs')
Set-LogRotationPolicy -MaxSizeBytes $config.LogMaxSizeBytes -RetentionCount $config.LogRetentionCount

# Single-instance guard (261018, B6): one pusher per install. A supervisor that died
# mid-service can leave its pusher running, and the five-minute watchdog then starts a new
# supervisor; two pushers on one recording would replay old content to YouTube
# (2026-09-13). The guard sits before every import that sends, so a loser has touched no
# control flag or recording when it exits. A
# crashed or killed holder leaves the mutex abandoned, which counts as free.
Import-Module (Join-Path $PSScriptRoot 'lib/SupervisorSingleInstance.psm1') -Force
$script:PusherSingleInstanceMutex = Enter-SupervisorSingleInstance -MutexName (Get-SupervisorSingleInstanceMutexName -ScriptRoot $pusherSingleInstanceScopeRoot -Role 'Pusher') -WaitSeconds $script:PusherSingleInstanceWaitSeconds
if ($null -eq $script:PusherSingleInstanceMutex) {
    Write-Log -Level Warning -Message "Another pusher for this install ('$PSScriptRoot') is already running ($(Get-ProcessIdentityLogText)) -- this pusher exits without touching the control flag or the recording."
    exit $script:ExitCodeAnotherPusherRunning
}

Write-Log -Level Info -Message "Pusher starting ($(Get-ProcessIdentityLogText)) -- config loaded and validated: $($config | ConvertTo-Json -Compress)"

Import-Module (Join-Path $PSScriptRoot 'lib/ControlFlag.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'lib/Rotation.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'lib/ConfirmedPusher.psm1') -Force

$recordingFolderPath          = $config.RecordingFolderPath
$recordingFilenameGlob        = $config.RecordingFilenameGlob
$relayHost                    = $config.RelayHost
$relayPort                    = $config.RelayPort
$chunkSizeBytes               = $config.ChunkSizeBytes
$pollIntervalMilliseconds     = $config.PollIntervalMilliseconds
$stateFilePath                = $config.StateFilePath
$backoffBaseMilliseconds      = $config.BackoffBaseMilliseconds
$catchUpMultiplier            = $config.CatchUpMultiplier
$absoluteSendCeilingBytesPerSecond = $config.SendCeilingBytesPerSecond    # above 0 it replaces the multiplier
$coldStartCatchUpCeilingBytesPerSecond = $config.ColdStartCatchUpCeilingBytesPerSecond
$growthRateSmoothingSeconds   = $config.GrowthRateSmoothingSeconds
$sessionResumeStaleAfterSeconds = $config.SessionResumeStaleAfterSeconds
$recordingStartStaleAfterSeconds = $config.RecordingStartStaleAfterSeconds
$obsProcessName               = $config.ObsProcessName
$growthStallSustainedWindowSeconds = $config.GrowthStallSustainedWindowSeconds
$growthStallDegradedWindowSeconds  = $config.GrowthStallDegradedWindowSeconds
$endOfServiceReconnectMaxDurationSeconds = $config.EndOfServiceReconnectMaxDurationSeconds
$obsLivenessOverride          = $null    # a scriptblock in tests
$controlFilePath              = Get-PusherControlFilePath -ScriptRoot $PSScriptRoot
$statsFilePath                = Join-Path (Split-Path -Parent $stateFilePath) 'stats.json'

function Get-ConfirmedPusherSettings {
    <#
    .SYNOPSIS
    Collects the top-of-script variables Start-ConfirmedPusher needs into one object, so
    that loop depends on no variable of this script.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    return [pscustomobject]@{
        RecordingFolderPath               = $recordingFolderPath
        RecordingFilenameGlob             = $recordingFilenameGlob
        RelayHost                         = $relayHost
        RelayPort                         = $relayPort
        StateDirectory                    = Split-Path -Parent $stateFilePath
        StatsFilePath                     = $statsFilePath
        ControlFilePath                   = $controlFilePath
        EnvPath                           = $envPath
        ChunkSizeBytes                    = $chunkSizeBytes
        PollIntervalMilliseconds          = $pollIntervalMilliseconds
        # Close to live: the dashboard calls more than 10 s behind "catching up".
        TargetLowSeconds                  = 1.0
        TargetHighSeconds                 = 2.0
        CatchUpMultiplier                 = $catchUpMultiplier
        SendCeilingBytesPerSecond         = $absoluteSendCeilingBytesPerSecond
        ColdStartCeilingBytesPerSecond    = $coldStartCatchUpCeilingBytesPerSecond
        GrowthRateSmoothingSeconds        = $growthRateSmoothingSeconds
        BackoffBaseMilliseconds           = $backoffBaseMilliseconds
        BackoffCeilingMilliseconds        = 5000    # every second of waiting costs YouTube buffer
        SilenceTimeoutSeconds             = 15.0    # shorter would reconnect during a VPS disk stall
        SessionResumeStaleAfterSeconds    = $sessionResumeStaleAfterSeconds
        RecordingStartStaleAfterSeconds   = $recordingStartStaleAfterSeconds
        GrowthStallSustainedWindowSeconds = $growthStallSustainedWindowSeconds
        GrowthStallDegradedWindowSeconds  = $growthStallDegradedWindowSeconds
        FinishMaxDurationSeconds          = $endOfServiceReconnectMaxDurationSeconds
        StopNowMaxDurationSeconds         = 300.0   # longer than the 240 s buffer: nothing left to stop
        PlayoutSilenceSeconds             = 60.0
        ObsLivenessProvider               = { Get-ResolvedObsLiveness }
    }
}

function Get-ResolvedObsLiveness {
    <#
    .SYNOPSIS
    Resolves OBS liveness via $obsLivenessOverride when set (a test-injection
    scriptblock, D-09 testability) -- otherwise via a real Test-ObsProcessLiveness
    process-table check against $obsProcessName.
    #>
    [CmdletBinding()]
    [OutputType([bool], [System.Nullable[bool]])]
    param()

    if ($obsLivenessOverride -is [scriptblock]) {
        return & $obsLivenessOverride
    }
    return Test-ObsProcessLiveness -ProcessName $obsProcessName
}

try {
    $pusherTerminalExitCode = Start-ConfirmedPusher -Settings (Get-ConfirmedPusherSettings)
} finally {
    # A crash still exits non-zero and a hard kill skips this on purpose: the mutex is then
    # abandoned, which the next pusher and the supervisor's probe both count as free.
    Exit-SupervisorSingleInstance -Mutex $script:PusherSingleInstanceMutex
}
exit $pusherTerminalExitCode
