<#
.SYNOPSIS
Serves the real dashboard/ files with one tests/fixtures/delivery/<Fixture>.json as the
answer of /api/stats, so the page can be viewed without a pusher or the live dashboard.
Buttons do nothing: every POST is refused. Ctrl+C ends it.

.EXAMPLE
pwsh -File tests/Show-DashboardFixture.ps1 -Fixture network-down
#>
[CmdletBinding()]
param(
    [ValidateSet('normal', 'network-down', 'catching-up', 'buffer-empty', 'channel-down', 'unknown', 'starting', 'finished')]
    [string] $Fixture = 'normal',

    # 0 picks a free port.
    [int] $Port = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repositoryRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repositoryRoot 'lib/Dashboard.psm1')

function Get-FreePort {
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    try { return $probe.LocalEndpoint.Port } finally { $probe.Stop() }
}

function Get-FixtureAnswer {
    <#
    .SYNOPSIS
    The answer for one request: StatusCode, ContentType and Bytes.
    #>
    param($Request)

    $json = switch ("$($Request.HttpMethod) $($Request.Url.AbsolutePath)") {
        'GET /api/stats' { Get-Content -LiteralPath (Join-Path $PSScriptRoot "fixtures/delivery/$Fixture.json") -Raw }
        'GET /api/config' { '{"RelayProtocol":"confirmed","SendCeilingBytesPerSecond":5000000,"CatchUpMultiplier":1.5,"AutoPickupEnabled":false,"ReconnectChannels":["lv","ru"]}' }
        'GET /api/recordings' { '[]' }
    }
    if ($json) {
        return @{ StatusCode = 200; ContentType = 'application/json'; Bytes = [System.Text.Encoding]::UTF8.GetBytes($json) }
    }
    if ($Request.HttpMethod -ne 'GET') {
        return @{ StatusCode = 403; ContentType = 'application/json'; Bytes = [System.Text.Encoding]::UTF8.GetBytes('{"error":"this is only a preview"}') }
    }

    $filePath = Resolve-DashboardStaticPath -RequestPath $Request.Url.AbsolutePath -DashboardRootPath (Join-Path $repositoryRoot 'dashboard')
    if (-not $filePath -or -not [System.IO.File]::Exists($filePath)) {
        return @{ StatusCode = 404; ContentType = 'text/plain'; Bytes = [byte[]] @() }
    }
    return @{ StatusCode = 200; ContentType = (Get-DashboardContentType -Path $filePath); Bytes = [System.IO.File]::ReadAllBytes($filePath) }
}

$servedPort = if ($Port -eq 0) { Get-FreePort } else { $Port }
$listener = Start-DashboardListener -DashboardPort $servedPort
try {
    Write-Host "Showing '$Fixture' at http://localhost:$servedPort/ (Ctrl+C ends it)"
    while ($true) {
        $contextTask = $listener.GetContextAsync()
        # A plain wait would ignore Ctrl+C.
        while (-not $contextTask.Wait(200)) { }
        $response = $contextTask.Result.Response
        try {
            $answer = Get-FixtureAnswer -Request $contextTask.Result.Request
            $response.StatusCode = $answer.StatusCode
            $response.ContentType = $answer.ContentType
            $response.OutputStream.Write($answer.Bytes, 0, $answer.Bytes.Length)
            $response.Close()
        } catch [System.Net.HttpListenerException] {
            # The browser closed the connection; the next request is served as usual.
            $response.Abort()
        }
    }
} finally {
    Stop-DashboardListener -Listener $listener
}
