$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Quick Deploy orchestration' {
    BeforeEach {
        $path = Join-Path $TestDrive 'candidate.yaml'
        [IO.File]::WriteAllText($path, 'fixture bytes')
        $script:quickPlan = @{
            ComposeFile = $path; TargetDirectory = '/srv/fixture'; Project = 'app'; Service = 'web'
            Image = 'fixture/demo:v2'; HealthPath = '/health'; VersionPath = '/version'; ExpectedVersion = 'fixture-private-response'
        }
        $script:steps = [Collections.Generic.List[string]]::new()
        $script:type = 'First'
        $script:previousPort = 8080
        $script:inspectStatus = 'OK'
        $script:ordinaryFailure = $null
        $script:privilegedFailure = $null
        $script:socketId = '1' * 64
        $script:workerModes = [Collections.Generic.List[string]]::new()
        $script:workerSessions = [Collections.Generic.List[string]]::new()
        $script:recheckFailure = $null
        $script:preflightFailure = $null
        $script:cacheFailure = $null
        $script:terminal = [pscustomobject]@{ HasExited = $false }
        $script:terminalResult = $null
        $script:terminalApproved = $null
        $script:imageStatus = 'OK'
        $script:ready = 'READY WITH WARNINGS'
        $script:backupFailure = ''
        $script:transferSuccess = $true
        $script:applyStatus = 'OK'
        $script:verifyStatus = 'OK'
        $script:health = 'PASS'
        $script:version = 'PASS'
        $script:changed = $false
        $script:preview = $null
        $script:approve = {
            param($preview)
            $script:steps.Add('confirm')
            $script:preview = $preview
            $true
        }
        Mock Initialize-SSHAuthentication { }
        Mock Start-QuickDeploySudoSession {
            [pscustomobject]@{ Id = 'one-session'; Terminal = $script:terminal }
        }
        Mock Stop-QuickDeploySudoSession { $Session.Terminal.HasExited = $true }
        Mock Invoke-QuickDeployWorker {
            if ($HostAlias -cne 'selected') { throw 'Wrong SSH target' }
            $script:steps.Add($(if ($Request.Action -eq 'preflight') { 'sudo checks' } else { $Request.Action }))
            $script:workerModes.Add("$($Request.Action):$($Request.SudoSocket)")
            $script:workerSessions.Add("$($Request.Action):$($SudoSession.Id)")
            switch ($Request.Action) {
                preflight {
                    if ($Request.ExpectedDaemon -cne 'fixture') { throw 'Daemon was not pinned' }
                    if ($script:preflightFailure) { return @{ Status = $script:preflightFailure } }
                    if ($script:cacheFailure) {
                        return @{ Status = 'OK'; Checks = @([pscustomobject]@{ Check = 'ImageCache'; Reason = $script:cacheFailure }) }
                    }
                    return @{ Status = 'OK' }
                }
                confirm {
                    if ($script:terminalResult) { return $script:terminalResult }
                    @{ Status = 'OK'; Approved = $script:terminalApproved }
                }
                inspect {
                    $script:lastCompose = [Text.Encoding]::UTF8.GetString($Source)
                    if (-not $Request.SudoSocket -and $script:ordinaryFailure) { return $script:ordinaryFailure }
                    if ($Request.SudoSocket -and $script:privilegedFailure) { return $script:privilegedFailure }
                    if ($script:recheckFailure -and $script:steps.Contains('confirm')) { return @{ Status = $script:recheckFailure } }
                    $port = if ($script:changed -and $script:steps.Contains('confirm')) { 8081 } else { 8080 }
                    $previous = @{ Type = $script:type }
                    if ($script:type -eq 'Update') {
                        $previous.Model = @{ Image = 'fixture/demo:v1'; Port = $script:previousPort }
                        $previous.Runtime = @{ ImageId = 'sha256:previous' }
                    }
                    [pscustomobject]@{
                        Status = $script:inspectStatus; ImageStatus = $script:imageStatus
                        Identity = @{ Uid = 1000; Daemon = 'fixture' }; Previous = $previous
                        Model = [pscustomobject]@{ ImageId = 'sha256:approved'; Port = $port; HostIP = '127.0.0.1'; ContainerPort = 80 }
                    }
                }
                apply { [pscustomobject]@{ Status = $script:applyStatus; Published = $script:applyStatus -eq 'OK' } }
                observe { [pscustomobject]@{ Status = 'OK'; ActiveFile = 'Approved'; Container = 'Running' } }
                verify {
                    $script:lastVerification = $Request.Clone()
                    [pscustomobject]@{
                        Status = $script:verifyStatus; Runtime = @{ ImageId = 'sha256:approved' }
                        Health = @{ Status = $script:health; Attempts = 1; HttpStatus = 200 }
                        Version = @{ Status = $script:version; ResponseMatched = $script:version -eq 'PASS' }
                    }
                }
                default { [pscustomobject]@{ Status = 'OK' } }
            }
        }
        Mock Invoke-DeploymentPreflight {
            if ($HostAlias -cne 'selected') { throw 'Wrong SSH target' }
            $script:steps.Add('preflight')
            $script:readinessPlan = $Plan
            $script:preflightSocket = $DockerSudoSocket
            if ($QuickDeployDockerCheck) { $null = & $QuickDeployDockerCheck }
            [pscustomobject]@{ Status = $script:ready; Checks = @([pscustomobject]@{ Check = 'SSH'; Evidence = @{ EffectiveUid = 1000 } }) }
        }
        Mock Invoke-RemoteBackup {
            if ($HostAlias -cne 'selected' -or $BackupId -notmatch '^[a-f0-9]{32}$') { throw 'Wrong backup target or ID' }
            $script:steps.Add($Operation)
            $success = $Operation -ne $script:backupFailure
            [pscustomobject]@{ Success = $success; IntegrityVerified = $success; Location = '/fixture-backup'; Status = $(if ($success) { 'Success' } else { 'IntegrityFailure' }) }
        }
        Mock Invoke-RemoteFileTransfer {
            if ($HostAlias -cne 'selected' -or $Direction -ne 'Upload' -or $OverwritePolicy -ne 'FailIfExists' -or
                $Destination -cnotmatch '^/srv/fixture/\.devops-quick-[a-f0-9]{32}/compose\.yaml$') { throw 'Unsafe upload' }
            $script:steps.Add('upload')
            [pscustomobject]@{ Success = $script:transferSuccess; Status = 'TransferFailure'; Code = 'StreamFailed' }
        }
    }

    It 'verifies a first deployment after confirmation and uses the approved project, binding and paths' {
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Status | Should Be SUCCESS
        $result.BackupStatus | Should Be 'NOT APPLICABLE'
        $result.ObservedImageId | Should Be 'sha256:approved'
        $result.Version.ResponseMatched | Should Be $true
        $script:preview.ProbeOrigin | Should Match '127.0.0.1:8080'
        $result.OrdinaryDockerAccess | Should Be VERIFIED
        $result.SudoDockerAccess | Should Be 'NOT REQUESTED'
        $script:readinessPlan.RequiredPorts[0] | Should Be 8080
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,prepare,upload,apply,verify,cleanup'
        ($result | ConvertTo-Json -Depth 10) | Should Not Match 'fixture-private-response'
        Assert-MockCalled Start-QuickDeploySudoSession -Scope It -Times 0 -Exactly
    }

    It 'prompts only after proven denial and pins the accepted socket for inspection, preflight, apply and verification' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; ExitCode = 0; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo {
            param($target)
            $script:steps.Add("sudo $target")
            $true
        }
        $result.Success | Should Be $true
        $result.OrdinaryDockerAccess | Should Be RESTRICTED
        $result.SudoDockerAccess | Should Be VERIFIED
        $script:preview.DockerMode | Should Be Sudo
        $script:preflightSocket | Should Be $script:socketId
        ($script:steps -join ',') | Should Be 'inspect,sudo selected,inspect,preflight,sudo checks,confirm,inspect,prepare,upload,apply,verify,cleanup'
        foreach ($stage in 'inspect','preflight','prepare','apply','verify') {
            $script:workerSessions.Contains("${stage}:one-session") | Should Be $true
            $script:workerModes.Contains("${stage}:$script:socketId") | Should Be $true
        }
        ($result | ConvertTo-Json -Depth 10) | Should Not Match $script:socketId
        $script:workerSessions.Contains('cleanup:') | Should Be $true
        $script:terminal.HasExited | Should Be $true
        Assert-MockCalled Start-QuickDeploySudoSession -Scope It -Times 1 -Exactly
        Assert-MockCalled Stop-QuickDeploySudoSession -Scope It -Times 1 -Exactly
    }

    It 'blocks after decline or cancellation and keeps deployment confirmation separate from sudo consent' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $false }).SudoDockerAccess | Should Be DECLINED
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { }).SudoDockerAccess | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,inspect'
        $script:steps.Clear()
        $result = Invoke-QuickDeploy selected $script:quickPlan { $false } -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
    }

    It 'stops before preflight or writes when sudo fails or the socket no longer matches' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($status in 'SudoFailed','DaemonIdentityUnverified','OperatorCancelled') {
            $script:steps.Clear()
            $script:privilegedFailure = @{ Status = $status }
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
            $result.InspectionCode | Should Be $status
            $result.Status | Should Be $(if ($status -eq 'OperatorCancelled') { 'CANCELLED' } else { 'BLOCKED' })
            $result.SudoDockerAccess | Should Be UNVERIFIED
            ($script:steps -join ',') | Should Be 'inspect,inspect'
        }
    }

    It 'stops before confirmation when preflight requires fresh sudo authentication' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:preflightFailure = 'SudoAuthenticationRequired'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Stage | Should Be Preflight
        $result.Reason | Should Match 'requires fresh authentication'
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
        $script:terminal.HasExited | Should Be $true
    }

    It 'reports verified sudo separately from the stopped-service update gate' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:privilegedFailure = @{ Status = 'ServiceNotRunning'; SudoAccess = 'VERIFIED'; ExitCode = 0 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Status | Should Be BLOCKED
        $result.Stage | Should Be Inspect
        $result.InspectionCode | Should Be ServiceNotRunning
        $result.InspectionExitCode | Should Be 0
        $result.SudoDockerAccess | Should Be VERIFIED
        ($script:steps -join ',') | Should Be 'inspect,inspect'
    }

    It 'stops before backup and staging if the session is lost during confirmation' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:recheckFailure = 'SudoSessionLost'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Stage | Should Be Recheck
        $result.Reason | Should Match 'terminal exited'
        $result.LastVerified | Should Match 'T24 readiness'
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect'
    }

    It 'reports why the v2 image-cache gate failed before confirmation' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($reason in 'ImageUnavailable', 'ImageLookupFailed') {
            $script:steps.Clear()
            $script:cacheFailure = $reason
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
            $result.Stage | Should Be Image
            if ($reason -eq 'ImageUnavailable') {
                $result.Reason | Should Match ([regex]::Escape($script:quickPlan.Image))
            } else {
                $result.Reason | Should Be (Get-QuickDeployReason $reason)
            }
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
        }
    }

    It 'backs up the old Compose file after approval in the active sudo terminal' {
        $script:type = 'Update'
        $script:terminalApproved = $true
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        Mock Write-DevOpsMessage {}
        $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
            param($preview, $readTerminalConfirmation)
            if ($preview.PreviousVersion -cne 'fixture/demo:v1') { throw 'The preview did not identify v1.' }
            $null = & $readTerminalConfirmation
            & $readTerminalConfirmation
        }
        if (-not $result.Success) { throw "Stopped at $($result.Stage). $($result.Reason)" }
        $result.Success | Should Be $true
        $result.BackupVerified | Should Be $true
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
        $script:workerSessions.Contains('confirm:one-session') | Should Be $true
        Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -like 'Deployment approval accepted*' }
        Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -like 'Creating and verifying backup*' }
    }

    It 'stops on No, cancellation, or timeout and reports a lost approval reply as uncertain' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($case in @(
            @{ Frame = @{ Status = 'OK'; Approved = $false }; Status = 'CANCELLED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'OperatorCancelled' }; Status = 'CANCELLED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'ConfirmationTimedOut' }; Status = 'BLOCKED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'SshFailed' }; Status = 'UNVERIFIED'; Outcome = 'UNVERIFIED' },
            @{ Frame = @{ Status = 'OK'; Approved = 'true' }; Status = 'UNVERIFIED'; Outcome = 'UNVERIFIED' }
        )) {
            $script:steps.Clear()
            $script:terminalResult = $case.Frame
            $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
                param($preview, $readTerminalConfirmation)
                & $readTerminalConfirmation
            }
            $result.Stage | Should Be Confirmation
            $result.Status | Should Be $case.Status
            $result.DeploymentOutcome | Should Be $case.Outcome
            $result.BackupStatus | Should Be 'NOT RUN'
            $result.ComposeOutcome | Should Be 'NOT RUN'
            if ($case.Outcome -eq 'UNVERIFIED') { $result.Uncertainty | Should Match 'Check the target state before retrying' }
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm'
        }
    }

    It 'reports a failed or unacknowledged backup after terminal approval and skips Compose' {
        $script:type = 'Update'
        $script:terminalApproved = $true
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        Mock Invoke-RemoteBackup { @{ Status = $script:failedBackupStatus } }
        foreach ($backupStatus in 'IntegrityFailure','Unverified') {
            $script:steps.Clear()
            $script:terminal.HasExited = $false
            $script:failedBackupStatus = $backupStatus
            $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
                param($preview, $readTerminalConfirmation)
                & $readTerminalConfirmation
            }
            $result.Stage | Should Be Backup
            $result.BackupStatus | Should Be $backupStatus
            $result.Reason | Should Match 'required backup'
            $result.DeploymentOutcome | Should Be $(if ($backupStatus -eq 'Unverified') { 'UNVERIFIED' } else { 'NOT STARTED' })
            $result.ComposeOutcome | Should Be 'NOT RUN'
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect'
        }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 2 -Exactly -ParameterFilter { $Operation -eq 'Create' }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly -ParameterFilter { $Operation -eq 'Verify' }
    }

    It 'does not prompt for unverified denial, unrelated failures or a batch call' {
        foreach ($status in 'PermissionDenied','DockerMissing','ComposeMissing','DaemonConnectionFailed','InvalidRemoteOutput','SshFailed') {
            $script:ordinaryFailure = @{ Status = $status }
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { throw 'Unexpected sudo prompt' }
            $result.InspectionCode | Should Be $status
            $result.SudoDockerAccess | Should Be 'NOT REQUESTED'
        }
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.SudoDockerAccess | Should Be 'AVAILABLE WITH CONSENT'
        $script:steps.Contains('confirm') | Should Be $false
    }

    It 'backs up and verifies before staging an update' {
        $script:type = 'Update'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Success | Should Be $true
        $result.PreviousImageId | Should Be 'sha256:previous'
        $result.BackupVerified | Should Be $true
        $script:readinessPlan.BackupFiles[0] | Should Be '/srv/fixture/compose.yaml'
        $script:readinessPlan.RequiredPorts.Count | Should Be 0
        $script:preview.Backup | Should Match $result.BackupId
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
    }

    It 'requires the new port to be free when an update changes its published port' {
        $script:type = 'Update'
        $script:previousPort = 8081
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Success | Should Be $true
        $script:readinessPlan.RequiredPorts[0] | Should Be 8080
    }

    It 'blocks a failed gate and honours a declined confirmation without writes' {
        $script:ready = 'BLOCKED'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Status | Should Be BLOCKED
        ($script:steps -join ',') | Should Be 'inspect,preflight'
        $script:steps.Clear()
        $script:ready = 'READY'
        (Invoke-QuickDeploy selected $script:quickPlan { 'yes' }).Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,preflight'
    }

    It 'reports invalid Compose, a project conflict and a missing cached image separately' {
        $script:inspectStatus = 'InvalidCompose'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Reason | Should Match 'Compose did not validate'
        $script:inspectStatus = 'ProjectConflict'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Reason | Should Match 'could not be attributed'
        $script:inspectStatus = 'OK'
        $script:imageStatus = 'ImageUnavailable'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Reason | Should Match 'daemon cache'
        $script:steps.Contains('confirm') | Should Be $false
    }

    It 'stops after an approved effective binding changes' {
        $script:changed = $true
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Recheck
        $result.Reason | Should Match 'Port'
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect'
    }

    It 'stops on backup creation or integrity verification failure' {
        $script:type = 'Update'
        foreach ($failure in 'Create','Verify') {
            $script:steps.Clear()
            $script:backupFailure = $failure
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
            $result.Stage | Should Be Backup
            $result.BackupStatus | Should Be IntegrityFailure
            $result.BackupVerified | Should Be $false
            $result.BackupId | Should Match '^[a-f0-9]{32}$'
            $script:steps.Contains('prepare') | Should Be $false
        }
    }

    It 'cleans staging on confirmed transfer or content failure and skips dependent steps' {
        $script:transferSuccess = $false
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Stage | Should Be Transfer
        ($script:steps -join ',') | Should Match 'upload,cleanup$'
        $script:steps.Clear()
        $script:transferSuccess = $true
        $script:applyStatus = 'StagedContentMismatch'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Reason | Should Match 'Staged bytes differ'
        $result.DeploymentOutcome | Should Be 'NOT STARTED'
        ($script:steps -join ',') | Should Match 'upload,apply,cleanup$'
    }

    It 'observes after an ambiguous apply and retains staging and the verified backup' {
        $script:type = 'Update'
        $script:applyStatus = 'TransportUnverified'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Status | Should Be UNVERIFIED
        $result.Success | Should Be $false
        $result.Observation.ActiveFile | Should Be Approved
        $result.BackupVerified | Should Be $true
        $result.StagingPath | Should Match '/compose.yaml$'
        ($script:steps -join ',') | Should Match 'apply,observe$'
    }

    It 'reports image, health and version failures after Compose returns successfully' {
        $script:verifyStatus = 'RunningImageMismatch'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Verify
        $result.Success | Should Be $false
        $script:verifyStatus = 'OK'
        $script:health = 'FAIL'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Stage | Should Be Health
        $script:health = 'PASS'
        $script:version = 'FAIL'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Version
        $result.Reason | Should Match 'did not match'
        $result.DeploymentOutcome | Should Be UNVERIFIED
    }

    It 'uses the menu sudo prompt and then separately asks for deployment confirmation' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:terminalApproved = $false
        $script:menuQueue = New-Object 'Collections.Generic.Queue[int]'
        @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
        Mock Show-Menu { $script:menuQueue.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Mock Show-DeploymentPreflight {}
        Mock Clear-Host {}
        Mock Write-Host {}
        Mock Out-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-DevOpsMessage { if ($Level -eq 'ERROR') { $script:steps.Add($Message) } }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Local Compose*' { $script:quickPlan.ComposeFile }
                'Canonical absolute*' { $script:quickPlan.TargetDirectory }
                'Stable Compose*' { $script:quickPlan.Project }
                'Expected Compose*' { $script:quickPlan.Service }
                'Prebuilt Docker*' { $script:quickPlan.Image }
                'HTTP health*' { $script:quickPlan.HealthPath }
                'HTTP version*' { '' }
                'Retry Docker operations*' { $script:steps.Add('sudo menu'); 'yes' }
                'Approve the displayed Quick Deploy*' { throw 'PowerShell must leave console input to OpenSSH.' }
            }
        }
        Start-DevOpsCLI
        ($script:steps -join ',') | Should Be 'inspect,sudo menu,inspect,preflight,sudo checks,confirm'
        $script:workerSessions.Contains('confirm:one-session') | Should Be $true
        Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Retry Docker operations with sudo? [y/N]' }
        Assert-MockCalled Get-SSHConfig -Scope It -Times 1 -Exactly
        Assert-MockCalled Show-DeploymentPreflight -Scope It -Times 1 -Exactly
    }

    Context 'Deployment profiles through the main menu' {
        BeforeEach {
            $script:profilePath = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
            $script:v2Path = Join-Path $TestDrive 'compose-v2.yaml'
            [IO.File]::WriteAllText($script:v2Path, 'v2 fixture bytes')
            $script:usingSaved = $false
            $script:confirmRun = 'y'
            $script:saveChoice = 'y'
            $script:profileName = 'quick-deploy-demo'
            $script:messages = [Collections.Generic.List[string]]::new()
            Mock Get-DeploymentProfileStorePath { $script:profilePath }
            Mock Show-Menu { $script:menuQueue.Dequeue() }
            Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
            Mock Show-DeploymentPreflight {}
            Mock Clear-Host {}
            Mock Write-Host {}
            Mock Out-Host {}
            Mock Wait-DevOpsInput {}
            Mock Write-DevOpsMessage { $script:messages.Add($Message) }
            Mock Read-Host {
                switch -Wildcard ($Prompt) {
                    'Local Compose*' { if ($script:usingSaved) { '' } else { './candidate.yaml' } }
                    'Enter a replacement local Compose*' { $script:v2Path }
                    'Canonical absolute*' { if ($script:usingSaved) { '' } else { $script:quickPlan.TargetDirectory } }
                    'Stable Compose*' { if ($script:usingSaved) { '' } else { $script:quickPlan.Project } }
                    'Expected Compose*' { if ($script:usingSaved) { '' } else { $script:quickPlan.Service } }
                    'Prebuilt Docker*' { if ($script:usingSaved) { 'fixture/demo:v2' } else { 'fixture/demo:v1' } }
                    'HTTP health*' { if ($script:usingSaved) { '' } else { '/health' } }
                    'HTTP version*' { if ($script:usingSaved) { '' } else { '/version' } }
                    'Expected version*' { if ($script:usingSaved) { 'v2' } else { 'v1' } }
                    'Approve the displayed Quick Deploy*' { $script:steps.Add('confirm'); $script:confirmRun }
                    'Save deployment inputs*' { $script:saveChoice }
                    'New deployment profile name*' { $script:profileName }
                    default { '' }
                }
            }
        }

        It 'saves verified v1, reloads in fresh PowerShell, and gates a v2 update with unsaved overrides' {
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Push-Location -LiteralPath $TestDrive
            try { Start-DevOpsCLI }
            finally { Pop-Location }
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,prepare,upload,apply,verify,cleanup'
            $original = Read-DeploymentProfileStore
            $profile = $original.Profiles[0]
            $profile.Name | Should Be 'quick-deploy-demo'
            $profile.Plan.ComposeFile | Should Be $script:quickPlan.ComposeFile
            $profile.Plan.Image | Should Be 'fixture/demo:v1'
            $profile.Plan.ExpectedVersion | Should Be 'v1'

            $entry = (Join-Path $root 'devops.ps1').Replace("'", "''")
            $storePath = $script:profilePath.Replace("'", "''")
            $command = "`$ProgressPreference = 'SilentlyContinue'; . '$entry'; function Get-DeploymentProfileStorePath { '$storePath' }; (Read-DeploymentProfileStore).Profiles[0].Plan.Image"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $reloaded = & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
            $LASTEXITCODE | Should Be 0
            $reloaded | Should Be 'fixture/demo:v1'

            [IO.File]::Delete($profile.Plan.ComposeFile)
            $script:usingSaved = $true
            $script:saveChoice = ''
            $script:type = 'Update'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            ($script:messages -join ' ') | Should Match 'Local Compose file.*candidate.yaml'
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
            $script:lastCompose | Should Be 'v2 fixture bytes'
            $script:lastVerification.Image | Should Be 'fixture/demo:v2'
            $script:lastVerification.Directory | Should Be $profile.Plan.TargetDirectory
            $script:lastVerification.Project | Should Be $profile.Plan.Project
            $script:lastVerification.Service | Should Be $profile.Plan.Service
            $script:lastVerification.HealthPath | Should Be '/health'
            $script:lastVerification.VersionPath | Should Be '/version'
            $script:lastVerification.VersionHash | Should Be 'fb04dcb6970e4c3d1873de51fd5a50d7bb46b3383113602665c350ec40b5f990'
            (Read-DeploymentProfileStore).Raw | Should Be $original.Raw

            $script:saveChoice = 'n'
            $script:profileName = 'release-v2'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $profiles = (Read-DeploymentProfileStore).Profiles
            ($profiles | Where-Object Name -eq 'release-v2').Plan.Image | Should Be 'fixture/demo:v2'
            ($profiles | Where-Object Id -eq $profile.Id).Plan.Image | Should Be 'fixture/demo:v1'

            $script:saveChoice = 'u'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $updated = (Read-DeploymentProfileStore).Profiles | Where-Object Name -eq $profile.Name
            $updated.Id | Should Be $profile.Id
            $updated.Plan.ComposeFile | Should Be $script:v2Path
            $updated.Plan.ExpectedVersion | Should Be 'v2'
        }

        It 'offers no save for cancelled or failed deployments and reports a separate save failure after success' {
            Push-Location -LiteralPath $TestDrive
            try {
                foreach ($outcome in 'cancel', 'fail', 'save failure') {
                    $script:steps.Clear()
                    $script:menuQueue = [Collections.Generic.Queue[int]]::new()
                    @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
                    $script:confirmRun = if ($outcome -eq 'cancel') { 'n' } else { 'y' }
                    $script:health = if ($outcome -eq 'fail') { 'FAIL' } else { 'PASS' }
                    if ($outcome -eq 'save failure') { [IO.File]::WriteAllText($script:profilePath, 'invalid store') }
                    Start-DevOpsCLI
                    if ($outcome -ne 'save failure') { [IO.File]::Exists($script:profilePath) | Should Be $false }
                }
            }
            finally { Pop-Location }
            ($script:steps -join ',') | Should Match 'apply,verify,cleanup$'
            ($script:messages -join ' ') | Should Match 'Deployment verified. Profile save failed'
            [IO.File]::ReadAllText($script:profilePath) | Should Be 'invalid store'
            Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Save deployment inputs*' }
        }

        It 'requires a replacement for a stale SSH alias and preserves the saved profile when the run is cancelled' {
            $record = New-DeploymentProfileRecord ('1' * 32) 'old target' 'old-alias' $script:quickPlan
            Write-DeploymentProfileStore (Read-DeploymentProfileStore) $record
            $original = Read-DeploymentProfileStore
            $script:usingSaved = $true
            $script:confirmRun = 'n'
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,1,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            ($script:messages -join ' ') | Should Match 'old-alias.*unavailable'
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm'
            (Read-DeploymentProfileStore).Raw | Should Be $original.Raw
            Assert-MockCalled Read-Host -Scope It -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Save deployment inputs*' }
        }
    }
}

Describe 'Quick Deploy SSH worker envelope' {
    It 'distinguishes a worker state result, invalid stdout and an SSH failure' {
        Mock Invoke-SSHCommand {
            if ($script:workerExit -eq 0) {
                $inputPipe = [IO.MemoryStream]::new()
                $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($script:workerOutput))
                & $StreamAction $inputPipe $outputPipe
            }
            [pscustomobject]@{ ExitCode = $script:workerExit; StreamFailed = $script:workerExit -ne 0; Error = 'Connection closed.' }
        }
        $source = [byte[]]@(1)
        $request = @{ Action = 'inspect'; Length = $source.Length }
        $script:workerExit = 0
        $script:workerOutput = '{"Published":false,"Status":"ServiceNotRunning"}'
        (Invoke-QuickDeployWorker selected $request $source).Status | Should Be ServiceNotRunning
        $script:workerOutput = ''
        (Invoke-QuickDeployWorker selected $request $source).Status | Should Be InvalidRemoteOutput
        $script:workerExit = 255
        $result = Invoke-QuickDeployWorker selected $request $source
        $result.Status | Should Be SshFailed
        $result.ExitCode | Should Be 255
    }

    It 'uses the shared non-PTY transport and sends source bytes outside the command line' {
        $script:received = $null
        Mock Invoke-SSHCommand {
            $script:envelope = $Command
            $inputPipe = [IO.MemoryStream]::new()
            $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes('{"Published":false,"Status":"OK"}'))
            & $StreamAction $inputPipe $outputPipe
            $script:received = [Text.Encoding]::UTF8.GetString($inputPipe.ToArray())
            [pscustomobject]@{ ExitCode = 0; StreamFailed = $false }
        }
        $source = [Text.Encoding]::UTF8.GetBytes('private fixture value')
        (Invoke-QuickDeployWorker -HostAlias selected -Request @{ Action = 'inspect'; Length = $source.Length } -Source $source).Status | Should Be OK
        $script:received | Should Be 'private fixture value'
        $script:envelope | Should Not Match 'private fixture value|["\r\n]'
        $script:envelope.Length | Should BeLessThan 28000
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $BatchMode -and $NoRemoteTerminal -and $HostAlias -eq 'selected' }
    }

    It 'opens one terminal while relaying inspection and verification over non-terminal SSH' {
        $script:relayed = $null
        $script:terminalCommand = $null
        Mock Get-QuickDeployConsoleState { }
        Mock Invoke-SSHCommand {
            if ($QuickDeployTerminal) {
                $script:terminalCommand = $Command
                return [pscustomobject]@{ HasExited = $false }
            }
            $output = '{"Published":false,"Status":"OK"}'
            if ($StreamAction) {
                $inputPipe = [IO.MemoryStream]::new()
                $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($output))
                & $StreamAction $inputPipe $outputPipe
                $script:relayed = [Text.Encoding]::UTF8.GetString($inputPipe.ToArray())
            }
            [pscustomobject]@{ ExitCode = 0; Success = $true; Output = $output; StreamFailed = $false }
        }
        $source = [Text.Encoding]::UTF8.GetBytes('private fixture value')
        $request = @{ Action = 'inspect'; SudoSocket = 'a' * 64; Length = $source.Length }
        $session = Start-QuickDeploySudoSession selected $request
        (Invoke-QuickDeployWorker selected $request $source -InteractiveAuthentication -SudoSession $session).Status | Should Be OK
        $request.Action = 'verify'
        (Invoke-QuickDeployWorker selected $request -InteractiveAuthentication -SudoSession $session).Status | Should Be OK
        $session.Terminal.HasExited = $true
        $request.Action = 'observe'
        (Invoke-QuickDeployWorker selected $request -InteractiveAuthentication -SudoSession $session).Status | Should Be SudoSessionLost
        $script:relayed | Should Be 'private fixture value'
        $script:terminalCommand | Should Match '^timeout --foreground --kill-after=3s 900s bash'
        $script:terminalCommand | Should Not Match 'private fixture value'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $QuickDeployTerminal }
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 3 -Exactly -ParameterFilter { $NoRemoteTerminal -and $BatchMode }
    }

}

Describe 'Quick Deploy OpenSSH terminal' {
    It 'closes stdin on command-only batch relays and preserves the byte stream for Inspect' {
        function Invoke-QuickDeployTestSsh {
            $script:relayArguments = $args
            $global:LASTEXITCODE = 0
        }
        Mock Get-Command { [pscustomobject]@{ Source = 'Invoke-QuickDeployTestSsh' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Invoke-SSHStream { $script:streamArguments = $Arguments }
        $null = Invoke-SSHCommand -HostAlias selected -Command 'true' -NoRemoteTerminal -BatchMode
        ($script:relayArguments -join ' ') | Should Match '-T -n -- selected true$'
        $null = Invoke-SSHCommand -HostAlias selected -Command 'true' -NoRemoteTerminal -BatchMode -StreamAction {}
        ($script:streamArguments -join ' ') | Should Match '-T -- selected true$'
    }

    It 'uses the attached SSH launcher with strict OpenSSH options and a forced remote PTY' {
        $script:nativeArguments = $null
        Mock Get-Command { [pscustomobject]@{ Source = 'ssh-fixture.exe' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Start-SSHInteractiveProcess {
            if ($CaptureOutput) { throw 'Quick Deploy must inherit the terminal output.' }
            $script:nativeArguments = $Arguments
            [pscustomobject]@{ HasExited = $false }
        }
        $command = New-QuickDeployCommand 'fixture' @{ Action = 'session' } -Terminal
        $null = Invoke-SSHCommand -HostAlias selected -Command $command -QuickDeployTerminal
        ($script:nativeArguments -join ' ') | Should Match 'StrictHostKeyChecking=yes.*BatchMode=no.*ClearAllForwardings=yes.*ForwardAgent=no.*ControlPath=none.*-tt -- selected'
        $script:nativeArguments[-1] | Should Be $command
        { Invoke-SSHCommand -HostAlias selected -Command $command -QuickDeployTerminal -BatchMode } | Should Throw
    }

    It 'refuses to start SSH when console input or output is unavailable' {
        Mock Get-QuickDeployConsoleState { throw 'Quick Deploy sudo needs an interactive Windows console.' }
        Mock Invoke-SSHCommand { throw 'SSH should not be launched' }
        { Start-QuickDeploySudoSession selected @{ Action = 'inspect' } } | Should Throw 'interactive Windows console'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
    }
}
