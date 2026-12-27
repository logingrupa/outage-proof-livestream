<#
.SYNOPSIS
Operator command: stop streaming.

Flips the control flag to 'stopped'. The supervisor sees it on its next poll and
stops relaunching the pusher -- including mid-crash-loop, which is exactly when an
operator most needs a stop to be obeyed. Phase 5's dashboard Stop button writes this
same flag through this same module.

-Now is the dashboard's Stop now: with RELAY_PROTOCOL=confirmed both YouTube channels stop
within seconds and what is still buffered is not played. With the older transports it is an
ordinary stop.

This does NOT kill a pusher that is currently running: it withdraws the permission to
(re)launch, so the current run finishes on its own terms rather than being cut off
mid-write to a live audience. Safe to run twice.
#>

[CmdletBinding()]
param([switch] $Now)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'lib/Logging.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'lib/ControlFlag.psm1') -Force

Set-LogDirectory -Path (Join-Path $PSScriptRoot 'state/logs')

$controlFilePath = Get-PusherControlFilePath -ScriptRoot $PSScriptRoot
if ($Now) {
    Set-PusherDesiredState -ControlFilePath $controlFilePath -DesiredState 'stopped-now'
    Write-Log -Level Warning -Message 'Operator pressed Stop now -- the pusher log says when the VPS has confirmed that YouTube stops.'
    return
}
Request-PusherFinish -ControlFilePath $controlFilePath
Write-Log -Level Info -Message 'Operator stopped streaming -- what is recorded is still sent, then the pusher ends on its own terms.'
