$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Deployment preflight' {
    BeforeEach {
        $script:plan = @{
            Mode = 'Artifact'; Deployment = 'First'; TargetDirectory = "/srv/app's [1]"
            AllowCreateTarget = $true; ArtifactPath = (Join-Path $root 'README.md'); Runtime = 'bash'
            RequiredPorts = @(); RequiredEndpoints = @(); EnvironmentFiles = @()
        }
        $script:frames = @(
            'SSH OK 1000', 'Ubuntu OK', 'Destination Creatable', 'FirstState Absent', 'Storage OK 1000000 50 a0b1',
            'Runtime OK', 'AptMetadata OK 1780000000 60', 'AptUpdates OK 0', 'Reboot Clear', 'ImageCache OK'
        )
        $script:probeExit = 0
        $script:daemonState = 'OK'
        $script:listenerState = 'NoMatch'
        $script:endpointState = 'OK'
        $script:firewallState = 'PASS'
        $script:backupReady = $true
        $script:proposed = $null
        Mock Initialize-SSHAuthentication { }
        Mock Invoke-SSHCommand {
            $script:proposed = $Command
            [pscustomobject]@{
                Success = $script:probeExit -eq 0; ExitCode = $script:probeExit
                Output = ($script:frames | ForEach-Object { "DEVOPS_PREFLIGHT $_" }) -join [char]10
            }
        }
        Mock Get-RemoteServerHealth {
            [pscustomobject]@{ Sections = @('Identity','CPU','Memory','Storage' | ForEach-Object {
                [pscustomobject]@{ Check = $_; Status = 'OK'; Measurements = @{ AvailableBytes = 999999999 } }
            }) }
        }
        Mock Get-RemoteServerSecurity {
            [pscustomobject]@{ Status = 'WARN'; Checks = @('Firewall','SSHConfiguration','SSHAuthentication','Listeners','Identity','DeploymentDirectory' | ForEach-Object {
                $state = if ($_ -eq 'Firewall') { $script:firewallState } else { 'PASS' }
                [pscustomobject]@{ Check = $_; Status = $state; Reason = 'Fixture audit evidence' }
            }) }
        }
        Mock Get-RemoteLog {
            [pscustomobject]@{ Status = 'PASS'; Count = 0; CountIsExact = $true; Entries = 'fixture secret log content' }
        }
        Mock Get-RemoteNetworkDiagnostics {
            $state = if ($Check -eq 'Listeners') { $script:listenerState } else { $script:endpointState }
            [pscustomobject]@{ TransportStatus = 'OK'; Sections = @([pscustomobject]@{ Check = $Check; Status = $state }) }
        }
        Mock Get-RemoteDocker {
            [pscustomobject]@{ Checks = @(
                [pscustomobject]@{ Check = 'DockerCli'; Status = 'OK'; Observations = @{ Available = $true } }
                [pscustomobject]@{ Check = 'Compose'; Status = 'UNAVAILABLE'; Reason = 'ComposeMissing' }
                [pscustomobject]@{ Check = 'Daemon'; Status = $script:daemonState; Reason = 'PermissionDenied'; Observations = @{ Accessible = ($script:daemonState -eq 'OK') } }
            ) }
        }
        Mock Invoke-RemoteBackup {
            if ($Operation -ne 'Plan') { throw 'Unexpected state-changing backup operation.' }
            if ($script:backupReady) { [pscustomobject]@{ Success = $true; Status = 'Success' } }
            else { [pscustomobject]@{ Success = $false; Status = 'AccessRestricted'; Error = 'The selected source file is unreadable.' } }
        }
    }

    It 'checks Docker and the image cache through the approved sudo socket with ordinary host probes' {
        $script:plan.Mode = 'Docker'
        $script:plan.Remove('ArtifactPath')
        $script:plan.Remove('Runtime')
        $script:plan.ImageReference = 'fixture/demo:v1'
        $script:plan.RequireCompose = $true
        $script:approved = 'a' * 64
        Mock Get-RemoteDocker {
            [pscustomobject]@{ Checks = @('DockerCli','Compose','Daemon','ImageCache' | ForEach-Object {
                [pscustomobject]@{ Check = $_; Status = 'OK'; Observations = @{ Available = $true; Accessible = $true } }
            }) }
        }
        $result = Invoke-DeploymentPreflight selected $script:plan -InteractiveAuthentication -DockerSudoSocket $script:approved
        ($result.Checks | Where-Object Check -eq Docker.Daemon).Reason | Should Match 'approved sudo mode'
        ($result.Checks | Where-Object Check -eq Source.ImageCache).Status | Should Be PASS
        Assert-MockCalled Get-RemoteDocker -Scope It -Times 1 -Exactly -ParameterFilter {
            $SudoSocket -eq $script:approved -and $DeploymentImage -eq 'fixture/demo:v1' -and -not $LocalDaemon
        }
        $encoded = [regex]::Match($script:proposed, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | Should Not Match 'fixture/demo:v1'
        (Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $script:approved).Status | Should Be BLOCKED

        $result = Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $script:approved -QuickDeployDockerCheck {
            [pscustomobject]@{ Checks = @('DockerCli','Compose','Daemon','ImageCache' | ForEach-Object {
                [pscustomobject]@{ Check = $_; Status = 'OK'; Observations = @{ Available = $true; Accessible = $true } }
            }) }
        }
        ($result.Checks | Where-Object Check -eq Docker.Daemon).Status | Should Be PASS
        ($result.Checks | Where-Object Check -eq Source.ImageCache).Status | Should Be PASS
        Assert-MockCalled Get-RemoteDocker -Scope It -Times 1 -Exactly
    }

    It 'distinguishes a missing sudo cache image from an unavailable check' {
        $script:plan.Mode = 'Docker'
        $script:plan.Remove('ArtifactPath')
        $script:plan.Remove('Runtime')
        $script:plan.ImageReference = 'fixture/demo:v2'
        $script:plan.RequireCompose = $true
        $socketId = 'a' * 64
        $missing = Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $socketId -QuickDeployDockerCheck {
            [pscustomobject]@{ Checks = @([pscustomobject]@{ Check = 'ImageCache'; Status = 'FAILED'; Reason = 'ImageUnavailable' }) }
        }
        $finding = $missing.Checks | Where-Object Check -eq Source.ImageCache
        $finding.Status | Should Be FAIL
        $finding.Reason | Should Match 'fixture/demo:v2'
        $unavailable = Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $socketId -QuickDeployDockerCheck {
            [pscustomobject]@{ FailureMessage = 'Ubuntu sudo requires fresh authentication.' }
        }
        $finding = $unavailable.Checks | Where-Object Check -eq Source.ImageCache
        $finding.Status | Should Be UNVERIFIED
        $finding.Reason | Should Match 'requires fresh authentication'
        $deferred = Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $socketId -QuickDeployImageState Missing -QuickDeployDockerCheck {
            [pscustomobject]@{ Checks = @(
                [pscustomobject]@{ Check = 'DockerCli'; Status = 'OK'; Observations = @{ Available = $true } }
                [pscustomobject]@{ Check = 'Compose'; Status = 'OK'; Observations = @{ Available = $true } }
                [pscustomobject]@{ Check = 'Daemon'; Status = 'OK'; Observations = @{ Accessible = $true } }
                [pscustomobject]@{ Check = 'ImageCache'; Status = 'FAILED'; Reason = 'ImageUnavailable' }
            ) }
        }
        ($deferred.Checks | Where-Object Check -eq Source.ImageCache).Reason | Should Match 'after approval'
        $deferred.Status | Should Match '^READY'
        $unavailable = Invoke-DeploymentPreflight selected $script:plan -DockerSudoSocket $socketId -QuickDeployImageState Missing -QuickDeployDockerCheck {
            [pscustomobject]@{ FailureMessage = 'Ubuntu sudo requires fresh authentication.' }
        }
        $unavailable.Status | Should Be BLOCKED
        ($unavailable.Checks | Where-Object Check -eq Source.ImageCache).Status | Should Be UNVERIFIED
    }

    It 'validates a ready artifact plan, uses one SSH alias, and safely quotes the literal path' {
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Status | Should Be 'READY'
        ($result.Checks | Where-Object Check -eq Backup).Status | Should Be 'NOT APPLICABLE'
        ($result.Checks | Where-Object Check -eq Docker).Status | Should Be 'NOT APPLICABLE'
        $result.CheckedAtUtc.GetType().Name | Should Be 'DateTimeOffset'
        @($result.Checks | Where-Object Target -ne selected).Count | Should Be 0
        $script:proposed -match 'printf %s ([A-Za-z0-9+/=]+)' | Should Be $true
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
        $decoded.Split([char]10)[0] | Should BeExactly "set -- '/srv/app'\''s [1]' 'First' 'yes' 'bash' ''"
        ($result | ConvertTo-Json -Depth 9) | Should Not Match 'fixture secret log content'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $HostAlias -eq 'selected' -and $BatchMode -and $NoRemoteTerminal }
        Assert-MockCalled Get-RemoteDocker -Scope It -Times 0 -Exactly
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly
        Assert-MockCalled Initialize-SSHAuthentication -Scope It -Times 0 -Exactly
    }

    It 'blocks invalid local configuration before SSH and reports omissions and bad endpoint fields' {
        $script:plan.Remove('RequiredPorts')
        $script:plan.RequiredEndpoints = @('https://user:secret@example.com:443')
        $script:plan.ArtifactPath = 'no-such-file'
        $status = Invoke-DeploymentPreflight selected $script:plan -InteractiveAuthentication
        $status.Status | Should Be 'BLOCKED'
        ($status.Blockers.Check -join ' ') | Should Match 'Configuration.RequiredPorts'
        ($status.Blockers.Check -join ' ') | Should Match 'Configuration.RequiredEndpoints\[1\]'
        ($status.Blockers.Check -join ' ') | Should Match 'Configuration.ArtifactPath'
        ($status | ConvertTo-Json -Depth 9) | Should Not Match 'user:secret'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
        Assert-MockCalled Initialize-SSHAuthentication -Scope It -Times 0 -Exactly
    }

    It 'keeps an advisory security finding as a warning and blocks the same finding when required' {
        $script:firewallState = 'WARN'
        (Invoke-DeploymentPreflight selected $script:plan).Status | Should Be 'READY WITH WARNINGS'
        $script:plan.RequiredSecurityChecks = @('Firewall')
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Status | Should Be 'BLOCKED'
        $result.Blockers[0].Check | Should Be 'Security.Firewall'
        $result.Blockers[0].Evidence.Status | Should Be 'WARN'
        $script:firewallState = 'PARTIAL'
        (Invoke-DeploymentPreflight selected $script:plan).Blockers[0].Verification | Should Be 'Unverified'
    }

    It 'retains local evidence after SSH failure and makes no dependent collector calls' {
        $script:frames = @()
        $script:probeExit = 255
        $script:plan.RequiredPorts = @(443)
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Status | Should Be 'BLOCKED'
        ($result.Checks | Where-Object Check -eq Source.Artifact).Status | Should Be 'PASS'
        ($result.Blockers | Where-Object Check -eq SSH).Evidence.ExitCode | Should Be 255
        ($result.Blockers | Where-Object Check -eq Network.Port.443).Verification | Should Be 'Unverified'
        ($result.Blockers | Where-Object Check -eq Backup).Verification | Should Be 'Unverified'
        Assert-MockCalled Get-RemoteServerHealth -Scope It -Times 0 -Exactly
        Assert-MockCalled Get-RemoteServerSecurity -Scope It -Times 0 -Exactly
        Assert-MockCalled Get-RemoteLog -Scope It -Times 0 -Exactly
        Assert-MockCalled Get-RemoteNetworkDiagnostics -Scope It -Times 0 -Exactly
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly
    }

    It 'retains completed probe and independent evidence after a later collector fails' {
        $script:probeExit = 124
        $script:frames = @($script:frames | Where-Object { $_ -notlike 'Storage*' })
        Mock Get-RemoteServerSecurity { throw 'fixture error' }
        $script:plan.RequiredSecurityChecks = @('SSHConfiguration')
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Status | Should Be 'BLOCKED'
        ($result.Checks | Where-Object Check -eq SSH).Status | Should Be 'PASS'
        ($result.Checks | Where-Object Check -eq Health.Storage).Status | Should Be 'PASS'
        ($result.Blockers.Check -join ' ') | Should Match 'Storage'
        ($result.Blockers.Check -join ' ') | Should Match 'Security.SSHConfiguration'
        ($result.Checks | Where-Object Check -eq Maintenance.RecentErrors).Status | Should Be 'PASS'
    }

    It 'applies thresholds to the destination filesystem and requires environment file metadata' {
        $script:plan.MinimumFreeBytes = 2000000
        $script:plan.EnvironmentFiles = @('/srv/environment-one','/srv/environment-two')
        $script:frames += 'Environment.1 OK', 'Environment.2 Unknown'
        $result = Invoke-DeploymentPreflight selected $script:plan
        ($result.Blockers | Where-Object Check -eq Storage).Evidence.AvailableBytes | Should Be 1000000
        ($result.Checks | Where-Object Check -eq Environment.1).Status | Should Be 'PASS'
        ($result.Blockers | Where-Object Check -eq Environment.2).Verification | Should Be 'Unverified'
    }

    It 'skips Compose for Docker-only plans and blocks restricted ordinary daemon access' {
        $script:plan.Mode = 'Docker'
        $script:plan.Remove('ArtifactPath')
        $script:plan.Remove('Runtime')
        $script:plan.ImageReference = '[::1]:5000/apps/demo:V1'
        $script:plan.RequireCompose = $false
        (Invoke-DeploymentPreflight selected $script:plan).Status | Should Be 'READY'
        Assert-MockCalled Get-RemoteDocker -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $Operation -eq 'Check' -and $LocalDaemon -and $SkipCompose -and -not $SudoSocket
        }
        $script:daemonState = 'RESTRICTED'
        $result = Invoke-DeploymentPreflight selected $script:plan
        ($result.Blockers | Where-Object Check -eq Docker.Daemon).Verification | Should Be 'Unverified'
        $script:daemonState = 'OK'
        $script:plan.RequireCompose = $true
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Blockers[0].Check | Should Be 'Docker.Compose'
        $result.Blockers[0].NextStep | Should Match 'Quick Docker Setup'
        Assert-MockCalled Get-RemoteDocker -Scope It -Times 1 -Exactly -ParameterFilter { -not $SkipCompose -and -not $SudoSocket }
    }

    It 'distinguishes a confirmed free-port conflict from unknown ownership on an update' {
        $script:plan.Deployment = 'Update'
        $script:plan.AllowCreateTarget = $false
        $script:plan.BackupFiles = @('/srv/app/file')
        $script:plan.RequiredPorts = @(444)
        $script:plan.ApplicationPorts = @(445)
        $script:plan.RequiredEndpoints = @('[::1]:8443')
        $script:listenerState = 'OK'
        $script:endpointState = 'Refused'
        $result = Invoke-DeploymentPreflight selected $script:plan
        ($result.Blockers | Where-Object Check -eq Network.Port.444).Status | Should Be 'FAIL'
        ($result.Blockers | Where-Object Check -eq Network.Port.445).Status | Should Be 'UNVERIFIED'
        ($result.Blockers | Where-Object Check -eq Network.Endpoint.1).Status | Should Be 'FAIL'
        Assert-MockCalled Get-RemoteNetworkDiagnostics -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $Check -eq 'TCP' -and $Destination -eq '::1' -and $Port -eq '8443'
        }
    }

    It 'requires explicit sources and verifies updates through Backup Plan only' {
        $script:plan.Deployment = 'Update'
        $script:plan.AllowCreateTarget = $false
        $script:frames = @($script:frames | Where-Object { $_ -notlike 'Destination*' }) + 'Destination Present'
        (Invoke-DeploymentPreflight selected $script:plan).Blockers[0].Check | Should Be 'Configuration.BackupFiles'
        $script:plan.BackupFiles = @('/srv/app/file')
        (Invoke-DeploymentPreflight selected $script:plan).Status | Should Be 'READY'
        $script:backupReady = $false
        $result = Invoke-DeploymentPreflight selected $script:plan
        $result.Status | Should Be 'BLOCKED'
        $result.Blockers[0].Reason | Should Match 'unreadable'
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 2 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $Operation -eq 'Plan' -and $SourcePath[0] -eq '/srv/app/file'
        }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly -ParameterFilter { $Operation -ne 'Plan' }
    }

    It 'requires T20 effective permissions for an existing target' {
        $script:frames = @($script:frames | Where-Object { $_ -notlike 'Destination*' -and $_ -notlike 'FirstState*' }) +
            'Destination Present', 'FirstState Empty'
        Mock Get-RemoteServerSecurity {
            [pscustomobject]@{ Checks = @([pscustomobject]@{ Check = 'DeploymentDirectory'; Status = 'PARTIAL' }) }
        }
        (Invoke-DeploymentPreflight selected $script:plan).Blockers[0].Check | Should Be Security.DeploymentDirectory
    }

    It 'blocks an occupied first deployment and never treats backup as inapplicable' {
        $script:frames = @($script:frames | Where-Object { $_ -notlike 'FirstState*' }) + 'FirstState Occupied'
        $result = Invoke-DeploymentPreflight selected $script:plan
        ($result.Blockers | Where-Object Check -eq FirstState).Status | Should Be 'FAIL'
        ($result.Blockers | Where-Object Check -eq Backup).Status | Should Be 'UNVERIFIED'
    }

    It 'routes both main-menu actions and evaluates the same collected plan as the API' {
        $script:menuQueue = New-Object 'Collections.Generic.Queue[int]'
        @(16,2,1,1,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
        Mock Show-Menu { $script:menuQueue.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Mock Clear-Host { }
        Mock Write-Host { }
        Mock Wait-DevOpsInput { }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Deployment mode*' { 'Artifact' }
                'Deployment type*' { 'First' }
                'Canonical absolute*' { $script:plan.TargetDirectory }
                'May the deployment*' { 'y' }
                'Local artifact*' { $script:plan.ArtifactPath }
                'Required executable*' { 'bash' }
                default { '' }
            }
        }
        Mock Write-DevOpsMessage { }
        Mock Show-DeploymentPreflight { $script:menuReport = $Report }
        Start-DevOpsCLI
        $direct = Invoke-DeploymentPreflight selected $script:plan
        $script:menuReport.Status | Should Be $direct.Status
        (ConvertTo-Json -InputObject $script:menuReport.Checks -Depth 10) | Should Be (ConvertTo-Json -InputObject $direct.Checks -Depth 10)
        Assert-MockCalled Get-SSHConfig -Scope It -Times 1 -Exactly
        Assert-MockCalled Initialize-SSHAuthentication -Scope It -Times 1 -Exactly
        Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -like 'Configuration is valid*' }
    }

    It 'returns on profile cancellation or an empty profile list without SSH' {
        Mock Invoke-DevOpsAction { & $Action }
        Mock Read-DeploymentPlan { throw 'The menu should return before collecting a plan.' }
        Mock Show-Menu { $script:menuQueue.Dequeue() }
        Mock Write-DevOpsMessage { }
        $script:menuQueue = New-Object 'Collections.Generic.Queue[int]'
        @(1,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Show-DeploymentMenu
        @(1,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
        Mock Get-SSHConfig { }
        Show-DeploymentMenu
        Assert-MockCalled Read-DeploymentPlan -Scope It -Times 0 -Exactly
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
        Assert-MockCalled Initialize-SSHAuthentication -Scope It -Times 0 -Exactly
    }
}
