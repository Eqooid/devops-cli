function Get-TransferLocalPath {
    param([string]$Path)

    if ($Path -match '^[\\/]|^[a-z]:[^\\/]|[<>|"*?]|(?<!^[a-z]):') {
        throw 'Use a drive-letter or relative Windows file path.'
    }
    $components = ($Path -replace '^[a-z]:', '') -split '[\\/]'
    foreach ($component in $components) {
        if ($component -in @('.', '..')) { continue }
        if ($component -match '[. ]$|^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]) *(?:\.|$)') {
            throw 'Windows device names and components ending in a dot or space are unsupported.'
        }
    }
    if ($components[-1] -in @('', '.', '..')) { throw 'Enter an explicit file path.' }
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($fullPath -notmatch '^[a-z]:\\') { throw 'Use a local Windows filesystem path.' }
    [IO.Path]::GetFullPath($fullPath)
}

function Get-TransferLocalFileKind {
    param([string]$Path)
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [IO.FileNotFoundException] -or $cause -is [IO.DirectoryNotFoundException]) { return 'Missing' }
        return 'Inaccessible'
    }
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) { return 'NotRegular' }
    if ($attributes -band [IO.FileAttributes]::Directory) { return 'Directory' }
    'Regular'
}

function Read-TransferFrame {
    param([IO.Stream]$Stream)

    $buffer = New-Object byte[] 1024
    for ($i = 0; $i -lt $buffer.Length; $i++) {
        $byte = $Stream.ReadByte()
        if ($byte -lt 0) { throw 'SSH closed the transfer stream.' }
        if ($byte -eq 10) {
            $line = [Text.Encoding]::ASCII.GetString($buffer, 0, $i)
            if (-not $line.StartsWith('DEVOPS_TRANSFER ', [StringComparison]::Ordinal)) { break }
            return ConvertFrom-Json -InputObject $line.Substring(16) -ErrorAction Stop
        }
        $buffer[$i] = $byte
    }
    throw 'Invalid SSH transfer response.'
}

function Copy-TransferBytes {
    param([IO.Stream]$InputStream, [IO.Stream]$OutputStream, [long]$Length)

    $buffer = New-Object byte[] 65536
    while ($Length -gt 0) {
        $count = $InputStream.Read($buffer, 0, [int][Math]::Min($Length, $buffer.Length))
        if ($count -eq 0) { throw 'The transfer stream ended before all file bytes arrived.' }
        $OutputStream.Write($buffer, 0, $count)
        $Length -= $count
    }
    $OutputStream.Flush()
}

function Invoke-RemoteFileTransfer {
    <#
    .SYNOPSIS
        Uploads or downloads one file using an already-selected SSH alias.
    .DESCRIPTION
        Defaults to FailIfExists and batch SSH. PrepareAuthentication allows
        shared interactive SSH authentication unless BatchMode is explicitly set.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$HostAlias,
        [Parameter(Mandatory = $true)][ValidateSet('Upload', 'Download')][string]$Direction,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Source,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Destination,
        [ValidateSet('FailIfExists', 'Replace')][string]$OverwritePolicy = 'FailIfExists',
        [switch]$BatchMode,
        [switch]$PrepareAuthentication
    )

    $upload = $Direction -eq 'Upload'
    $overwrite = $OverwritePolicy -eq 'Replace'
    $result = [pscustomobject]@{
        HostAlias = $HostAlias; Direction = $(if ($upload) { 'Upload' } else { 'Download' })
        Source = $Source; Destination = $Destination; OverwritePolicy = $OverwritePolicy
        Success = $false; Status = 'ValidationFailure'; Code = $null; ExitCode = $null
        CleanupStatus = 'None'; TemporaryPath = $null; PublicationUnconfirmed = $false
    }
    $localPath = if ($upload) { $Source } else { $Destination }
    $remotePath = if ($upload) { $Destination } else { $Source }
    if ($HostAlias -notmatch '\A[a-z0-9][a-z0-9._-]*\z') { $result.Code = 'InvalidAlias'; return $result }
    if ($remotePath -notmatch '\A/.*[^/]\z' -or $remotePath -match '/\.{1,2}\z|[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') {
        $result.Code = 'InvalidRemotePath'
        return $result
    }
    try {
        if (-not $localPath -or $localPath -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { throw 'Invalid local path.' }
        $localPath = Get-TransferLocalPath $localPath
        $utf8 = [Text.UTF8Encoding]::new($false, $true)
        if ($utf8.GetByteCount($remotePath) -gt 4095) { throw 'Remote path too long.' }
    }
    catch { $result.Code = 'UnsupportedPath'; return $result }

    $token = [Guid]::NewGuid().ToString('N')
    $stageName = '.devops-transfer-' + $token
    $local = $null
    $state = @{ LocalStage = $null; RemoteStagePossible = $false; CommitSent = $false; Final = $null }
    try {
        if ($upload) {
            $kind = Get-TransferLocalFileKind $localPath
            if ($kind -ne 'Regular') { $result.Code = 'Source' + $kind; return $result }
            try { $local = [IO.File]::Open($localPath, 'Open', 'Read', 'Read') }
            catch { $result.Code = 'SourceInaccessible'; return $result }
            $stagePath = $remotePath.Substring(0, $remotePath.LastIndexOf('/') + 1) + $stageName
        }
        else {
            $parent = [IO.Path]::GetDirectoryName($localPath)
            $stagePath = [IO.Path]::Combine($parent, $stageName)
            $kind = Get-TransferLocalFileKind $parent
            if ($kind -ne 'Directory') {
                $result.Code = if ($kind -eq 'Regular') { 'ParentNotDirectory' } else { 'Parent' + $kind }
                return $result
            }
            $kind = Get-TransferLocalFileKind $localPath
            if ($kind -eq 'Regular' -and -not $overwrite) {
                $result.Status = 'DestinationConflict'; $result.Code = 'DestinationExists'; return $result
            }
            if ($kind -notin @('Missing', 'Regular')) { $result.Code = 'Destination' + $kind; return $result }
            try {
                $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($localPath))
                if ($drive.DriveType -ne [IO.DriveType]::Fixed -or $drive.DriveFormat -ne 'NTFS') {
                    $result.Code = 'UnsupportedDestinationFilesystem'; return $result
                }
                for ($ancestor = [IO.DirectoryInfo]::new($parent); $ancestor; $ancestor = $ancestor.Parent) {
                    if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        $result.Code = 'ParentNotRegular'; return $result
                    }
                }
                if (-not ('DevOpsFileTransfer' -as [type])) {
                    Add-Type -Path (Join-Path $PSScriptRoot 'FileTransfer/FileTransfer.Windows.cs') -ErrorAction Stop
                }
            }
            catch { $result.Code = 'StageUnavailable'; return $result }
        }

        $length = if ($upload) { $local.Length } else { 0 }
        $request = @{ direction = $result.Direction; path = $remotePath; token = $token; overwrite = $overwrite; length = $length }
        $payload = [Convert]::ToBase64String($utf8.GetBytes(($request | ConvertTo-Json -Compress)))
        $worker = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'FileTransfer/RemoteFileTransfer.py')))
        # Single-quoted shell literals in a fixed, double-quote-free Windows argv envelope.
        $command = "python3 -I -c 'import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))' $worker $payload"
        $result.Status = 'TransportFailure'
        $result.Code = 'SSHStreamFailed'
        $native = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -BatchMode:($BatchMode -or -not $PrepareAuthentication) `
            -PrepareAuthentication:$PrepareAuthentication -StreamAction {
                param($stdin, $stdout)
                $reader = [IO.BufferedStream]::new($stdout)
                if ((Read-TransferFrame $reader).status -cne 'Started') { throw 'Unexpected SSH transfer protocol.' }
                $frame = Read-TransferFrame $reader
                if ($upload -and $frame.status -ceq 'Opening') {
                    $state.RemoteStagePossible = $true
                    $stdin.WriteByte(83)
                    $stdin.Flush()
                    $frame = Read-TransferFrame $reader
                }
                if ($frame.status -cne 'Ready') { $state.Final = $frame; return }
                if ($upload) {
                    if (-not $state.RemoteStagePossible) { throw 'Invalid upload sequence.' }
                    try { Copy-TransferBytes $local $stdin $length }
                    catch {
                        try { $stdin.Dispose(); $state.Final = Read-TransferFrame $reader }
                        catch { }
                        return
                    }
                    $frame = Read-TransferFrame $reader
                    if ($frame.status -cne 'Staged') { $state.Final = $frame; return }
                    $state.CommitSent = $true
                    $stdin.WriteByte(80)
                    $stdin.Flush()
                    $state.Final = Read-TransferFrame $reader
                }
                else {
                    if (($frame.length -isnot [int] -and $frame.length -isnot [long]) -or $frame.length -lt 0) {
                        throw 'Invalid download length.'
                    }
                    try { $state.LocalStage = [DevOpsFileTransfer]::CreateStage($stagePath) }
                    catch {
                        $state.Final = [pscustomobject]@{ status = 'ValidationFailure'; code = 'StageUnavailable' }
                        return
                    }
                    Copy-TransferBytes $reader $state.LocalStage $frame.length
                    $state.LocalStage.Flush($true)
                    $state.Final = Read-TransferFrame $reader
                }
            }
        $result.ExitCode = $native.ExitCode
        $frame = $state.Final
        if ($upload -and $state.RemoteStagePossible) {
            switch -CaseSensitive ($frame.cleanup) {
                'Removed' { $result.CleanupStatus = 'Removed'; $state.RemoteStagePossible = $false }
                'None' { $state.RemoteStagePossible = $false }
                'Failed' { $result.CleanupStatus = 'Failed'; $result.TemporaryPath = $stagePath; $state.RemoteStagePossible = $false }
            }
        }
        if ($frame.code -ceq 'StageUnavailable' -and -not $upload) {
            $result.Status = 'ValidationFailure'; $result.Code = 'StageUnavailable'; return $result
        }
        if ($null -eq $native.ExitCode -or $native.ExitCode -ne 0 -or $native.StreamFailed) { return $result }
        if ($frame.status -cin @('ValidationFailure', 'DestinationConflict', 'TransferFailure', 'PublicationFailure', 'Cancelled') -and
            $frame.code -cmatch '\A[A-Za-z]{1,40}\z') {
            $result.Status = $frame.status; $result.Code = $frame.code; return $result
        }
        if ($upload) {
            if (-not $state.CommitSent -or $frame.status -cne 'Success') { return $result }
        }
        else {
            if (-not $state.LocalStage -or $frame.status -cne 'Staged') { return $result }
            $result.Status = 'PublicationFailure'
            $result.Code = 'DestinationRenameFailed'
            $kind = Get-TransferLocalFileKind $localPath
            if ($overwrite -and $kind -notin @('Missing', 'Regular')) { return $result }
            $errorCode = [DevOpsFileTransfer]::Publish($state.LocalStage.SafeFileHandle, $localPath, $overwrite)
            if ($errorCode -ne 0) {
                if (-not $overwrite -and ($errorCode -in @(80, 183) -or (Get-TransferLocalFileKind $localPath) -in @('Regular', 'Directory', 'NotRegular'))) {
                    $result.Status = 'DestinationConflict'; $result.Code = 'DestinationAppeared'
                }
                return $result
            }
        }
        $result.Status = 'Success'
        $result.Code = $null
        $result.Success = $true
        return $result
    }
    catch {
        if (-not $result.Code) { $result.Code = 'StageUnavailable' }
        return $result
    }
    finally {
        if ($local) { $local.Dispose() }
        if ($state.LocalStage) {
            if (-not $result.Success) {
                try {
                    if ([DevOpsFileTransfer]::Discard($state.LocalStage.SafeFileHandle) -ne 0) { throw 'Stage removal failed.' }
                    $result.CleanupStatus = 'Removed'
                }
                catch { $result.CleanupStatus = 'Failed'; $result.TemporaryPath = $stagePath }
            }
            try { $state.LocalStage.Dispose() }
            catch {
                if (-not $result.Success) {
                    $result.CleanupStatus = 'Unconfirmed'
                    $result.TemporaryPath = $stagePath
                }
            }
        }
        if ($state.RemoteStagePossible) {
            $result.CleanupStatus = 'Unconfirmed'
            $result.TemporaryPath = $stagePath
        }
        $result.PublicationUnconfirmed = $state.CommitSent -and $result.Status -eq 'TransportFailure'
    }
}
