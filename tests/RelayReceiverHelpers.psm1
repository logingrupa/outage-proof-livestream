# RelayReceiverHelpers.psm1
# A port on this PC that is verified free. TestHelpers.psm1 re-exports it.
#
# Exports: Get-FreeRelayPort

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
    A port nothing listens on, over UDP or TCP, below the range Windows hands out by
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

Export-ModuleMember -Function Get-FreeRelayPort
