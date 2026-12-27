# Tailer.psm1
# Reads the recording OBS is still writing, without ever blocking OBS. The relay can continue at
# any byte, so nothing is aligned to video packets and the last partial packet is sent too.
#
# Exports: Open-TailerFileStream, Read-AvailableBytes, Close-Tailer

Set-StrictMode -Version Latest

# Import the logger explicitly (WR-02): Open-TailerFileStream logs on the open-error path,
# so this module must not depend on the caller having imported Logging into the session.
Import-Module (Join-Path $PSScriptRoot 'Logging.psm1')


function Open-TailerFileStream {
    <#
    .SYNOPSIS
    Opens FilePath as a FileStream with FileAccess.Read + FileShare.ReadWrite -- the
    concurrent-writer-safe open proven by spike/Confirm-FileShareTail.ps1. A sharing
    violation on open is never silently retried: it is logged loudly and re-thrown
    with the offending path in the message (D-02, T-01-LOCK).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $FilePath
    )

    # FileNotFoundException and DirectoryNotFoundException both derive from IOException,
    # so they MUST be caught before the generic IOException/sharing-violation branch --
    # otherwise a missing recording file (OBS simply not started yet, a very likely
    # operator scenario) gets mislabelled as a sharing violation, misdirecting diagnosis
    # (WR-05). Each rethrow preserves the original exception type and inner exception.
    try {
        $fileStream = [System.IO.FileStream]::new(
            $FilePath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
    } catch [System.IO.FileNotFoundException] {
        $notFoundMessage = "Recording file not found at '$FilePath' -- is OBS started and recording? ($($_.Exception.Message))"
        Write-Log -Level Error -Message $notFoundMessage
        throw [System.IO.FileNotFoundException]::new($notFoundMessage, $FilePath, $_.Exception)
    } catch [System.IO.DirectoryNotFoundException] {
        $directoryMissingMessage = "Recording directory does not exist for '$FilePath' -- check the configured recording path ($($_.Exception.Message))"
        Write-Log -Level Error -Message $directoryMissingMessage
        throw [System.IO.DirectoryNotFoundException]::new($directoryMissingMessage, $_.Exception)
    } catch [System.IO.IOException] {
        $sharingViolationMessage = "Sharing violation opening '$FilePath' for tail read: $($_.Exception.Message)"
        Write-Log -Level Error -Message $sharingViolationMessage
        throw [System.IO.IOException]::new($sharingViolationMessage, $_.Exception)
    }

    return $fileStream
}

function Read-AvailableBytes {
    <#
    .SYNOPSIS
    Reads up to MaximumBytes from Position, whatever the packet alignment. Returns an empty
    array at the end of the file.
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)] [System.IO.FileStream] $FileStream,
        [Parameter(Mandatory)] [long] $Position,
        [Parameter(Mandatory)] [int] $MaximumBytes
    )

    $FileStream.Seek($Position, [System.IO.SeekOrigin]::Begin) | Out-Null
    $buffer = [byte[]]::new($MaximumBytes)
    $bytesRead = $FileStream.Read($buffer, 0, $MaximumBytes)
    if ($bytesRead -lt $MaximumBytes) { [System.Array]::Resize([ref] $buffer, $bytesRead) }
    return , $buffer
}

function Close-Tailer {
    <#
    .SYNOPSIS
    Disposes the FileStream opened by Open-TailerFileStream.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.FileStream] $FileStream
    )

    $FileStream.Dispose()
}

Export-ModuleMember -Function Open-TailerFileStream, Read-AvailableBytes, Close-Tailer
