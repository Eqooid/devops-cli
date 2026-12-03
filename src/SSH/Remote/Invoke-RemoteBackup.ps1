function Invoke-RemoteBackup {
    <#
    .SYNOPSIS
        Plans, creates, lists, verifies, or test-restores host-local file backups.
    .DESCRIPTION
        Takes an already selected SSH alias and returns one result. Plan validates
        the selection without writing. Create and Restore proceed on explicit
        inputs. Reuse the BackupId from Plan to keep the previewed location.
        Authentication defaults to OpenSSH BatchMode with strict host verification.
    .EXAMPLE
        Invoke-RemoteBackup -HostAlias ubuntu-dev -Operation List
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$HostAlias,
        [Parameter(Mandatory=$true)][ValidateSet('Plan','Create','List','Verify','Restore')][string]$Operation,
        [string[]]$SourcePath,
        [string]$ApplicationVersion,
        [string]$BackupId,
        [string]$RestoreId,
        [switch]$InteractiveAuthentication
    )

    # ValidateSet is case-insensitive. The shell protocol uses canonical names.
    $Operation = @('Plan','Create','List','Verify','Restore') -eq $Operation | Select-Object -First 1
    if ($Operation -in @('Plan','Create') -and -not $BackupId) { $BackupId = [guid]::NewGuid().ToString('N') }
    if ($Operation -eq 'Restore' -and -not $RestoreId) { $RestoreId = [guid]::NewGuid().ToString('N') }
    $result = [pscustomobject][ordered]@{
        HostAlias = $HostAlias; Operation = $Operation; BackupId = $BackupId; RestoreId = $RestoreId
        Status = 'InvalidInput'; Success = $false; Location = $null; BackupLocation = $null; RestoreRoot = $null
        CreationTimeUtc = $null; ApplicationVersion = $null; FileCount = $null
        IntegrityVerified = $false; TestRestoreVerified = $false; Backups = @()
        Error = $null; CleanupPaths = @(); ExitCode = $null
    }
    if ($HostAlias -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z' -or
        ($Operation -ne 'List' -and $BackupId -cnotmatch '\A[0-9a-f]{32}\z') -or
        ($Operation -eq 'Restore' -and $RestoreId -cnotmatch '\A[0-9a-f]{32}\z')) {
        $result.Error = 'Supply a valid SSH alias and 32-character lowercase hexadecimal IDs where required.'
        return $result
    }
    if ($Operation -in @('Plan','Create') -and (-not $SourcePath.Count -or
        @($SourcePath | Where-Object { $_ -notmatch '^/' -or $_ -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]' }).Count -or
        $ApplicationVersion -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]')) {
        $result.Error = 'Supply explicit absolute paths and an optional application version without control characters.'
        return $result
    }

    $encoding = New-Object Text.UTF8Encoding($false, $true)
    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Backup/RemoteBackup.sh')).Replace("`r`n", "`n")
    $arguments = @($Operation, $BackupId, $RestoreId, $ApplicationVersion) + @($SourcePath)
    # Quote shell arguments as literal data inside the shared Base64 script envelope.
    $arguments = @($arguments | ForEach-Object { "'" + ([string]$_).Replace("'", "'\''") + "'" })
    try {
        $encoded = [Convert]::ToBase64String($encoding.GetBytes("set -- $($arguments -join ' ')`n$worker"))
    }
    catch {
        $result.Error = 'The backup inputs must be representable as UTF-8.'
        return $result
    }
    $command = "printf %s $encoded | base64 -d | bash"
    if ($command.Length -gt 28000) {
        $result.Error = 'The selected paths exceed the SSH command size limit. Choose a smaller selection.'
        return $result
    }

    $mutating = $Operation -in @('Create','Restore')
    $result.Status = if ($mutating) { 'Unverified' } else { 'SshFailure' }
    $result.Error = if ($mutating) {
        'SSH did not confirm the outcome. Reconcile the reported ID on this host before retrying.'
    } else { 'SSH did not return a usable backup result. Check the saved profile and host trust.' }
    try {
        $response = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -NoRemoteTerminal -BatchMode:(-not $InteractiveAuthentication)
        $result.ExitCode = $response.ExitCode
        $frames = @(foreach ($line in ($response.Output -split '\r?\n')) {
            if ($line -cnotmatch '\ADEVOPS_BACKUP ([A-Z_]+)((?: (?:-|[A-Za-z0-9+/=]+))*)\z') { continue }
            $kind = $Matches[1]
            $fields = @(foreach ($field in ($Matches[2] -split ' ' | Select-Object -Skip 1)) {
                if ($field -eq '-') { '' } else { $encoding.GetString([Convert]::FromBase64String($field)) }
            })
            [pscustomobject]@{ Kind = $kind; Fields = $fields }
        })
        $metadata = @{ LOCATION = 1; BACKUP_LOCATION = 1; RESTORE_ROOT = 1; METADATA = 3; INTEGRITY = 0; RESTORED = 0; ENTRY = 6; CLEANUP = 1; RESULT = 2 }
        foreach ($frame in $frames) {
            if (-not $metadata.ContainsKey($frame.Kind) -or $frame.Fields.Count -ne $metadata[$frame.Kind]) { return $result }
        }
        $result.Backups = @(foreach ($frame in ($frames | Where-Object Kind -eq ENTRY)) {
            $data = $frame.Fields
            [pscustomobject]@{
                BackupId = $data[0]; Location = $data[1]; Status = $data[2]
                CreationTimeUtc = $data[3]; ApplicationVersion = $data[4]; Error = $data[5]
            }
        })
        foreach ($frame in $frames) {
            switch ($frame.Kind) {
                LOCATION { $result.Location = $frame.Fields[0] }
                BACKUP_LOCATION { $result.BackupLocation = $frame.Fields[0] }
                RESTORE_ROOT { $result.RestoreRoot = $frame.Fields[0] }
                METADATA {
                    $result.CreationTimeUtc = $frame.Fields[0]
                    $result.ApplicationVersion = $frame.Fields[1]
                    $result.FileCount = [int]$frame.Fields[2]
                }
                CLEANUP { $result.CleanupPaths += $frame.Fields[0] }
            }
        }
        $terminal = @($frames | Where-Object Kind -eq RESULT)
        if (-not $response.Success -or $terminal.Count -ne 1 -or $frames[-1].Kind -ne 'RESULT') { return $result }
        $status = $terminal[0].Fields[0]
        if ($status -cnotin @('Success','Failed','InvalidInput','AccessRestricted','DestinationConflict',
            'CopyFailure','InvalidManifest','IntegrityFailure','RestoreFailure','NotFound','Unverified')) { return $result }
        $result.IntegrityVerified = @($frames | Where-Object Kind -eq INTEGRITY).Count -eq 1
        $result.TestRestoreVerified = @($frames | Where-Object Kind -eq RESTORED).Count -eq 1
        if ($status -eq 'Success' -and (-not $result.Location -or
            ($Operation -in @('Create','Verify','Restore') -and -not $result.IntegrityVerified) -or
            ($Operation -eq 'Restore' -and -not $result.TestRestoreVerified))) { return $result }
        $result.Status = $status
        $result.Success = $status -eq 'Success'
        $result.Error = $terminal[0].Fields[1]
    }
    catch {
        # The default result retains the ID for reconciliation if the session was lost.
    }
    $result
}
