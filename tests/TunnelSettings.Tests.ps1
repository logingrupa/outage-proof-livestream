# TunnelSettings.Tests.ps1
# Unit tests for lib/TunnelSettings.psm1. Every test writes its own .env in $TestDrive; the
# operator's file is never read. Addresses are documentation addresses (RFC 5737).

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../lib/TunnelSettings.psm1') -Force
}

Describe 'Read-TunnelSettings' -Tag 'Quick' {

    BeforeEach {
        $script:EnvFilePath = Join-Path $TestDrive "$([Guid]::NewGuid()).env"
        $script:Lines = [ordered]@{
            TUNNEL_VPS_HOST = '203.0.113.20'; TUNNEL_VPS_USER = 'relay'; TUNNEL_VPS_PORT = '22'
            TUNNEL_LOCAL_PORT = '9000'; TUNNEL_REMOTE_PORT = '9001'
        }

        function Save-Lines { [System.IO.File]::WriteAllLines($script:EnvFilePath, [string[]] @($script:Lines.Keys | ForEach-Object { "$_=$($script:Lines[$_])" })) }
    }

    It 'returns the configured values, with a blank key file and adapter when those are absent' {
        Save-Lines
        $settings = Read-TunnelSettings -EnvFilePath $script:EnvFilePath

        $settings.VpsHost | Should -BeExactly '203.0.113.20'
        $settings.VpsUser | Should -BeExactly 'relay'
        $settings.SshPort | Should -Be 22
        $settings.LocalPort | Should -Be 9000
        $settings.RemotePort | Should -Be 9001
        $settings.IdentityFile | Should -BeExactly ''
        $settings.InterfaceAlias | Should -BeExactly ''
    }

    It 'takes what the command line gives and the rest from .env, like a task registered before the ports moved to .env' {
        Save-Lines
        $settings = Read-TunnelSettings -EnvFilePath $script:EnvFilePath -Overrides @{ VpsHost = '203.0.113.99'; VpsUser = ''; SshPort = 0; IdentityFile = 'C:\my keys\tunnel' }

        $settings.VpsHost | Should -BeExactly '203.0.113.99'
        $settings.VpsUser | Should -BeExactly 'relay'
        $settings.SshPort | Should -Be 22
        $settings.IdentityFile | Should -BeExactly 'C:\my keys\tunnel'
    }

    It 'needs only the host and the user: the ports follow from RELAY_PORT and PROBE_VPS_SSH_PORT' {
        $script:Lines = [ordered]@{ TUNNEL_VPS_HOST = '203.0.113.20'; TUNNEL_VPS_USER = 'relay'; RELAY_PORT = '9000'; PROBE_VPS_SSH_PORT = '2222' }
        Save-Lines
        $settings = Read-TunnelSettings -EnvFilePath $script:EnvFilePath

        $settings.SshPort | Should -Be 2222
        $settings.LocalPort | Should -Be 9000
        $settings.RemotePort | Should -Be 9000
    }

    It 'names the host and the user when there is no .env at all' {
        $message = try { Read-TunnelSettings -EnvFilePath $script:EnvFilePath } catch { $_.Exception.Message }

        @($message -split "`n" | Where-Object { $_ -match '^TUNNEL_' } | ForEach-Object { ($_ -split '=')[0] }) | Should -Be @('TUNNEL_VPS_HOST', 'TUNNEL_VPS_USER')
    }

    It 'refuses <EnvKey> when it <Name>' -ForEach @(
        @{ EnvKey = 'TUNNEL_VPS_HOST'; Name = 'contains a space'; Value = 'vps.example.com -Evil' }
        @{ EnvKey = 'TUNNEL_VPS_HOST'; Name = 'starts with a dash'; Value = '-oProxyCommand=calc' }
        @{ EnvKey = 'TUNNEL_VPS_HOST'; Name = 'contains a semicolon'; Value = 'vps.example.com;calc' }
        @{ EnvKey = 'TUNNEL_VPS_USER'; Name = 'contains @'; Value = 'relay@evil' }
        @{ EnvKey = 'TUNNEL_VPS_PORT'; Name = 'is too large'; Value = '70000' }
        @{ EnvKey = 'TUNNEL_SSH_IDENTITY_FILE'; Name = 'contains a double quote'; Value = 'C:\keys\a"b' }
        @{ EnvKey = 'TUNNEL_SSH_IDENTITY_FILE'; Name = 'ends with a backslash'; Value = 'C:\keys\' }
        @{ EnvKey = 'TUNNEL_SSH_IDENTITY_FILE'; Name = 'starts with a dash'; Value = '-OutFile' }
        @{ EnvKey = 'TUNNEL_INTERFACE_ALIAS'; Name = 'has a wildcard'; Value = 'Ethernet*' }
        @{ EnvKey = 'TUNNEL_INTERFACE_ALIAS'; Name = 'starts with a dash'; Value = '-SingleAttempt' }
    ) {
        $script:Lines[$EnvKey] = $Value
        Save-Lines

        { Read-TunnelSettings -EnvFilePath $script:EnvFilePath } | Should -Throw -ExpectedMessage "*$EnvKey*"
    }

    It 'refuses a line break smuggled in on the command line' {
        Save-Lines

        { Read-TunnelSettings -EnvFilePath $script:EnvFilePath -Overrides @{ VpsHost = "vps.example.com`n" } } | Should -Throw -ExpectedMessage '*TUNNEL_VPS_HOST*'
        { Read-TunnelSettings -EnvFilePath $script:EnvFilePath -Overrides @{ InterfaceAlias = "Ethernet 2`n" } } | Should -Throw -ExpectedMessage '*TUNNEL_INTERFACE_ALIAS*'
    }
}
