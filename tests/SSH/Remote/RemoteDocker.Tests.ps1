# Windows PowerShell 5.1 / Pester 3.4.0. SSH is mocked.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Docker diagnostics' {
    BeforeEach {
        $script:containerId = 'a' * 64
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        $script:operations = New-Object 'System.Collections.Generic.List[string]'
        $script:exitCode = 0
        $script:response = $null
        Mock Invoke-SSHCommand {
            $encoded = [regex]::Match($Command, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $worker = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
            $operation = [regex]::Match($worker, 'python3 - ([^<]+) <<').Groups[1].Value
            $script:operations.Add($operation)
            $check = @(
                @{ Check='DockerCli'; Status='OK'; Observations=@{ Version='Docker version 27.5.1'; Available=$true } }
                @{ Check='Compose'; Status='UNAVAILABLE'; Reason='ComposeMissing'; Observations=@{ Available=$false } }
                @{ Check='Daemon'; Status='OK'; Observations=@{ Accessible=$true } }
            )
            $list = @{ Check='Containers'; Status='PARTIAL'; Reason='HealthUnavailable'; Observations=@{ Rows=@(
                @{ Id=$script:containerId; Name='example'; Image='example:v1'; State='exited'; Health='unavailable' }
            ) } }
            $inspect = @{ Check='ContainerInspection'; Status='OK'; Observations=@{
                Image='example:v1'; State='running'; Health='healthy'; Env=@('TOKEN=fixture-secret')
                PublishedPorts=@(@{ ContainerPort='80/tcp'; HostIp='::'; HostPort='8080'; Extra='fixture-secret' })
            } }
            $checks = switch -Wildcard ($operation) {
                'Check' { $check }
                'Quick' { $check + $list }
                'List' { $list }
                'Inspect *' { $inspect }
                default { throw "Unexpected operation $operation" }
            }
            $output = @{ Checks=@($checks) } | ConvertTo-Json -Depth 8 -Compress
            if ($null -ne $script:response) { $output = $script:response }
            [pscustomobject]@{ Success=($script:exitCode -eq 0); ExitCode=$script:exitCode; Output=$output; Error='fixture-secret' }
        }
        Mock Show-Menu {
            if (-not $script:choices.Count) { throw "Unexpected menu $Title" }
            $script:choices.Dequeue()
        }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias='fixture' } }
        Mock Write-Host { }
        Mock Out-Host { }
        Mock Clear-Host { }
        Mock Wait-DevOpsInput { }
    }

    It 'collects reusable partial results without prompting in batch mode' {
        $report = Get-RemoteDocker -HostAlias fixture
        $report.HostAlias | Should Be fixture
        ($report.Checks.Status -join ',') | Should Be 'OK,UNAVAILABLE,OK,PARTIAL'
        $report.Checks[0].Observations.Version | Should Match 'Docker version'
        $report.Checks[1].Reason | Should Be ComposeMissing
        $report.Checks[2].Observations.Accessible | Should Be $true
        $report.Checks[3].Observations.Rows[0].State | Should Be exited
        Assert-MockCalled Show-Menu -Times 0 -Exactly -Scope It
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $HostAlias -eq 'fixture' -and $LogInspection -and $BatchMode -and -not $PrepareAuthentication -and -not $LogInspectionSudo
        }
    }

    It 'separates SSH failure from incompatible remote tooling and malformed output' {
        $script:exitCode = 255
        $report = Get-RemoteDocker -HostAlias fixture -Operation Check
        ($report.Checks.Reason -join ',') | Should Be 'SshFailed,SshFailed,SshFailed'
        ($report | ConvertTo-Json -Depth 8) | Should Not Match 'fixture-secret'
        $script:exitCode = 127
        (Get-RemoteDocker -HostAlias fixture -Operation List).Checks[0].Reason | Should Be RemoteToolsMissing
        $script:exitCode = 0
        $script:response = '{"Checks":[]}'
        (Get-RemoteDocker -HostAlias fixture -Operation List).Checks[0].Reason | Should Be InvalidRemoteOutput
    }

    It 'returns only approved inspection observations' {
        $report = Get-RemoteDocker -HostAlias fixture -Operation Inspect -ContainerId $script:containerId
        $report.Checks[0].Observations.PublishedPorts[0].HostPort | Should Be '8080'
        ($report.Checks[0].Observations.PSObject.Properties.Name -join ',') | Should Be 'Image,State,Health,PublishedPorts'
        ($report | ConvertTo-Json -Depth 8) | Should Not Match 'fixture-secret|TOKEN'
    }

    It 'rejects malformed, short, and shell-like IDs before any SSH command' {
        foreach ($id in @('', 'abc123', ('a' * 63 + ';'), ("$($script:containerId)`n"))) {
            { Get-RemoteDocker fixture -Operation Inspect -ContainerId $id } | Should Throw
        }
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }

    It 'routes all actions from the normal main menu and uses one profile selection per action' {
        foreach ($choice in @(14, 1, 1, 2, 1, 3, 1, 4, 1, 1, 0, 0)) { $script:choices.Enqueue($choice) }
        Start-DevOpsCLI
        ($script:operations -join ',') | Should Be "Quick,Check,List,List,Inspect $($script:containerId)"
        Assert-MockCalled Show-Menu -Times 4 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Show-Menu -Times 1 -Exactly -Scope It -ParameterFilter {
            $Title -eq 'SELECT CONTAINER ON fixture' -and ($Items -join ',') -eq 'example'
        }
        Assert-MockCalled Invoke-SSHCommand -Times 5 -Exactly -Scope It -ParameterFilter {
            $HostAlias -eq 'fixture' -and $PrepareAuthentication -and $LogInspection -and -not $BatchMode
        }
        Assert-MockCalled Write-Host -Times 4 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Host fixture' }
    }

    It 'sends no SSH command when server selection is cancelled or the profile list is empty' {
        foreach ($choice in @(1, 0, 0)) { $script:choices.Enqueue($choice) }
        Show-RemoteDockerMenu
        Mock Get-SSHConfig { }
        foreach ($choice in @(1, 0)) { $script:choices.Enqueue($choice) }
        Show-RemoteDockerMenu
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }

    It 'uses list results for selection and sends no inspection after cancellation' {
        foreach ($choice in @(4, 1, 0, 0)) { $script:choices.Enqueue($choice) }
        Show-RemoteDockerMenu
        ($script:operations -join ',') | Should Be 'List'
    }

    It 'reports no containers and returns without a picker for an empty list' {
        $script:response = '{"Checks":[{"Check":"Containers","Status":"EMPTY","Reason":"NoContainers","Observations":{"Rows":[]}}]}'
        foreach ($choice in @(4, 1, 0)) { $script:choices.Enqueue($choice) }
        Show-RemoteDockerMenu
        ($script:operations -join ',') | Should Be 'List'
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match 'No running or stopped containers' }
    }

    It 'reports missing Docker and the container dependency through the normal Quick action' {
        $script:response = '{"Checks":[{"Check":"DockerCli","Status":"UNAVAILABLE","Reason":"DockerMissing","Observations":{"Available":false}},{"Check":"Compose","Status":"SKIPPED","Reason":"DockerMissing","Observations":{}},{"Check":"Daemon","Status":"SKIPPED","Reason":"DockerMissing","Observations":{}},{"Check":"Containers","Status":"SKIPPED","Reason":"DaemonAccessRequired","Observations":{}}]}'
        foreach ($choice in @(14, 1, 1, 0, 0)) { $script:choices.Enqueue($choice) }
        Start-DevOpsCLI
        ($script:operations -join ',') | Should Be Quick
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq '[UNAVAILABLE] Docker CLI' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match 'require verified Docker daemon access' }
    }
}
