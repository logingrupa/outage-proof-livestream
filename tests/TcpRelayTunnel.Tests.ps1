# TcpRelayTunnel.Tests.ps1
# Unit tests for tools/bin/tcp-relay-tunnel.ps1's -IdentityFile arm (quick-260816-g71,
# Task 2, D-03/D-04). tcp-relay-tunnel.ps1 is a top-level script, not a module
# (mirrors install.ps1/supervisor.ps1's own convention), so it is dot-sourced here
# -- the `if ($MyInvocation.InvocationName -ne '.')` guard at the bottom keeps the
# real infinite reconnect loop from ever running under test.
#
# Get-TcpRelayTunnelSshArguments is a NEW pure function extracted from
# Start-TcpRelayTunnelLoop specifically so the ssh argument array can be asserted
# without spawning a real ssh process -- the same testability seam
# Get-SupervisorExitDecision already establishes in supervisor.ps1.

BeforeAll {
    $script:TunnelScriptPath = Join-Path $PSScriptRoot '../tools/bin/tcp-relay-tunnel.ps1'
}

Describe 'tcp-relay-tunnel.ps1' -Tag 'Quick' {

    BeforeEach {
        . $script:TunnelScriptPath
    }

    Context 'Get-TcpRelayTunnelSshArguments' {

        It 'with no -IdentityFile and no -BindAddress, returns exactly this argument list (Test 1, regression lock)' {
            $arguments = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile ''

            # 260906-i2k/D-12 regression-lock update: TCPKeepAlive=yes now sits
            # immediately after ServerAliveCountMax=3. A legitimate lock update, not a
            # weakening -- every other element, and their exact order, is unchanged.
            $expected = @(
                '-N',
                '-p', 2222,
                '-o', 'ConnectTimeout=5',
                '-o', 'ExitOnForwardFailure=yes',
                '-o', 'ServerAliveInterval=5',
                '-o', 'ServerAliveCountMax=3',
                '-o', 'TCPKeepAlive=yes',
                '-o', 'StrictHostKeyChecking=accept-new',
                '-L', '127.0.0.1:9000:127.0.0.1:9000',
                'relay@203.0.113.20'
            )
            ($arguments -join '|') | Should -Be ($expected -join '|')
        }

        It '260906-i2k/D-13: ServerAliveInterval STAYS 5 and ServerAliveCountMax STAYS 3 in BOTH arms -- ~15s dead-tunnel detection, deliberately not relaxed to 10' {
            $withoutIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile ''
            $withIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile 'C:\key'

            foreach ($argumentSet in @($withoutIdentity, $withIdentity)) {
                $argumentSet -contains 'ServerAliveInterval=5' | Should -BeTrue
                $argumentSet -contains 'ServerAliveCountMax=3' | Should -BeTrue
                $argumentSet -contains 'TCPKeepAlive=yes' | Should -BeTrue
                # The value this task was asked to move TO must never appear: raising the
                # interval would triple detection latency (D-13).
                $argumentSet -contains 'ServerAliveInterval=10' | Should -BeFalse
            }
        }

        It '260906-i2k/D-12: TCPKeepAlive=yes sits immediately after ServerAliveCountMax=3 in both arms' {
            $withoutIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile ''
            $withIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile 'C:\key'

            foreach ($argumentSet in @($withoutIdentity, $withIdentity)) {
                $countMaxIndex = [array]::IndexOf($argumentSet, 'ServerAliveCountMax=3')
                $countMaxIndex | Should -BeGreaterOrEqual 0
                $argumentSet[$countMaxIndex + 1] | Should -Be '-o'
                $argumentSet[$countMaxIndex + 2] | Should -Be 'TCPKeepAlive=yes'
            }
        }

        It 'with -IdentityFile, additionally carries -i and the identity path, IdentitiesOnly=yes, BatchMode=yes, PreferredAuthentications=publickey (Test 2)' {
            $identityFilePath = 'H:\GaplessPortable\secrets\venue_ed25519'
            $arguments = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile $identityFilePath

            $identityFlagIndex = [array]::IndexOf($arguments, '-i')
            $identityFlagIndex | Should -BeGreaterOrEqual 0
            $arguments[$identityFlagIndex + 1] | Should -Be $identityFilePath

            $arguments -contains 'IdentitiesOnly=yes' | Should -BeTrue
            $arguments -contains 'BatchMode=yes' | Should -BeTrue
            $arguments -contains 'PreferredAuthentications=publickey' | Should -BeTrue
            # StrictHostKeyChecking=accept-new is UNCHANGED in both arms (T-g71-07).
            $arguments -contains 'StrictHostKeyChecking=accept-new' | Should -BeTrue
        }

        It 'has no built-in host, user or port' {
            $LocalPort, $RemotePort, $SshPort | Should -Be @(0, 0, 0)
            $VpsHost, $VpsUser | Should -Be @('', '')
        }

        It 'no argument in either arm mentions a bandwidth cap or any transport option (Test 4)' {
            $withoutIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile ''
            $withIdentity = Get-TcpRelayTunnelSshArguments -LocalPort 9000 -RemotePort 9000 -SshPort 2222 -VpsHost '203.0.113.20' -VpsUser 'relay' -IdentityFile 'C:\key'

            foreach ($argumentSet in @($withoutIdentity, $withIdentity)) {
                $joined = $argumentSet -join ' '
                $joined | Should -Not -Match 'maxbw'
                $joined | Should -Not -Match 'transtype'
                $joined | Should -Not -Match 'RELAY_HOST'
            }
        }
    }

    Context 'Started as a script (settings from .env)' {

        BeforeEach {
            $script:EnvFilePath = Join-Path $TestDrive "$([Guid]::NewGuid()).env"
            $script:TunnelLogPath = Join-Path $TestDrive "$([Guid]::NewGuid())/tunnel.log"

            function Invoke-TunnelScript([string[]] $ExtraArguments) {
                # A key that does not exist and a closed port: ssh itself fails at once.
                & (Get-Process -Id $PID).Path -NoProfile -File $script:TunnelScriptPath -SingleAttempt -EnvFilePath $script:EnvFilePath -LogFilePath $script:TunnelLogPath @ExtraArguments | Out-Null
                return $LASTEXITCODE
            }
        }

        It 'a task registered with host, user and key only connects, on the ports RELAY_PORT and PROBE_VPS_SSH_PORT give' {
            [System.IO.File]::WriteAllText($script:EnvFilePath, "RELAY_PORT=9000`nPROBE_VPS_SSH_PORT=1`nRELAY_PROTOCOL=tcp`n")
            Invoke-TunnelScript @('-VpsHost', '127.0.0.1', '-VpsUser', 'relay', '-IdentityFile', 'C:\keys\none') | Should -Be 255 -Because 'ssh itself ran and could not connect'

            $log = Get-Content -LiteralPath $script:TunnelLogPath -Raw
            $log | Should -Not -Match 'FATAL'
            $log | Should -Match '127\.0\.0\.1:9000:127\.0\.0\.1:9000 via ssh -p 1 relay@127\.0\.0\.1'
        }

        It 'without a key and without a password program: exits 1 and names the key line' {
            [System.IO.File]::WriteAllText($script:EnvFilePath, "TUNNEL_VPS_HOST=127.0.0.1`nTUNNEL_VPS_USER=relay`nTUNNEL_VPS_PORT=1`nTUNNEL_LOCAL_PORT=9000`nTUNNEL_REMOTE_PORT=9001`n")

            Invoke-TunnelScript @('-AskPassPath', (Join-Path $TestDrive 'no-such.cmd')) | Should -Be 1

            Get-Content -LiteralPath $script:TunnelLogPath -Raw | Should -Match 'TUNNEL_SSH_IDENTITY_FILE='
        }
    }

    Context 'Adapter binding: never fall back to the other adapter (2026-12-20 incident)' {

        BeforeEach {
            $LogFilePath = Join-Path $TestDrive 'tunnel.log'
            $VpsHost = '203.0.113.20'; $VpsUser = 'relay'; $SshPort = 2222; $LocalPort = 9000; $RemotePort = 9001
            $script:capturedArguments = $null
            Mock Invoke-TcpRelayTunnelSshProcess { $script:capturedArguments = $Arguments; 0 }
        }

        AfterEach {
            Remove-Item Env:\SSH_ASKPASS, Env:\SSH_ASKPASS_REQUIRE, Env:\DISPLAY -ErrorAction SilentlyContinue
        }

        It 'binds ssh to the IPv4 address of the configured adapter, asked for by its name' {
            $InterfaceAlias = 'Ethernet 2'
            Mock Get-NetIPAddress { [pscustomobject]@{ IPAddress = '192.0.2.37'; AddressState = 'Preferred' } }

            Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -SingleAttempt | Should -Be 0

            Should -Invoke Get-NetIPAddress -Times 1 -Exactly -ParameterFilter { $InterfaceAlias -eq 'Ethernet 2' -and $AddressFamily -eq 'IPv4' }
            $bindFlagIndex = [array]::IndexOf($script:capturedArguments, '-b')
            $bindFlagIndex | Should -BeGreaterOrEqual 0
            $script:capturedArguments[$bindFlagIndex + 1] | Should -Be '192.0.2.37'
        }

        It 'does not start ssh at all while the adapter has <Name>' -ForEach @(
            @{ Name = 'no address'; Address = $null }
            @{ Name = 'only a self-assigned address'; Address = [pscustomobject]@{ IPAddress = '169.254.10.1'; AddressState = 'Preferred' } }
            @{ Name = 'only a tentative address'; Address = [pscustomobject]@{ IPAddress = '192.0.2.37'; AddressState = 'Tentative' } }
        ) {
            $InterfaceAlias = 'Ethernet 2'
            $adapterAddress = $Address
            # Like the real cmdlet: no address means no output, not $null.
            Mock Get-NetIPAddress { if ($adapterAddress) { $adapterAddress } }

            Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -SingleAttempt | Should -Be 1

            Should -Invoke Invoke-TcpRelayTunnelSshProcess -Times 0 -Exactly
            Get-Content -LiteralPath $LogFilePath -Raw | Should -Match "'Ethernet 2' has no usable IPv4 address"
        }

        It 'refuses a wildcard adapter name' {
            { . $script:TunnelScriptPath -InterfaceAlias 'Ethernet*' } | Should -Throw -ExpectedMessage '*InterfaceAlias*'
        }

        It 'without a configured adapter, neither looks one up nor passes -b' {
            Mock Get-NetIPAddress { throw 'must not be called' }

            Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -SingleAttempt | Should -Be 0

            $script:capturedArguments -contains '-b' | Should -BeFalse
            Get-Content -LiteralPath $LogFilePath -Raw | Should -Match 'WARNING: no network adapter is configured'
        }
    }

    Context 'Start-TcpRelayTunnelLoop env-var behavior (Test 5)' {

        BeforeEach { $VpsHost = '203.0.113.20'; $VpsUser = 'relay'; $SshPort = 2222; $LocalPort = 9000; $RemotePort = 9001 }

        AfterEach {
            Remove-Item Env:\SSH_ASKPASS -ErrorAction SilentlyContinue
            Remove-Item Env:\SSH_ASKPASS_REQUIRE -ErrorAction SilentlyContinue
            Remove-Item Env:\DISPLAY -ErrorAction SilentlyContinue
        }

        It 'sets the askpass environment variables when -IdentityFile is absent (today behavior)' {
            Mock Invoke-TcpRelayTunnelSshProcess { 0 }
            Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -SingleAttempt | Out-Null

            $env:SSH_ASKPASS | Should -Not -BeNullOrEmpty
            $env:SSH_ASKPASS_REQUIRE | Should -Be 'force'
        }

        It 'does NOT set the askpass environment variables when -IdentityFile is supplied' {
            Mock Invoke-TcpRelayTunnelSshProcess { 0 }
            Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -IdentityFile 'C:\key\venue_ed25519' -SingleAttempt | Out-Null

            $env:SSH_ASKPASS | Should -BeNullOrEmpty
            $env:SSH_ASKPASS_REQUIRE | Should -BeNullOrEmpty
        }
    }

    Context '-SingleAttempt (Test 6)' {

        BeforeEach { $VpsHost = '203.0.113.20'; $VpsUser = 'relay'; $SshPort = 2222; $LocalPort = 9000; $RemotePort = 9001 }

        It 'performs exactly one ssh invocation and returns its exit code without sleeping or looping' {
            Mock Invoke-TcpRelayTunnelSshProcess { 42 }
            Mock Start-Sleep { }

            $exitCode = Start-TcpRelayTunnelLoop -SshExecutablePath 'C:\fake\ssh.exe' -SingleAttempt

            $exitCode | Should -Be 42
            Should -Invoke Invoke-TcpRelayTunnelSshProcess -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 0 -Exactly
        }
    }

    Context 'Get-SshStandardErrorTail (260906-i2k/D-14)' {

        It 'a missing file returns an empty string, never $null and never a throw' {
            $missingPath = Join-Path $TestDrive 'no-such-stderr.log'

            $tail = Get-SshStandardErrorTail -StandardErrorPath $missingPath

            $tail | Should -Be ''
        }

        It 'an empty file returns an empty string' {
            $emptyPath = Join-Path $TestDrive 'empty-stderr.log'
            Set-Content -LiteralPath $emptyPath -Value ''

            Get-SshStandardErrorTail -StandardErrorPath $emptyPath | Should -Be ''
        }

        It 'a whitespace-only file returns an empty string -- blank lines are never a diagnostic' {
            $whitespacePath = Join-Path $TestDrive 'whitespace-stderr.log'
            Set-Content -LiteralPath $whitespacePath -Value @('', '   ', "`t")

            Get-SshStandardErrorTail -StandardErrorPath $whitespacePath | Should -Be ''
        }

        It 'a multi-line file returns the LAST three non-empty lines on ONE physical line' {
            $multiLinePath = Join-Path $TestDrive 'multi-stderr.log'
            Set-Content -LiteralPath $multiLinePath -Value @('first', '', 'second', 'third', '   ', 'fourth', 'fifth')

            $tail = Get-SshStandardErrorTail -StandardErrorPath $multiLinePath

            $tail | Should -Be 'third | fourth | fifth'
            $tail | Should -Not -Match "`n"
        }

        It 'MaxLines is honoured' {
            $multiLinePath = Join-Path $TestDrive 'multi-stderr-maxlines.log'
            Set-Content -LiteralPath $multiLinePath -Value @('alpha', 'beta', 'gamma')

            Get-SshStandardErrorTail -StandardErrorPath $multiLinePath -MaxLines 1 | Should -Be 'gamma'
        }
    }

    Context 'Format-TunnelExitLogLine (260906-i2k/D-14)' {

        It 'without a stderr tail, reproduces the pre-existing reconnect line verbatim' {
            Format-TunnelExitLogLine -ExitCode 255 -StandardErrorTail '' -Continuation 'reconnecting in 2s' |
                Should -Be 'ssh exited with code 255 -- reconnecting in 2s'
        }

        It 'without a stderr tail, reproduces the pre-existing single-attempt line verbatim' {
            Format-TunnelExitLogLine -ExitCode 0 -StandardErrorTail '' -Continuation 'single attempt, not retrying' |
                Should -Be 'ssh exited with code 0 -- single attempt, not retrying'
        }

        It 'with a stderr tail, inserts a parenthesised fragment BEFORE the -- and keeps the continuation verbatim' {
            $line = Format-TunnelExitLogLine -ExitCode 255 -StandardErrorTail 'kex_exchange_identification: read: Connection reset' -Continuation 'reconnecting in 2s'

            $line | Should -Be 'ssh exited with code 255 (stderr: kex_exchange_identification: read: Connection reset) -- reconnecting in 2s'
        }

        It 'always names the exit code, whatever the tail' {
            foreach ($tail in @('', 'boom')) {
                Format-TunnelExitLogLine -ExitCode 137 -StandardErrorTail $tail -Continuation 'reconnecting in 2s' |
                    Should -Match 'ssh exited with code 137'
            }
        }
    }

    Context 'Invoke-TcpRelayTunnelSshProcess -StandardErrorPath (260906-i2k/D-14)' {

        It 'returns the real exit code as an int and leaves the process stderr in the named file' {
            # The running pwsh stands in for ssh: a real external process that writes to
            # its error stream and exits non-zero, exercising the redirection for real
            # rather than through a mock.
            $pwshPath = (Get-Process -Id $PID).Path
            $standardErrorPath = Join-Path $TestDrive 'ssh-stderr-capture.log'

            $exitCode = Invoke-TcpRelayTunnelSshProcess -SshExecutablePath $pwshPath `
                -Arguments @('-NoProfile', '-Command', '[Console]::Error.WriteLine("MARKER-tunnel-died"); exit 255') `
                -StandardErrorPath $standardErrorPath

            $exitCode | Should -Be 255
            $exitCode | Should -BeOfType [int]
            (Get-Content -LiteralPath $standardErrorPath -Raw) | Should -Match 'MARKER-tunnel-died'
        }

        It 'the captured stderr flows through Get-SshStandardErrorTail into the log line' {
            $pwshPath = (Get-Process -Id $PID).Path
            $standardErrorPath = Join-Path $TestDrive 'ssh-stderr-endtoend.log'

            $exitCode = Invoke-TcpRelayTunnelSshProcess -SshExecutablePath $pwshPath `
                -Arguments @('-NoProfile', '-Command', '[Console]::Error.WriteLine("MARKER-endtoend"); exit 255') `
                -StandardErrorPath $standardErrorPath

            $line = Format-TunnelExitLogLine -ExitCode $exitCode `
                -StandardErrorTail (Get-SshStandardErrorTail -StandardErrorPath $standardErrorPath) `
                -Continuation 'reconnecting in 2s'

            $line | Should -Match 'ssh exited with code 255'
            $line | Should -Match 'MARKER-endtoend'
            $line | Should -Match 'reconnecting in 2s$'
        }
    }
}
