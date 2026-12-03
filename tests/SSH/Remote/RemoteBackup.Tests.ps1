$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Remote backup operations' {
    BeforeEach {
        $script:backupId = 'a' * 32
        $script:restoreId = 'b' * 32
        Mock Invoke-SSHCommand {
            [pscustomobject]@{ Success = $false; ExitCode = 255; Output = 'DEVOPS_BACKUP INTEGRITY' }
        }
    }

    It 'keeps the proposed ID when SSH loses the creation result' {
        $result = Invoke-RemoteBackup selected Create -BackupId $script:backupId -SourcePath "/srv/a config's [1]"
        $result.Status | Should Be Unverified
        $result.BackupId | Should Be $script:backupId
        $result.Success | Should Be $false
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $BatchMode -and $NoRemoteTerminal -and
                $Command -match '^printf %s [A-Za-z0-9+/=]+ \| base64 -d \| bash$'
        }
    }

    It 'does not send invalid IDs or path data to SSH' {
        (Invoke-RemoteBackup selected Verify -BackupId '../etc').Status | Should Be InvalidInput
        (Invoke-RemoteBackup selected Create -SourcePath 'srv/config').Status | Should Be InvalidInput
        (Invoke-RemoteBackup selected Restore -BackupId $script:backupId -RestoreId '../etc').Status | Should Be InvalidInput
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
    }

    It 'exposes an access restriction even if the worker could not resolve the storage location' {
        Mock Invoke-SSHCommand {
            [pscustomobject]@{ Success = $true; ExitCode = 0; Output = 'DEVOPS_BACKUP RESULT QWNjZXNzUmVzdHJpY3RlZA== -' }
        }
        (Invoke-RemoteBackup selected List).Status | Should Be AccessRestricted
    }
}

Describe 'Backup management menu' {
    BeforeEach {
        $script:choices = [Collections.Generic.Queue[int]]::new()
        $script:answers = [Collections.Generic.Queue[string]]::new()
        $script:operations = [Collections.Generic.List[string]]::new()
        Mock Show-Menu { $script:choices.Dequeue() }
        Mock Read-Host { $script:answers.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'other' }; [pscustomobject]@{ Alias = 'selected' } }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Initialize-SSHAuthentication { }
        Mock Show-RemoteBackupResult { }
        Mock Write-Host { }
        Mock Write-DevOpsMessage { }
        Mock Invoke-RemoteBackup {
            $script:operations.Add($Operation)
            [pscustomobject]@{
                Success = $true; BackupId = ('a' * 32); Status = 'Success'
                Location = '/home/fixture/.devops-cli-backups'; RestoreRoot = '/home/fixture/.devops-cli-test-restores'
                Backups = @([pscustomobject]@{ BackupId = ('a' * 32); Status = 'Available' })
            }
        }
    }

    It 'routes all four actions and selects the same target once for each action' {
        foreach ($choice in @(15, 1, 2, 2, 2, 3, 2, 1, 4, 2, 1, 0, 0)) { $script:choices.Enqueue($choice) }
        foreach ($answer in @('/srv/app files/config', '/etc/app files/config', '', "version '1'", 'yes', 'yes')) {
            $script:answers.Enqueue($answer)
        }
        Start-DevOpsCLI
        ($script:operations -join ',') | Should Be 'Plan,Create,List,List,Verify,List,Verify,Restore'
        Assert-MockCalled Show-Menu -Scope It -Times 4 -Exactly -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 8 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $InteractiveAuthentication
        }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 1 -Exactly -ParameterFilter {
            $Operation -eq 'Create' -and $BackupId -eq ('a' * 32) -and
                ($SourcePath -join '|') -eq '/srv/app files/config|/etc/app files/config' -and $ApplicationVersion -eq "version '1'"
        }
    }

    It 'stops before writes on declined previews and cancelled selections' {
        foreach ($choice in @(1, 0, 1, 2, 3, 2, 0, 4, 2, 1, 0)) { $script:choices.Enqueue($choice) }
        foreach ($answer in @('/srv/a config', '', '', '', '')) { $script:answers.Enqueue($answer) }
        Show-RemoteBackupMenu
        ($script:operations -join ',') | Should Be 'Plan,List,List,Verify'
    }

    It 'does not contact SSH with an empty profile list' {
        Mock Get-SSHConfig { }
        foreach ($choice in @(2, 0)) { $script:choices.Enqueue($choice) }
        Show-RemoteBackupMenu
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly
        Assert-MockCalled Initialize-SSHAuthentication -Scope It -Times 0 -Exactly
    }
}
