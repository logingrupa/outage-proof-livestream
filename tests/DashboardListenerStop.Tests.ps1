# DashboardListenerStop.Tests.ps1
# Stopping the dashboard must end its accept loop, also when the stop comes just as the loop
# starts to wait for the next request. The supervisor stops the runspace of that loop and
# waits for it, so a loop that never wakes up would hang the supervisor.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../lib/Dashboard.psm1') -Force
}

Describe 'Dashboard accept loop' -Tag 'Integration' {

    It 'ends after every one of 600 stops that come right after a request' {
        $dashboardModulePath = (Resolve-Path (Join-Path $PSScriptRoot '../lib/Dashboard.psm1')).Path
        $loopScript = {
            param($DashboardModulePath, $Listener, $Directory)
            if (-not (Get-Module Dashboard)) { Import-Module $DashboardModulePath }
            Invoke-DashboardListenerLoop -Listener $Listener -ScriptRoot $Directory -ControlFilePath "$Directory/control.json" `
                -StatsFilePath "$Directory/stats.json" -DashboardRootPath $Directory -EnvFilePath "$Directory/.env" -DashboardPort 1
        }
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.Open()
        $httpClient = [System.Net.Http.HttpClient]::new()
        $random = [System.Random]::new(1)
        try {
            foreach ($stopNumber in 1..600) {
                $port = Get-FreeRelayPort
                $listener = Start-DashboardListener -DashboardPort $port
                $loop = [powershell]::Create()
                $loop.Runspace = $runspace
                $loop.AddScript($loopScript).AddArgument($dashboardModulePath).AddArgument($listener).AddArgument("$TestDrive") | Out-Null
                $loopResult = $loop.BeginInvoke()
                $httpClient.GetAsync("http://localhost:$port/no-such-page").Wait()

                # Up to 2 ms, to hit the moment in which the loop goes back to waiting.
                $pause = [System.Diagnostics.Stopwatch]::StartNew()
                $pauseMilliseconds = $random.NextDouble() * 2
                while ($pause.Elapsed.TotalMilliseconds -lt $pauseMilliseconds) { }
                Stop-DashboardListener -Listener $listener

                $loopResult.AsyncWaitHandle.WaitOne(30000) | Should -BeTrue -Because "the loop must end after stop $stopNumber"
                $loop.Dispose()
            }
        } finally {
            $httpClient.Dispose()
            # Not closed: closing waits for a loop that never ends, the very failure above.
            if ($loopResult.IsCompleted) { $runspace.Dispose() }
        }
    }
}
