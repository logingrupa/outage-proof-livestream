# SshCommand.Tests.ps1
# Unit tests for lib/SshCommand.psm1 -- the one ssh.exe process seam shared by the
# read-only vps-relay probe (probes/vps.psm1) and the dashboard's YouTube reconnect
# action (lib/YoutubeReconnect.psm1), 261101-yrc D-03. Invoke-SshCommand moved here from
# probes/vps.psm1 verbatim; the only addition is the ExitCode output field the reconnect
# action needs. tests/ProbeVps.Tests.ps1 keeps its own async-drain test against the
# probe's import of this same function.
#
# The process tests point the -ExecutableFileName test seam at a REAL pwsh.exe stub
# (never ssh.exe, never the network), exactly like ProbeVps.Tests.ps1's async-drain test.

BeforeAll {
    $script:SshCommandModulePath = Join-Path $PSScriptRoot '../lib/SshCommand.psm1'
    $script:PwshExecutablePath = (Get-Process -Id $PID).Path
}

Describe 'Invoke-SshCommand (lib/SshCommand.psm1, 261101-yrc D-03)' -Tag 'Quick' {

    BeforeEach {
        Remove-Module SshCommand -ErrorAction SilentlyContinue
        Import-Module $script:SshCommandModulePath -Force
    }

    AfterEach {
        Remove-Module SshCommand -ErrorAction SilentlyContinue
    }

    It 'exports exactly one function, Invoke-SshCommand' {
        $exportedFunctions = @((Get-Module SshCommand).ExportedFunctions.Keys)
        $exportedFunctions | Should -Be @('Invoke-SshCommand')
    }

    It 'a process that exits 0 reports ExitCode 0, TimedOut false, no Detail, and its stdout lines' {
        $stubArguments = @('-NoProfile', '-NonInteractive', '-Command', 'Write-Output "active"; exit 0')

        $result = Invoke-SshCommand -ArgumentList $stubArguments -HardTimeoutMilliseconds 10000 -ExecutableFileName $script:PwshExecutablePath

        $result.TimedOut | Should -BeFalse
        $result.Detail | Should -BeNullOrEmpty
        $result.ExitCode | Should -Be 0
        $result.OutputLines | Should -Be @('active')
    }

    It 'a process that exits non-zero surfaces that exact exit code (the reconnect action''s failure signal)' {
        $stubArguments = @('-NoProfile', '-NonInteractive', '-Command', 'Write-Output "failed"; exit 3')

        $result = Invoke-SshCommand -ArgumentList $stubArguments -HardTimeoutMilliseconds 10000 -ExecutableFileName $script:PwshExecutablePath

        $result.TimedOut | Should -BeFalse
        $result.ExitCode | Should -Be 3
        $result.OutputLines | Should -Be @('failed')
    }

    It 'a process that outlives the hard timeout is killed and reports TimedOut with ExitCode $null (never a fabricated code)' {
        $stubArguments = @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30')

        $result = Invoke-SshCommand -ArgumentList $stubArguments -HardTimeoutMilliseconds 1500 -ExecutableFileName $script:PwshExecutablePath

        $result.TimedOut | Should -BeTrue
        $result.ExitCode | Should -BeNullOrEmpty
        @($result.OutputLines).Count | Should -Be 0
    }

    It 'an executable that cannot start reports a failed-to-start Detail with ExitCode $null, never a thrown exception' {
        $missingExecutablePath = Join-Path $TestDrive 'no-such-ssh.exe'

        { $script:startFailureResult = Invoke-SshCommand -ArgumentList @('-V') -HardTimeoutMilliseconds 2000 -ExecutableFileName $missingExecutablePath } | Should -Not -Throw

        $script:startFailureResult.Detail | Should -Match 'failed to start'
        $script:startFailureResult.TimedOut | Should -BeFalse
        $script:startFailureResult.ExitCode | Should -BeNullOrEmpty
    }

    It 'builds argv through ProcessStartInfo.ArgumentList and runs windowless, in LIVE (non-comment) code' {
        $moduleSourceLines = Get-Content -LiteralPath $script:SshCommandModulePath
        $liveSourceText = ($moduleSourceLines | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"

        $liveSourceText | Should -Match '\$startInfo\.ArgumentList\.Add'
        $liveSourceText | Should -Match '\$startInfo\.CreateNoWindow\s*=\s*\$true'
    }

    It 'never calls Start-Process or Invoke-Expression (Start-Process -ArgumentList silently space-joins with no quoting)' {
        $moduleSource = Get-Content -LiteralPath $script:SshCommandModulePath -Raw
        $moduleSource | Should -Not -Match 'Invoke-Expression'
        # A CALL always carries a parameter ('Start-Process -FilePath ...'); the help text
        # that warns against it ("Start-Process's -ArgumentList") does not match this.
        $moduleSource | Should -Not -Match 'Start-Process\s+-'
    }
}
