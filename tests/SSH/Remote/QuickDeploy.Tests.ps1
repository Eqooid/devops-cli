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
                confirm { @{ Status = 'OK'; Approved = $script:terminalApproved } }
                inspect {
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
            $result.Reason | Should Be (Get-QuickDeployReason $reason)
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
        }
    }

    It 'backs up the old Compose file after approval in the active sudo terminal' {
        $script:type = 'Update'
        $script:terminalApproved = $true
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
            param($preview, $readTerminalConfirmation)
            if ($preview.PreviousVersion -cne 'fixture/demo:v1') { throw 'The preview did not identify v1.' }
            & $readTerminalConfirmation
        }
        if (-not $result.Success) { throw "Stopped at $($result.Stage). $($result.Reason)" }
        $result.Success | Should Be $true
        $result.BackupVerified | Should Be $true
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
        $script:workerSessions.Contains('confirm:one-session') | Should Be $true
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
        @(16,3,1,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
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
}

Describe 'Quick Deploy SSH worker envelope' {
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
