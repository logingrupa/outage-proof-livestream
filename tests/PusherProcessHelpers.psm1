# PusherProcessHelpers.psm1
# Runs a test-tuned copy of pusher.ps1 as its own process, waits for what it does, and removes
# it together with its ffmpeg. TestHelpers.psm1 re-exports everything here.
#
# Exports: every function in this file.

Set-StrictMode -Version Latest

$script:ProcessExitTimeoutMilliseconds = 60000

function Start-TestPusherProcess {
    <#
    .SYNOPSIS
    Launches a pusher script from New-TestTunedPusherCopy. Remove it with Remove-TestPusher.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] [string] $PusherScriptPath)

    $stdoutPath = [System.IO.Path]::GetTempFileName()
    $stderrPath = [System.IO.Path]::GetTempFileName()
    $process = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $PusherScriptPath) `
        -WorkingDirectory (Split-Path -Parent $PSScriptRoot) -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath

    return [pscustomobject]@{ Process = $process; StartTime = $process.StartTime; StdOutPath = $stdoutPath; StdErrPath = $stderrPath }
}

function Get-TestPusherLog {
    <#
    .SYNOPSIS
    Everything the pusher has logged so far, as one string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Pusher)

    $texts = foreach ($path in @($Pusher.StdOutPath, $Pusher.StdErrPath)) { Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue }
    return ($texts -join "`n")
}

function Wait-ForPusher {
    <#
    .SYNOPSIS
    Waits until Condition is true. Throws, naming What and showing the pusher's last log
    lines, when the pusher exits first or the limit passes. The limit only ends a hopeless
    wait; it is no statement about how fast the pusher has to be.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Pusher,
        [Parameter(Mandatory)] [string] $What,
        [Parameter(Mandatory)] [scriptblock] $Condition,
        [int] $TimeoutSeconds = 90
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $reason = "timed out after $TimeoutSeconds s"
    while ([DateTime]::UtcNow -lt $deadline) {
        # Read before the condition: a pusher that fulfils it and then exits has succeeded.
        $hasExited = $Pusher.Process.HasExited
        if (& $Condition) { return }
        if ($hasExited) {
            $reason = "the pusher exited with code $($Pusher.Process.ExitCode)"
            break
        }
        Start-Sleep -Milliseconds 100
    }
    $lastLogLines = @((Get-TestPusherLog -Pusher $Pusher) -split "`r?`n" | Where-Object { $_ }) | Select-Object -Last 15
    throw "Waiting for: $What -- $reason. Last log lines:`n$($lastLogLines -join "`n")"
}

function Wait-ForPusherLog {
    <#
    .SYNOPSIS
    Waits until the pusher has logged a text matching Pattern.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Pusher,
        [Parameter(Mandatory)] [string] $Pattern
    )

    Wait-ForPusher -Pusher $Pusher -What "log text '$Pattern'" -Condition { (Get-TestPusherLog -Pusher $Pusher) -match $Pattern }
}

function Get-FileLength {
    <#
    .SYNOPSIS
    The length of a file, 0 when it does not exist (yet).
    #>
    [CmdletBinding()]
    [OutputType([long])]
    param([Parameter(Mandatory)] [string] $Path)

    $file = [System.IO.FileInfo]::new($Path)
    if (-not $file.Exists) { return [long] 0 }
    return $file.Length
}

function Get-TestPusherChildProcess {
    <#
    .SYNOPSIS
    The ffmpeg (or stand-in) processes the pusher started, also after the pusher is gone.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pusher)

    Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $($Pusher.Process.Id)" |
        Where-Object { $_.Name -ne 'conhost.exe' -and $_.CreationDate -ge $Pusher.StartTime } |
        ForEach-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue }
}

function Stop-TestPusherProcess {
    <#
    .SYNOPSIS
    Hard-kills the pusher and nothing else, like a crash. Its ffmpeg sees the end of its
    input, sends what it had accepted and exits; this returns once that has happened.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pusher)

    $Pusher.Process.Kill()
    $Pusher.Process.WaitForExit()
    foreach ($child in Get-TestPusherChildProcess -Pusher $Pusher) {
        if (-not $child.WaitForExit($script:ProcessExitTimeoutMilliseconds)) {
            throw "Process $($child.Id) ($($child.ProcessName)) still runs after its pusher was killed."
        }
    }
}

function Remove-TestPusher {
    <#
    .SYNOPSIS
    Test clean-up: kills whatever is left of the pusher and of the processes it started, and
    deletes its log files and its script. Pusher is $null when the test failed before the start.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowNull()] $Pusher,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [string] $PusherScriptPath
    )

    if ($Pusher) {
        # The pusher first, so that it cannot start another ffmpeg; its children keep its id.
        if (-not $Pusher.Process.HasExited) { $Pusher.Process.Kill() }
        $Pusher.Process.WaitForExit()
        foreach ($process in @(Get-TestPusherChildProcess -Pusher $Pusher)) {
            $process.Kill($true)
            $process.WaitForExit($script:ProcessExitTimeoutMilliseconds) | Out-Null
        }
        Remove-Item -LiteralPath $Pusher.StdOutPath, $Pusher.StdErrPath -Force -ErrorAction SilentlyContinue
    }
    if ($PusherScriptPath) { Remove-Item -LiteralPath $PusherScriptPath -Force -ErrorAction SilentlyContinue }
}

Export-ModuleMember -Function Start-TestPusherProcess, Get-TestPusherLog, Wait-ForPusher, Wait-ForPusherLog, Get-FileLength, Stop-TestPusherProcess, Remove-TestPusher
