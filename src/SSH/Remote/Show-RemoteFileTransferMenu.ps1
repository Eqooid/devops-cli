function Show-RemoteFileTransferMenu {
    while ($true) {
        $choice = Show-Menu -Title 'FILE TRANSFER' -Items @('Quick File Transfer', 'Upload File', 'Download File')
        if ($choice -eq 0) { return }
        if ($choice -notin @(1, 2, 3)) { continue }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            if ($choice -eq 1) {
                $directionChoice = Show-Menu -Title 'TRANSFER DIRECTION' -Items @('Upload File', 'Download File')
                if ($directionChoice -notin @(1, 2)) { return }
            }
            else { $directionChoice = $choice - 1 }

            $upload = $directionChoice -eq 1
            $direction = if ($upload) { 'Upload' } else { 'Download' }
            $sourcePrompt = if ($upload) { 'Local source file' } else { 'Absolute Ubuntu source file' }
            $destinationPrompt = if ($upload) { 'Absolute Ubuntu destination file' } else { 'Local destination file' }
            $source = Read-Host "$sourcePrompt (Enter to cancel)"
            if (-not $source) { return }
            $destination = Read-Host "$destinationPrompt (Enter to cancel)"
            if (-not $destination) { return }
            if ("$source$destination" -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') {
                Write-DevOpsMessage 'Control characters are unsupported in file paths.' -Level ERROR
                return
            }

            Write-Host ("{0} on {1}" -f $direction, $profile.Alias)
            Write-Host ("Source       {0}" -f $source)
            Write-Host ("Destination  {0}" -f $destination)
            if ((Read-Host 'Proceed with file transfer? [y/N]') -notmatch '\A(?:y|yes)\z') {
                Write-DevOpsMessage 'Transfer cancelled.'
                return
            }
            $transfer = @{
                HostAlias = $profile.Alias; Direction = $direction
                Source = $source; Destination = $destination; PrepareAuthentication = $true; OverwritePolicy = 'FailIfExists'
            }
            $result = Invoke-RemoteFileTransfer @transfer
            if ($result.Status -eq 'DestinationConflict' -and $result.Code -eq 'DestinationExists') {
                if ((Read-Host 'The destination already exists. Replace this file? [y/N]') -notmatch '\A(?:y|yes)\z') {
                    Write-DevOpsMessage 'Transfer cancelled. The destination was preserved.'
                    return
                }
                $transfer.OverwritePolicy = 'Replace'
                $result = Invoke-RemoteFileTransfer @transfer
            }
            if ($result.Success) { Write-DevOpsMessage 'File transferred and published.' -Level OK }
            else {
                $message = switch ($result.Code) {
                    SourceMissing { 'The source file does not exist.' }
                    SourceDirectory { 'The source is a directory.' }
                    SourceNotRegular { 'The source must be a regular file.' }
                    SourceInaccessible { 'The source file could not be accessed.' }
                    ParentMissing { 'The destination parent does not exist.' }
                    ParentNotDirectory { 'The destination parent is not a directory.' }
                    ParentInaccessible { 'The destination parent could not be accessed.' }
                    DestinationDirectory { 'The destination is a directory.' }
                    DestinationNotRegular { 'The destination must be a regular file.' }
                    DestinationInaccessible { 'The destination could not be accessed.' }
                    DestinationAppeared { 'The destination appeared during transfer and was preserved.' }
                    StageUnavailable { 'A temporary file could not be created in the destination directory.' }
                    UnsupportedDestinationFilesystem {
                        if ($upload) { 'The Ubuntu destination mount cannot be used for safe publication.' }
                        else { 'Downloads require a fixed local NTFS drive.' }
                    }
                    InvalidRemotePath { 'Enter an absolute Ubuntu file path.' }
                    UnsupportedPath { 'One of the paths is unsupported by the selected filesystem or transport.' }
                    default { $result.Code }
                }
                Write-DevOpsMessage ("{0} - {1}" -f $result.Status, $message) -Level ERROR
            }
            if ($result.TemporaryPath) {
                Write-DevOpsMessage ("Cleanup {0}. Check {1}." -f $result.CleanupStatus, $result.TemporaryPath) -Level WARN
            }
            if ($result.PublicationUnconfirmed) {
                Write-DevOpsMessage 'The connection ended after publication was requested. Check the destination before retrying.' -Level WARN
            }
        }
    }
}
