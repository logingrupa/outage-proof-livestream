# ConfirmedDelivery.psm1
# Sole owner of the TCP socket for RELAY_PROTOCOL=confirmed. Speaks the line protocol of
# docs/confirmed-delivery-plan.md: HELLO/OFFSET/ACK for the upload, FINISH and STOP as short
# connections of their own. It knows nothing about files, pacing or retries.
#
# Nothing here blocks the caller's loop for long: connecting, reading and writing are tasks
# that Update-DeliveryConfirmation polls. Exactly one ReadAsync and one WriteAsync are
# outstanding at a time. A connection that failed stays failed; the caller closes it and
# opens a new one.
#
# Through `ssh -L` a connect and a write succeed as soon as the LOCAL ssh accepts them. Only
# OFFSET and ACK prove that the VPS has bytes.
#
# Exports: Connect-DeliverySession, Update-DeliveryConfirmation, Test-DeliverySessionReady,
#          Send-DeliveryChunk, Close-DeliverySession, Start-DeliveryFinish,
#          Start-DeliveryStop, Receive-DeliveryAnswer

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Clock.psm1')

# Room for an ACK with four channels.
$script:MaximumLineLengthBytes = 256
$script:ReadBufferSizeBytes = 4096
$script:OffsetPattern = '^OFFSET (\d{1,18})\z'
$script:AcknowledgementPattern = '^ACK (\d{1,18})(?: ([a-z0-9]{1,12})=(\d{1,18}):(sending|waiting|down)){1,4}\z'

function New-DeliveryConnection {
    <#
    .SYNOPSIS
    Private: starts connecting and remembers the first line to send once connected.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $FirstLine
    )

    $client = [System.Net.Sockets.TcpClient]::new()
    $client.NoDelay = $true
    return [pscustomobject]@{
        Client      = $client
        ConnectTask = $client.ConnectAsync($HostName, $Port)
        Stream      = $null
        FirstLine   = $FirstLine
        ReadBuffer  = [byte[]]::new($script:ReadBufferSizeBytes)
        ReadTask    = $null
        SendTask    = $null
        PartialLine = ''
        FaultReason = $null
    }
}

function Set-DeliveryConnectionFault {
    <#
    .SYNOPSIS
    Private: records the first reason a connection failed; later ones are consequences.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)] [string] $Reason
    )

    if ($null -eq $Connection.FaultReason) { $Connection.FaultReason = $Reason }
}

function Open-DeliveryStream {
    <#
    .SYNOPSIS
    Private: once the connect task has completed, sends the first line and starts reading.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Connection)

    if ($null -ne $Connection.Stream -or -not $Connection.ConnectTask.IsCompleted) { return }

    try {
        $Connection.ConnectTask.GetAwaiter().GetResult() | Out-Null
        $Connection.Stream = $Connection.Client.GetStream()
        $firstLineBytes = [System.Text.Encoding]::ASCII.GetBytes("$($Connection.FirstLine)`n")
        $Connection.SendTask = $Connection.Stream.WriteAsync($firstLineBytes, 0, $firstLineBytes.Length)
        $Connection.ReadTask = $Connection.Stream.ReadAsync($Connection.ReadBuffer, 0, $Connection.ReadBuffer.Length)
    } catch {
        Set-DeliveryConnectionFault -Connection $Connection -Reason "could not connect: $($_.Exception.Message)"
    }
}

function Split-DeliveryText {
    <#
    .SYNOPSIS
    Private: appends Text to the unfinished line and returns every completed line. A line
    longer than the protocol allows is a fault, so a wrong peer cannot grow the buffer.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)] [string] $Text
    )

    $parts = "$($Connection.PartialLine)$Text".Split("`n")
    $Connection.PartialLine = $parts[-1]
    if (($parts | Measure-Object -Property Length -Maximum).Maximum -ge $script:MaximumLineLengthBytes) {
        Set-DeliveryConnectionFault -Connection $Connection -Reason "the relay sent a line longer than $script:MaximumLineLengthBytes bytes"
        return , [string[]] @()
    }
    if ($parts.Count -eq 1) { return , [string[]] @() }
    return , [string[]] $parts[0..($parts.Count - 2)]
}

function Complete-DeliveryRead {
    <#
    .SYNOPSIS
    Private: takes the bytes of a completed read, starts the next one and returns the lines
    that are now whole.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] $Connection)

    try {
        $receivedByteCount = $Connection.ReadTask.GetAwaiter().GetResult()
        if ($receivedByteCount -eq 0) { throw 'the relay closed the connection' }
        $receivedText = [System.Text.Encoding]::ASCII.GetString($Connection.ReadBuffer, 0, $receivedByteCount)
        $Connection.ReadTask = $Connection.Stream.ReadAsync($Connection.ReadBuffer, 0, $Connection.ReadBuffer.Length)
        return , (Split-DeliveryText -Connection $Connection -Text $receivedText)
    } catch {
        Set-DeliveryConnectionFault -Connection $Connection -Reason "reading failed: $($_.Exception.Message)"
        return , [string[]] @()
    }
}

function Receive-DeliveryLines {
    <#
    .SYNOPSIS
    Private: advances the connection and returns every whole line that has arrived, without
    waiting. Lines received before a disconnect are still returned with the fault set, so an
    ERROR line followed by a close is not lost.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] $Connection)

    $lines = [System.Collections.Generic.List[string]]::new()
    Open-DeliveryStream -Connection $Connection

    while ($null -eq $Connection.FaultReason -and $null -ne $Connection.ReadTask -and $Connection.ReadTask.IsCompleted) {
        $lines.AddRange((Complete-DeliveryRead -Connection $Connection))
    }

    if ($null -ne $Connection.SendTask -and $Connection.SendTask.IsFaulted) {
        Set-DeliveryConnectionFault -Connection $Connection -Reason "sending failed: $($Connection.SendTask.Exception.InnerException.Message)"
    }
    return , $lines.ToArray()
}

function Connect-DeliverySession {
    <#
    .SYNOPSIS
    Starts an upload session for SegmentId and returns at once. The session is usable when
    Update-DeliveryConfirmation has seen the OFFSET answer (Test-DeliverySessionReady).

    .OUTPUTS
    Session object. The caller may read: SegmentId, RelayOffset ($null until OFFSET), SentBytes,
    ConfirmedBytes, LastAcknowledgementEpochSeconds, Channels, RelayError, FaultReason (on
    .Connection). All byte counts are relative to the segment base.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $SegmentId,
        [double] $SilenceTimeoutSeconds = 15.0
    )

    return [pscustomobject]@{
        Connection                      = New-DeliveryConnection -HostName $HostName -Port $Port -FirstLine "HELLO 1 $SegmentId"
        SegmentId                       = $SegmentId
        SilenceTimeoutSeconds           = $SilenceTimeoutSeconds
        LastAnswerEpochSeconds          = Get-MonotonicSeconds
        RelayOffset                     = $null
        SentBytes                       = [long] 0
        ConfirmedBytes                  = [long] 0
        LastAcknowledgementEpochSeconds = $null
        Channels                        = $null
        RelayError                      = $null
    }
}

function Set-DeliveryOffset {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Session,
        [Parameter(Mandatory)] [long] $OffsetBytes
    )

    $Session.RelayOffset = $OffsetBytes
    $Session.SentBytes = $OffsetBytes
    $Session.ConfirmedBytes = $OffsetBytes
}

function ConvertTo-ChannelReport {
    <#
    .SYNOPSIS
    Private, pure: the channels of a matched ACK line in the order the relay sent them.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)] [System.Text.RegularExpressions.GroupCollection] $Fields)

    $channels = [ordered]@{}
    foreach ($index in 0..($Fields[2].Captures.Count - 1)) {
        $channels[$Fields[2].Captures[$index].Value] = [ordered]@{
            bufferedBytes = [long] $Fields[3].Captures[$index].Value
            state         = $Fields[4].Captures[$index].Value
        }
    }
    return $channels
}

function Set-DeliveryAcknowledgement {
    <#
    .SYNOPSIS
    Private: accepts one ACK, or fails the session when it goes backwards or beyond the bytes
    sent. Such a number cannot be trusted, and trusting it could skip bytes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Session,
        [Parameter(Mandatory)] [System.Text.RegularExpressions.GroupCollection] $Fields
    )

    $acknowledgedBytes = [long] $Fields[1].Value
    if ($acknowledgedBytes -lt $Session.ConfirmedBytes -or $acknowledgedBytes -gt $Session.SentBytes) {
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "the relay acknowledged $acknowledgedBytes bytes, outside $($Session.ConfirmedBytes) (confirmed) to $($Session.SentBytes) (sent)"
        return
    }

    $Session.ConfirmedBytes = $acknowledgedBytes
    $Session.LastAcknowledgementEpochSeconds = $Session.LastAnswerEpochSeconds
    $Session.Channels = ConvertTo-ChannelReport -Fields $Fields
}

function Update-DeliveryFromLine {
    <#
    .SYNOPSIS
    Private: applies one received line to the session. Only a line that is valid at this
    point counts as an answer; anything else fails the session.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Session,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Line
    )

    if ($Line.StartsWith('ERROR ', [System.StringComparison]::Ordinal)) {
        $Session.RelayError = $Line.Substring('ERROR '.Length)
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "the relay refused: $($Session.RelayError)"
        return
    }

    $isWaitingForOffset = $null -eq $Session.RelayOffset
    $expectedPattern = if ($isWaitingForOffset) { $script:OffsetPattern } else { $script:AcknowledgementPattern }
    $lineMatch = [regex]::Match($Line, $expectedPattern)
    if (-not $lineMatch.Success) {
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "unexpected answer from the relay: '$Line'"
        return
    }

    $Session.LastAnswerEpochSeconds = Get-MonotonicSeconds
    if ($isWaitingForOffset) {
        Set-DeliveryOffset -Session $Session -OffsetBytes ([long] $lineMatch.Groups[1].Value)
        return
    }
    if (@($lineMatch.Groups[2].Captures.Value | Select-Object -Unique).Count -ne $lineMatch.Groups[2].Captures.Count) {
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "the relay named a channel twice: '$Line'"
        return
    }
    Set-DeliveryAcknowledgement -Session $Session -Fields $lineMatch.Groups
}

function Update-DeliveryConfirmation {
    <#
    .SYNOPSIS
    Polls the session without waiting: applies every answer that has arrived, then checks for
    silence. Answers are applied first so that a paused PC does not mistake its own pause for
    a silent relay.

    .OUTPUTS
    Bool: $true while the session is usable, $false once it has failed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Session)

    foreach ($line in (Receive-DeliveryLines -Connection $Session.Connection)) {
        Update-DeliveryFromLine -Session $Session -Line $line
    }

    if (((Get-MonotonicSeconds) - $Session.LastAnswerEpochSeconds) -ge $Session.SilenceTimeoutSeconds) {
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "no answer from the relay for $($Session.SilenceTimeoutSeconds) s"
    }
    return $null -eq $Session.Connection.FaultReason
}

function Test-DeliverySessionReady {
    <#
    .SYNOPSIS
    $true when the next chunk may be sent: OFFSET received, no failure, previous send done.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Session)

    if ($null -eq $Session.RelayOffset -or $null -ne $Session.Connection.FaultReason) { return $false }
    return $Session.Connection.SendTask.IsCompleted
}

function Send-DeliveryChunk {
    <#
    .SYNOPSIS
    Hands Bytes to the socket and waits at most TimeoutMilliseconds for it to take them. A
    slow send carries on in the background; Test-DeliverySessionReady is $false until it is
    done. SentBytes counts the chunk at once, because an ACK for it can arrive before the
    send reports completion.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Session,
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [int] $TimeoutMilliseconds = 200
    )

    if (-not (Test-DeliverySessionReady -Session $Session)) { throw 'Send-DeliveryChunk called on a session that is not ready' }

    try {
        $Session.Connection.SendTask = $Session.Connection.Stream.WriteAsync($Bytes, 0, $Bytes.Length)
        $Session.SentBytes += $Bytes.Length
        $Session.Connection.SendTask.Wait($TimeoutMilliseconds) | Out-Null
    } catch {
        Set-DeliveryConnectionFault -Connection $Session.Connection -Reason "sending failed: $($_.Exception.GetBaseException().Message)"
    }
}

function Close-DeliverySession {
    [CmdletBinding()]
    param([AllowNull()] $Session)

    if ($null -eq $Session) { return }
    $Session.Connection.Client.Dispose()
}

function Start-DeliveryCommand {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $CommandLine,
        [Parameter(Mandatory)] [double] $TimeoutSeconds
    )

    return [pscustomobject]@{
        Connection           = New-DeliveryConnection -HostName $HostName -Port $Port -FirstLine $CommandLine
        TimeoutSeconds       = $TimeoutSeconds
        DeadlineEpochSeconds = (Get-MonotonicSeconds) + $TimeoutSeconds
    }
}

function Start-DeliveryFinish {
    <#
    .SYNOPSIS
    Tells the relay, on a connection of its own, that the segment is complete at LengthBytes.
    Returns at once; Receive-DeliveryAnswer gives the answer.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $SegmentId,
        [Parameter(Mandatory)] [long] $LengthBytes,
        [double] $TimeoutSeconds = 15.0
    )

    return Start-DeliveryCommand -HostName $HostName -Port $Port -CommandLine "FINISH 1 $SegmentId $LengthBytes" -TimeoutSeconds $TimeoutSeconds
}

function Start-DeliveryStop {
    <#
    .SYNOPSIS
    Tells the relay that YouTube must not play the rest. Used like Start-DeliveryFinish.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $SegmentId,
        [double] $TimeoutSeconds = 5.0
    )

    return Start-DeliveryCommand -HostName $HostName -Port $Port -CommandLine "STOP 1 $SegmentId" -TimeoutSeconds $TimeoutSeconds
}

function Resolve-DeliveryAnswer {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Command)

    $answer = (Receive-DeliveryLines -Connection $Command.Connection) | Select-Object -First 1
    if ($answer -ceq 'OK') { return [pscustomobject]@{ Outcome = 'OK'; Reason = '' } }
    if ($answer -cmatch '^ERROR (.+)\z') { return [pscustomobject]@{ Outcome = 'ERROR'; Reason = $Matches[1] } }
    if ($null -ne $answer) { return [pscustomobject]@{ Outcome = 'ERROR'; Reason = "unexpected answer '$answer'" } }
    if ($Command.Connection.FaultReason) { return [pscustomobject]@{ Outcome = 'Unreachable'; Reason = $Command.Connection.FaultReason } }
    if ((Get-MonotonicSeconds) -lt $Command.DeadlineEpochSeconds) { return $null }
    return [pscustomobject]@{ Outcome = 'Unreachable'; Reason = "no answer from the relay for $($Command.TimeoutSeconds) s" }
}

function Receive-DeliveryAnswer {
    <#
    .SYNOPSIS
    Polls a FINISH or STOP without waiting. Returns $null while there is no answer yet. Once
    it returns an answer the connection is closed and the command is over.

    .OUTPUTS
    PSCustomObject: Outcome 'OK', 'ERROR' (the relay answered no) or 'Unreachable'; Reason.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Command)

    $resolvedAnswer = Resolve-DeliveryAnswer -Command $Command
    if ($null -ne $resolvedAnswer) { $Command.Connection.Client.Dispose() }
    return $resolvedAnswer
}

Export-ModuleMember -Function Connect-DeliverySession, Update-DeliveryConfirmation, Test-DeliverySessionReady, Send-DeliveryChunk, Close-DeliverySession, Start-DeliveryFinish, Start-DeliveryStop, Receive-DeliveryAnswer
