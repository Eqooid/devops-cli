$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

function New-SecurityFrame($Name, $Body, $State = 'OK') {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$Body))
    "DEVOPS_LOG $Name $State 0 $encoded"
}

Describe 'Server security audit core' {
    BeforeEach {
        $script:auditFrames = @(
            (New-SecurityFrame Firewall '{"Status":"RESTRICTED","Reason":"permission denied","Observations":{"Backend":"UFW"}}')
            (New-SecurityFrame SSHConfiguration '{"Status":"PARTIAL","Reason":"Only global values were verified","Observations":{"Global":{"PasswordAuthentication":"no","PermitRootLogin":"prohibit-password"}}}')
            (New-SecurityFrame Authentication '{"__REALTIME_TIMESTAMP":"1760000000000000","MESSAGE":"Failed password for fixture from 192.0.2.2 port 123 ssh2","SYSLOG_IDENTIFIER":"sshd"}')
            (New-SecurityFrame Identity '{"Status":"PASS","Reason":"Effective identity read","Observations":{"User":"fixture","Groups":["fixture","adm"]}}')
        )
        $script:auditExit = 0
        Mock Invoke-SSHCommand {
            $payload = [regex]::Match($Command, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $script:auditScript = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload))
            [pscustomobject]@{ Success = $script:auditExit -eq 0; ExitCode = $script:auditExit
                Output = (($script:auditFrames + 'DEVOPS_LOG_END') -join [Environment]::NewLine); Error = 'private diagnostics' }
        }
        Mock Select-SSHProfile { throw 'Core must not select a target' }
        Mock Read-Host { throw 'Core must not prompt for input' }
    }
    It 'preserves independent observations and distinguishes skipped input' {
        $audit = Get-RemoteServerSecurity example
        $audit.HostAlias | Should Be example
        $audit.Status | Should Be PARTIAL
        $audit.Checks.Count | Should Be 6
        $audit.Checks[0].Status | Should Be RESTRICTED
        $audit.Checks[1].Observations.Global.PermitRootLogin | Should Be prohibit-password
        $audit.Checks[2].Observations.ObservedFailureMessages | Should Be 1
        $audit.Checks[2].Observations.TimeRange | Should Be 'Last 24 hours'
        $audit.Checks[3].Status | Should Be UNAVAILABLE
        $audit.Checks[4].Observations.User | Should Be fixture
        $audit.Checks[5].Status | Should Be 'NOT APPLICABLE'
        $audit.Checks[5].Skipped | Should Be $true
        $audit.Summary.SKIPPED | Should Be 1
        $audit.Summary.'NOT APPLICABLE' | Should Be 0
        ($audit | ConvertTo-Json -Depth 8) | Should Not Match 'Failed password|192\.0\.2\.2|private diagnostics'
        $script:auditScript | Should Match "journal Authentication --since='24h ago'"
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $BatchMode -and $LogInspection -and -not $LogInspectionSudo
        }
        Assert-MockCalled Select-SSHProfile -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'preserves completed findings after a remote timeout' {
        $script:auditExit = 124
        $audit = Get-RemoteServerSecurity example
        $audit.Status | Should Be PARTIAL
        $audit.Error | Should Match 'time limit'
        $audit.Checks[4].Status | Should Be PASS
        $audit.Checks[2].Status | Should Be PARTIAL
    }
    It 'distinguishes verified zero from restricted and missing journal evidence' {
        foreach ($status in @('OK','RESTRICTED','UNAVAILABLE')) {
            $script:auditFrames = @(New-SecurityFrame Authentication '' $status)
            $log = (Get-RemoteServerSecurity example -Check SSH).Checks[1]
            if ($status -eq 'OK') {
                $log.Status | Should Be PASS
                $log.Observations.ObservedFailureMessages | Should Be 0
            }
            else {
                $log.Status | Should Be $status
                ($null -eq $log.Observations.ObservedFailureMessages) | Should Be $true
            }
        }
    }
    It 'keeps a bounded failure count and marks its coverage partial' {
        $line = '{"__REALTIME_TIMESTAMP":"1760000000000000","MESSAGE":"Failed publickey for fixture"}'
        $body = ((@($line) * 501) -join [Environment]::NewLine)
        $script:auditFrames[2] = New-SecurityFrame Authentication $body
        $result = Get-RemoteServerSecurity example -Check SSH
        $result.Checks[1].Status | Should Be PARTIAL
        $result.Checks[1].Observations.ObservedFailureMessages | Should Be 500
        $result.Checks[1].Observations.CountIsExact | Should Be $false
    }
    It 'keeps paths with spaces and metacharacters out of the shell source and options' {
        $path = '-demo space; $(id) & '' "'
        $null = Get-RemoteServerSecurity example -Check Permissions -DeploymentDirectory $path -PrepareAuthentication
        $script:auditScript | Should Not Match ([regex]::Escape($path))
        $script:auditScript | Should Not Match 'mktemp|journalctl|\r'
        $encoded = [regex]::Match($script:auditScript, 'python3 -I -B - ([A-Za-z0-9+/=]+)').Groups[1].Value
        $arguments = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)))
        $arguments.Directory | Should Be $path
        ($arguments.Checks -join ',') | Should Be 'Identity,DeploymentDirectory'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $PrepareAuthentication -and -not $BatchMode
        }
    }
    It 'returns missing listener coverage without making another remote request' {
        $audit = Get-RemoteServerSecurity example -Check Listeners
        $audit.Status | Should Be UNAVAILABLE
        $audit.Checks[0].Reason | Should Match 'T19'
        $audit.Checks[0].Observations.Protocols.Count | Should Be 0
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'retries only approved checks in one interactive sudo session' {
        $result = Get-RemoteServerSecurity example -PrivilegedChecks Firewall,SSHAuthentication
        ($result.Checks.Check -join ',') | Should Be 'Firewall,SSHAuthentication'
        $result.Checks[0].CanRetryWithSudo | Should Be $false
        $script:auditScript | Should Match 'journal_command=\(sudo -p DEVOPS_SUDO_PASSWORD: -- /usr/bin/journalctl\)'
        $encoded = [regex]::Match($script:auditScript, 'python3 -I -B - ([A-Za-z0-9+/=]+)').Groups[1].Value
        $arguments = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)))
        ($arguments.Checks -join ',') | Should Be Firewall
        $arguments.Privileged | Should Be $true
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $LogInspection -and $LogInspectionSudo -and -not $BatchMode
        }
        { Get-RemoteServerSecurity example -PrivilegedChecks DeploymentDirectory } | Should Throw
    }
}

Describe 'Server security audit menu' {
    BeforeEach {
        $script:auditChoices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:auditChoices.Dequeue() }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Get-SSHConfig {
            [pscustomobject]@{ Alias = 'other' }
            [pscustomobject]@{ Alias = 'example' }
        }
        Mock Read-Host { '/srv/with space' }
        Mock Get-RemoteServerSecurity { [pscustomobject]@{ HostAlias = $HostAlias } }
        Mock Show-RemoteServerSecurityResult { }
        Mock Write-Host { }
        Mock Write-DevOpsMessage { }
    }
    It 'routes all five actions from the main menu and selects once per action' {
        $script:auditChoices.Enqueue(11)
        foreach ($choice in 1..5) { $script:auditChoices.Enqueue($choice); $script:auditChoices.Enqueue(2) }
        $script:auditChoices.Enqueue(0)
        $script:auditChoices.Enqueue(0)
        Start-DevOpsCLI
        foreach ($name in @('All','Firewall','SSH','Listeners','Permissions')) {
            Assert-MockCalled Get-RemoteServerSecurity -Times 1 -Exactly -Scope It -ParameterFilter {
                $Check -eq $name -and $HostAlias -eq 'example' -and $PrepareAuthentication
            }
        }
        Assert-MockCalled Show-Menu -Times 5 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Get-RemoteServerSecurity -Times 2 -Exactly -Scope It -ParameterFilter {
            $DeploymentDirectory -ceq '/srv/with space' -and $Check -in @('All','Permissions')
        }
        Assert-MockCalled Read-Host -Times 2 -Exactly -Scope It
        Assert-MockCalled Show-RemoteServerSecurityResult -Times 5 -Exactly -Scope It
    }
    It 'returns on cancellation and an empty profile list without dispatching an audit' {
        foreach ($choice in @(1,0,0)) { $script:auditChoices.Enqueue($choice) }
        Show-RemoteServerSecurityMenu
        Mock Get-SSHConfig { }
        foreach ($choice in @(2,0)) { $script:auditChoices.Enqueue($choice) }
        Show-RemoteServerSecurityMenu
        Assert-MockCalled Get-RemoteServerSecurity -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'keeps the original result when declined and retries on the same alias when approved' {
        Mock Get-RemoteServerSecurity {
            [pscustomobject]@{ HostAlias = $HostAlias; Checks = @(
                [pscustomobject]@{ Check = 'Firewall'; CanRetryWithSudo = ($PrivilegedChecks.Count -eq 0) }
            ) }
        }
        $script:retryAnswers = New-Object 'System.Collections.Generic.Queue[string]'
        $script:retryAnswers.Enqueue('n')
        $script:retryAnswers.Enqueue('y')
        Mock Read-Host { $script:retryAnswers.Dequeue() }
        foreach ($choice in @(2,2,2,2,0)) { $script:auditChoices.Enqueue($choice) }
        Show-RemoteServerSecurityMenu
        Assert-MockCalled Get-RemoteServerSecurity -Times 2 -Exactly -Scope It -ParameterFilter {
            $Check -eq 'Firewall' -and $HostAlias -eq 'example' -and -not $PrivilegedChecks
        }
        Assert-MockCalled Get-RemoteServerSecurity -Times 1 -Exactly -Scope It -ParameterFilter {
            $Check -eq 'Firewall' -and $HostAlias -eq 'example' -and ($PrivilegedChecks -join ',') -eq 'Firewall'
        }
        Assert-MockCalled Show-RemoteServerSecurityResult -Times 3 -Exactly -Scope It
    }
}
