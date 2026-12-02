# Windows PowerShell 5.1 / Pester 3.4.0. Package changes and SSH are simulated.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Quick Docker Setup menu' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        foreach ($choice in @(5, 1, 0)) { $script:choices.Enqueue($choice) }
        $script:approval = ''
        $script:retry = ''
        $script:preview = [pscustomobject]@{
            OS='ubuntu'; Release='24.04'; Suite='noble'; Architecture='amd64'; AptAvailable=$true
            Status='Ready'; Repository='New'; Token=('b' * 64); Plan=@(
                [pscustomobject]@{ Name='docker-ce'; Version='1.2-3'; Architecture='amd64'; Origin='Docker CE:noble' }
                [pscustomobject]@{ Name='iptables'; Version='1.8'; Architecture='amd64'; Origin='Ubuntu:noble' }
            )
        }
        $script:apply = [pscustomobject]@{ Status='Success'; Steps=@('Published Docker APT source') }
        $script:initial = @(
            [pscustomobject]@{ Check='DockerCli'; Status='UNAVAILABLE'; Reason='DockerMissing' }
            [pscustomobject]@{ Check='Compose'; Status='SKIPPED' }
            [pscustomobject]@{ Check='Daemon'; Status='SKIPPED' }
        )
        Mock Show-Menu { $script:choices.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias='fixture' } }
        Mock Clear-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-Host {}
        Mock Read-Host { if ($Prompt -like 'Type INSTALL*') { $script:approval } else { $script:retry } }
        Mock Invoke-RemoteDockerSetup { if ($ApprovedPlan) { $script:apply } else { $script:preview } }
        Mock Get-RemoteDocker {
            $checks = if ($SudoSocket) { [pscustomobject]@{ Check='Daemon'; Status='OK' } }
                elseif ($LocalDaemon) {
                    [pscustomobject]@{ Check='DockerCli'; Status='OK'; Observations=@{ Version='Docker version 29' } }
                    [pscustomobject]@{ Check='Compose'; Status='OK'; Observations=@{ Version='Compose v5' } }
                    [pscustomobject]@{ Check='Daemon'; Status='RESTRICTED'; Reason='PermissionDenied'; SudoSocket=('a' * 64) }
                }
                else { $script:initial }
            [pscustomobject]@{ HostAlias=$HostAlias; Checks=@($checks) }
        }
    }

    It 'selects the host once, previews dependencies and defaults to cancellation' {
        Show-RemoteDockerMenu
        Assert-MockCalled Show-Menu -Times 1 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 1 -Exactly -Scope It -ParameterFilter {
            $HostAlias -eq 'fixture' -and $Detection -eq 'Missing' -and -not $ApprovedPlan
        }
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 0 -Exactly -Scope It -ParameterFilter { $ApprovedPlan }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match '^iptables 1.8' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: CANCELLED' }
    }

    It 'stops unsupported and conflicting hosts before requesting approval' {
        foreach ($reason in @('Unsupported Ubuntu release', 'Existing containerd state requires review')) {
            $script:preview.Status = 'Blocked'
            $script:preview | Add-Member -Force Message $reason
            Show-RemoteDockerSetup -HostAlias fixture
        }
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 0 -Exactly -Scope It -ParameterFilter { $ApprovedPlan }
        Assert-MockCalled Write-Host -Times 2 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: BLOCKED' }
    }

    It 'shows T23 detection and preserves an existing Docker and Compose installation' {
        $script:initial[0].Status = 'OK'
        $script:initial[0] | Add-Member Observations @{ Version='Docker version 29' }
        $script:initial[1].Status = 'OK'
        $script:initial[1] | Add-Member Observations @{ Version='Compose v5' }
        $script:initial[2].Status = 'OK'
        $script:preview.Status = 'Existing'
        Show-RemoteDockerMenu
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 1 -Exactly -Scope It -ParameterFilter {
            $Detection -eq 'Present' -and -not $ApprovedPlan
        }
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 0 -Exactly -Scope It -ParameterFilter { $ApprovedPlan }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Docker version 29' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: ALREADY INSTALLED' }
    }

    It 'treats a CLI and Compose without verified daemon evidence as an unclear installation' {
        $script:initial[0].Status = 'OK'
        $script:initial[0].Reason = $null
        $script:initial[1].Status = 'OK'
        $script:initial[2].Status = 'UNAVAILABLE'
        $script:preview.Status = 'Blocked'
        Show-RemoteDockerMenu
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 1 -Exactly -Scope It -ParameterFilter {
            $Detection -eq 'Unclear' -and -not $ApprovedPlan
        }
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }

    It 'applies only the approved token and preserves RESTRICTED after a successful sudo diagnostic' {
        $script:approval = 'INSTALL'
        $script:retry = 'y'
        Show-RemoteDockerMenu
        Assert-MockCalled Invoke-RemoteDockerSetup -Times 1 -Exactly -Scope It -ParameterFilter {
            $ApprovedPlan -ceq ('b' * 64) -and $HostAlias -eq 'fixture'
        }
        Assert-MockCalled Get-RemoteDocker -Times 1 -Exactly -Scope It -ParameterFilter {
            $LocalDaemon -and $PrepareAuthentication -and -not $SudoSocket -and $Operation -eq 'Check' -and $HostAlias -eq 'fixture'
        }
        Assert-MockCalled Get-RemoteDocker -Times 1 -Exactly -Scope It -ParameterFilter {
            $SudoSocket -ceq ('a' * 64) -and -not $LocalDaemon -and $HostAlias -eq 'fixture'
        }
        foreach ($expected in @('Installation: SUCCESS','SSH user access: RESTRICTED',
            'Docker readiness for SSH user: UNVERIFIED','Privileged diagnostic: daemon reachable')) {
            Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq $expected }
        }
    }

    It 'keeps successful package installation when the diagnostic retry is declined' {
        $script:approval = 'INSTALL'
        Show-RemoteDockerMenu
        Assert-MockCalled Get-RemoteDocker -Times 0 -Exactly -Scope It -ParameterFilter { $SudoSocket }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: SUCCESS' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'SSH user access: RESTRICTED' }
    }

    It 'reports completed steps and the package difference when apply is stopped' {
        $script:approval = 'INSTALL'
        $script:apply.Status = 'Failed'
        $script:apply | Add-Member Message 'The system APT package plan differs from the approved preview.'
        $script:apply | Add-Member Plan @([pscustomobject]@{ Name='docker-ce'; Version='1.2-4'; Architecture='amd64'; Origin='Docker CE:noble' })
        Show-RemoteDockerMenu
        Assert-MockCalled Get-RemoteDocker -Times 0 -Exactly -Scope It -ParameterFilter { $LocalDaemon -or $SudoSocket }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Published Docker APT source' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match '^Current only: docker-ce 1.2-4' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: FAILED' }
    }
}

Describe 'Quick Docker Setup SSH boundary' {
    It 'uses the existing sudo PTY and preserves completed steps on SSH failure' {
        Mock Test-RemoteDockerSetupTerminal { $true }
        Mock Get-Command { [pscustomobject]@{ Source='fixture-ssh.exe' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Invoke-SSHLogTerminal {
            [IO.File]::WriteAllText($OutputFile, ('DEVOPS_DOCKER_SETUP {"Step":"Published Docker APT source"}' + "`n"))
            return 255
        }
        $result = Invoke-RemoteDockerSetup fixture Missing -ApprovedPlan ('b' * 64)
        $result.Status | Should Be Failed
        $result.Steps[0] | Should Be 'Published Docker APT source'
        $result.Message | Should Match 'SSH transport'
        Assert-MockCalled Invoke-SSHLogTerminal -Times 1 -Exactly -Scope It -ParameterFilter {
            $TimeoutSeconds -eq 930 -and $Arguments -contains '-tt' -and
            $Arguments -contains 'StrictHostKeyChecking=yes' -and $Arguments -contains 'BatchMode=no' -and
            $Arguments[-2] -eq 'fixture' -and $Arguments[-1] -match '^timeout --foreground --kill-after=3s 900s '
        }
    }

    It 'keeps the preview unprivileged' {
        Mock Invoke-SSHCommand {
            $encoded = [regex]::Match($Command, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $script = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
            $script | Should Match '^exec /usr/bin/python3 -I -B - Missing'
            [pscustomobject]@{ Success=$true; ExitCode=0; Output='DEVOPS_DOCKER_SETUP {"Status":"Blocked"}' }
        }
        (Invoke-RemoteDockerSetup fixture Missing).Status | Should Be Blocked
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $LogInspection -and -not $LogInspectionSudo }
    }

    It 'identifies a stalled signing-key download without showing raw SSH output' {
        Mock Invoke-SSHCommand {
            [pscustomobject]@{
                Success=$false; ExitCode=124; Error='fixture-secret'
                Output="DEVOPS_DOCKER_SETUP {`"Stage`":`"Inspecting Ubuntu and APT`"}`nDEVOPS_DOCKER_SETUP {`"Stage`":`"Downloading the Docker signing key`"}"
            }
        }
        $result = Invoke-RemoteDockerSetup fixture Missing
        $result.Status | Should Be Failed
        $result.Stage | Should Be 'Downloading the Docker signing key'
        $result.ExitCode | Should Be 124
        $result.Message | Should Match 'Check HTTPS'
        ($result | ConvertTo-Json) | Should Not Match 'fixture-secret'
    }

    It 'distinguishes an invalid report after successful SSH from an eligibility blocker' {
        Mock Invoke-SSHCommand {
            [pscustomobject]@{ Success=$true; ExitCode=0; Output='DEVOPS_DOCKER_SETUP {"Status":"Ready"}' }
        }
        $result = Invoke-RemoteDockerSetup fixture Missing
        $result.Status | Should Be Failed
        $result.Stage | Should Be 'Verifying the precheck report'
        $result.ExitCode | Should Be 0
        $result.Message | Should Match 'usable package plan'
    }

    It 'starts with non-prompting sudo when there is no console, and explains when a password is needed' {
        Mock Test-RemoteDockerSetupTerminal { $false }
        $script:sudoNeedsPassword = $true
        Mock Invoke-SSHCommand {
            if ($script:sudoNeedsPassword) {
                return [pscustomobject]@{ Success=$false; ExitCode=1; Error='sudo: a password is required' }
            }
            [pscustomobject]@{ Success=$true; ExitCode=0; Output='DEVOPS_DOCKER_SETUP {"Status":"Success"}' }
        }
        $result = Invoke-RemoteDockerSetup fixture Missing -ApprovedPlan ('b' * 64)
        $result.Status | Should Be Failed
        $result.Message | Should Match 'interactive PowerShell console'
        $script:sudoNeedsPassword = $false
        (Invoke-RemoteDockerSetup fixture Missing -ApprovedPlan ('b' * 64)).Status | Should Be Success
        Assert-MockCalled Invoke-SSHCommand -Times 2 -Exactly -Scope It -ParameterFilter { $LogInspection -and -not $LogInspectionSudo }
    }
}

Describe 'Quick Docker Setup interactive authentication through the menu' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        foreach ($choice in @(5, 1, 0)) { $script:choices.Enqueue($choice) }
        $script:confirmed = $false
        $script:terminalExit = 0
        $script:terminalOutput = "DEVOPS_SUDO_PASSWORD:`r`nDEVOPS_DOCKER_SETUP_STARTED`r`nDEVOPS_DOCKER_SETUP {`"Status`":`"Success`"}"
        Mock Show-Menu { $script:choices.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias='fixture' } }
        Mock Clear-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-Host {}
        Mock Test-RemoteDockerSetupTerminal { $true }
        Mock Read-Host {
            if ($Prompt -like 'Type INSTALL*') { $script:confirmed = $true; return 'INSTALL' }
            return ''
        }
        Mock Get-RemoteDocker {
            $checks = if ($LocalDaemon) {
                @{ Check='DockerCli'; Status='OK' }
                @{ Check='Compose'; Status='OK' }
                @{ Check='Daemon'; Status='RESTRICTED'; Reason='PermissionDenied'; SudoSocket=('a' * 64) }
            } else {
                @{ Check='DockerCli'; Status='UNAVAILABLE'; Reason='DockerMissing' }
                @{ Check='Compose'; Status='SKIPPED' }
                @{ Check='Daemon'; Status='SKIPPED' }
            }
            [pscustomobject]@{ HostAlias=$HostAlias; Checks=@($checks) }
        }
        Mock Invoke-SSHCommand {
            [pscustomobject]@{ Success=$true; ExitCode=0; Output=('DEVOPS_DOCKER_SETUP ' + (@{
                Status='Ready'; Token=('b' * 64); Plan=@(@{ Name='docker-ce'; Version='1' })
            } | ConvertTo-Json -Compress)) }
        } -ParameterFilter { -not $LogInspectionSudo }
        Mock Get-Command { [pscustomobject]@{ Source='fixture-ssh.exe' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Invoke-SSHLogTerminal {
            if (-not $script:confirmed) { throw 'Interactive sudo ran before approval.' }
            $encoded = [regex]::Match($Arguments[-1], 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $remote = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
            $script:setupEnvelope = $remote
            [IO.File]::WriteAllText($OutputFile, $script:terminalOutput)
            $script:terminalExit
        }
    }

    It 'waits for approval, starts the password-capable SSH path, and verifies as the same SSH user' {
        Show-RemoteDockerMenu
        $script:setupEnvelope | Should Match 'sudo_options=\(-p DEVOPS_SUDO_PASSWORD:\)'
        $script:setupEnvelope | Should Match '(?m)^exec /usr/bin/sudo "\$\{sudo_options\[@\]\}" -- /usr/bin/python3 -I -B -c "\$worker" Missing [a-f0-9]{64}$'
        Assert-MockCalled Invoke-SSHLogTerminal -Times 1 -Exactly -Scope It -ParameterFilter {
            $Arguments -contains '-tt' -and $Arguments[-2] -eq 'fixture'
        }
        Assert-MockCalled Get-RemoteDocker -Times 1 -Exactly -Scope It -ParameterFilter { $LocalDaemon -and $HostAlias -eq 'fixture' -and -not $SudoSocket }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'Installation: SUCCESS' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -eq 'SSH user access: RESTRICTED' }
    }

    It 'reports authorization denial, authentication failure and cancellation separately' {
        foreach ($case in @(
            @{ Output='operator is not in the sudoers file.'; Exit=1; Match='policy denied' },
            @{ Output='Sorry, user operator is not allowed to execute the command.'; Exit=1; Match='policy denied' },
            @{ Output='sudo: 3 incorrect password attempts'; Exit=1; Match='authentication failed' },
            @{ Output="DEVOPS_SUDO_PASSWORD:`n^C"; Exit=130; Match='interrupted' }
        )) {
            $script:terminalOutput = $case.Output
            $script:terminalExit = $case.Exit
            $script:confirmed = $true
            $result = Invoke-RemoteDockerSetup fixture Missing -ApprovedPlan ('b' * 64)
            $result.Message | Should Match $case.Match
            $result.Message | Should Not Match 'operator'
            $expectedStatus = if ($case.Exit -eq 130) { 'Cancelled' } else { 'Failed' }
            $result.Status | Should Be $expectedStatus
        }
    }
}
