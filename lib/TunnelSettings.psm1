# TunnelSettings.psm1
# The one place that reads and checks where the ssh tunnel goes. tools/bin/tcp-relay-tunnel.ps1
# uses it when it starts, install.ps1 -RegisterTunnel before it registers the task, so both
# refuse the same mistakes with the same words.
#
# Only the host and the user must be given: every relay server is somebody's own. The ports
# follow from settings that exist anyway. The values end up on the command line of an ssh that
# runs as SYSTEM, hence the strict checks.
#
# Exports: Read-TunnelSettings

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Config.psm1')

# What must be set, in the order the .env lines are printed when it is not.
$script:RequiredSettings = @(
    @{ Name = 'VpsHost';    EnvKey = 'TUNNEL_VPS_HOST';    Example = '<address of your relay server>' }
    @{ Name = 'VpsUser';    EnvKey = 'TUNNEL_VPS_USER';    Example = '<ssh user on the relay server>' }
)

function Assert-HostOrUserName {
    <#
    .SYNOPSIS
    Private: throws unless Value is a plain host or user name. A space would separate
    arguments and a leading '-' would be an ssh option. The value is not repeated, so a
    hostile one cannot reach the log. \z and not $, which also matches before a line feed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $EnvKey,
        [Parameter(Mandatory)] [string] $Value
    )

    if ($Value -match '^[A-Za-z0-9][A-Za-z0-9._-]*\z') { return }
    throw "$EnvKey is not a plain host or user name (letters, digits, '.', '_' and '-' only, starting with a letter or digit)"
}

function Assert-TcpPort {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $EnvKey,
        [Parameter(Mandatory)] [int] $Value
    )

    if ($Value -ge 1 -and $Value -le 65535) { return }
    throw "$EnvKey '$Value' is not a port number (1-65535)"
}

function Assert-IdentityFilePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Value)

    if (-not $Value) { return }
    if ($Value -match '["\r\n]' -or $Value.EndsWith('\') -or $Value.StartsWith('-')) {
        throw "TUNNEL_SSH_IDENTITY_FILE must be a file path without double quotes or line breaks, not starting with '-' and not ending with a backslash"
    }
}

function Assert-InterfaceAlias {
    <#
    .SYNOPSIS
    Private: throws unless Value is blank or a plain adapter name. Wildcards are refused
    because the tunnel looks the name up, and '*' would match every other adapter too.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Value)

    if (-not $Value) { return }
    if ($Value -match '^[\p{L}\p{Nd}]([\p{L}\p{Nd} ._()#-]*[\p{L}\p{Nd}._()#-])?\z') { return }
    throw 'TUNNEL_INTERFACE_ALIAS is not a plain network adapter name (letters, digits, spaces and . _ - ( ) # only, starting with a letter or digit)'
}

function Assert-RequiredSettingsPresent {
    <#
    .SYNOPSIS
    Private: throws one message with the exact .env line for everything that is missing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Settings,
        [Parameter(Mandatory)] [string] $EnvFilePath
    )

    $missingLines = @($script:RequiredSettings | Where-Object { -not $Settings.($_.Name) } | ForEach-Object { "$($_.EnvKey)=$($_.Example)" })
    if ($missingLines.Count -eq 0) { return }
    throw "The tunnel is not configured. Add to '$EnvFilePath':`n$($missingLines -join "`n")"
}

function Get-FirstNonZero {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] [int[]] $Values)

    return [int] ($Values | Where-Object { $_ -ne 0 } | Select-Object -First 1)
}

function Read-TunnelSettings {
    <#
    .SYNOPSIS
    The checked tunnel settings from the .env at EnvFilePath. Overrides holds values given on
    a command line; a blank or 0 there means "not given". Throws, naming the .env key, on a
    missing or invalid value.

    Ports without a line of their own: ssh uses the port of the VPS health check (22 when that
    is not set either), and both ends of the tunnel use RELAY_PORT.

    .OUTPUTS
    PSCustomObject: VpsHost, VpsUser, SshPort, LocalPort, RemotePort, IdentityFile,
    InterfaceAlias (both may be blank).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $EnvFilePath,
        [hashtable] $Overrides = @{}
    )

    $config = Read-PusherConfig -Path $EnvFilePath
    $settings = [pscustomobject]@{
        VpsHost        = $config.TunnelVpsHost
        VpsUser        = $config.TunnelVpsUser
        SshPort        = Get-FirstNonZero $config.TunnelVpsPort, $config.ProbeVpsSshPort
        LocalPort      = Get-FirstNonZero $config.TunnelLocalPort, $config.RelayPort
        RemotePort     = Get-FirstNonZero $config.TunnelRemotePort, $config.RelayPort
        IdentityFile   = $config.TunnelSshIdentityFile
        InterfaceAlias = $config.TunnelInterfaceAlias
    }
    foreach ($settingName in @($Overrides.Keys | Where-Object { $Overrides[$_] })) { $settings.$settingName = $Overrides[$settingName] }

    Assert-RequiredSettingsPresent -Settings $settings -EnvFilePath $EnvFilePath
    Assert-HostOrUserName -EnvKey 'TUNNEL_VPS_HOST' -Value $settings.VpsHost
    Assert-HostOrUserName -EnvKey 'TUNNEL_VPS_USER' -Value $settings.VpsUser
    Assert-TcpPort -EnvKey 'TUNNEL_VPS_PORT' -Value $settings.SshPort
    Assert-TcpPort -EnvKey 'TUNNEL_LOCAL_PORT' -Value $settings.LocalPort
    Assert-TcpPort -EnvKey 'TUNNEL_REMOTE_PORT' -Value $settings.RemotePort
    Assert-IdentityFilePath -Value $settings.IdentityFile
    Assert-InterfaceAlias -Value $settings.InterfaceAlias
    return $settings
}

Export-ModuleMember -Function Read-TunnelSettings
