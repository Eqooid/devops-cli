function Show-RemoteBackupResult {
    param($Result)

    $Result | Format-List HostAlias, Operation, BackupId, RestoreId, Location, Status, CreationTimeUtc,
        ApplicationVersion, FileCount, IntegrityVerified, TestRestoreVerified, Error, CleanupPaths | Out-Host
    if ($Result.Success -and $Result.Operation -eq 'List') {
        if ($Result.Backups.Count) {
            $Result.Backups | Format-List BackupId, CreationTimeUtc, Location, ApplicationVersion, Status, Error | Out-Host
        }
        else { Write-DevOpsMessage 'There are no published backups in this store.' }
    }
    Write-DevOpsMessage 'Backups and test restores are stored on this host.'
}

function Show-RemoteBackupMenu {
    while ($true) {
        $choice = Show-Menu -Title 'BACKUP MANAGEMENT' -Items @(
            'Quick Backup', 'List Backups', 'Verify Backup', 'Restore to Test Directory'
        )
        if ($choice -eq 0) { return }
        if ($choice -notin @(1, 2, 3, 4)) { continue }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            $target = @{ HostAlias = $profile.Alias; InteractiveAuthentication = $true }

            if ($choice -eq 1) {
                $paths = @(while ($true) {
                    $path = Read-Host 'Absolute Ubuntu file path (Enter to finish or cancel an empty selection)'
                    if (-not $path) { break }
                    $path
                })
                if (-not $paths.Count) { Write-DevOpsMessage 'Backup cancelled.'; return }
                $version = Read-Host 'Application version (optional)'
                Initialize-SSHAuthentication -HostAlias $profile.Alias
                $inputs = @{ SourcePath = $paths; ApplicationVersion = $version }
                $plan = Invoke-RemoteBackup @target @inputs -Operation Plan
                if (-not $plan.Success) { Show-RemoteBackupResult $plan; return }

                Write-Host "Server             $($profile.Alias)"
                Write-Host "Host-local backup  $($plan.Location)"
                if ($version) { Write-Host "Application version  $version" }
                foreach ($path in $paths) { Write-Host "  $path" }
                if ((Read-Host 'Create and verify this backup? [y/N]') -notmatch '\A(?:y|yes)\z') {
                    Write-DevOpsMessage 'Backup cancelled.'
                    return
                }
                Show-RemoteBackupResult (Invoke-RemoteBackup @target @inputs -Operation Create -BackupId $plan.BackupId)
                return
            }

            Initialize-SSHAuthentication -HostAlias $profile.Alias
            $list = Invoke-RemoteBackup @target -Operation List
            if ($choice -eq 2 -or -not $list.Success -or -not $list.Backups.Count) {
                Show-RemoteBackupResult $list
                return
            }
            $selection = Show-Menu -Title "SELECT BACKUP ON $($profile.Alias)" -Items @(
                $list.Backups | ForEach-Object { "$($_.BackupId) $($_.CreationTimeUtc) [$($_.Status)]" }
            )
            if ($selection -eq 0) { Write-DevOpsMessage 'Backup selection cancelled.'; return }
            if ($selection -notin (1..$list.Backups.Count)) { throw 'Select a listed backup.' }
            $backupId = $list.Backups[$selection - 1].BackupId
            $verification = Invoke-RemoteBackup @target -Operation Verify -BackupId $backupId
            if ($choice -eq 3 -or -not $verification.Success) {
                Show-RemoteBackupResult $verification
                return
            }

            $restoreId = [guid]::NewGuid().ToString('N')
            $destination = "$($verification.RestoreRoot)/$backupId-$restoreId"
            Write-Host "Server             $($profile.Alias)"
            Write-Host "Verified backup    $backupId"
            Write-Host "Test destination   $destination"
            if ((Read-Host 'Restore and verify the files in this directory? [y/N]') -notmatch '\A(?:y|yes)\z') {
                Write-DevOpsMessage 'Test restore cancelled.'
                return
            }
            Show-RemoteBackupResult (Invoke-RemoteBackup @target -Operation Restore -BackupId $backupId -RestoreId $restoreId)
        }
    }
}
