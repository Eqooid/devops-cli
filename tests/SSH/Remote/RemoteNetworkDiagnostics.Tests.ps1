# Windows PowerShell 5.1 and Pester 3.4.0. All network calls are fixtures.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Remote network diagnostics collector' {
    BeforeEach {
        $script:netFrames = @'
DEVOPS_NET {"Check":"Interfaces","Status":"OK","Reason":null,"Observations":{"Interfaces":{"Status":"OK","Observations":{"Rows":[]}},"IPv4Routes":{"Status":"OK","Observations":{"Rows":[]}},"IPv6Routes":{"Status":"OK","Observations":{"Rows":[]}}}}
DEVOPS_NET {"Check":"DNS","Status":"OK","Reason":null,"Observations":{"Addresses":[{"Address":"::1","Family":6,"ScopeId":0}]}}
DEVOPS_NET {"Check":"TCP","Status":"OK","Reason":null,"Observations":{"Tested":{"Address":"::1","Family":6,"Port":22,"ScopeId":0}}}
DEVOPS_NET {"Check":"Listeners","Status":"NoMatch","Reason":"No matching TCP listener observed","Observations":{"IPv4":{"Status":"OK","Observations":{"Rows":[]}},"IPv6":{"Status":"OK","Observations":{"Rows":[]}},"ProcessDetailsStatus":"NotCollected"}}
'@
        $script:netExit = 0
        Mock Invoke-SSHCommand {
            $script:netCommand = $Command
            [pscustomobject]@{
                Success = $script:netExit -eq 0; ExitCode = $script:netExit
                Output = $script:netFrames; Error = 'private diagnostics'
            }
        }
        Mock Select-SSHProfile { throw 'Direct calls must not select an SSH profile' }
        Mock Read-Host { throw 'Direct calls must not prompt' }
    }
    It 'returns structured Quick results in one batch call and encodes the validated endpoint' {
        $result = Get-RemoteNetworkDiagnostics -HostAlias 'Demo' -Destination 'localhost.' -Port 22
        $result.Status | Should Be OK
        ($result.Sections.Check -join ',') | Should Be 'Interfaces,DNS,TCP'
        $result.Sections[1].Observations.Addresses[0].Family | Should Be 6
        $result.Sections[2].Observations.Tested.Port | Should Be 22
        $script:netCommand | Should Not Match 'localhost'
        $outer = [regex]::Match($script:netCommand, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
        $shell = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($outer))
        $inner = [regex]::Match($shell, 'python3 -I -B - ([A-Za-z0-9+/=]+)').Groups[1].Value
        $options = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($inner)) | ConvertFrom-Json
        $options.Destination | Should Be 'localhost.'
        $options.Port | Should Be 22
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $HostAlias -ceq 'Demo' -and $LogInspection -and $BatchMode -and -not $PrepareAuthentication
        }
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Select-SSHProfile -Times 0 -Exactly -Scope It
    }
    It 'keeps skipped and not-applicable checks distinct from remote outcomes' {
        $plain = Get-RemoteNetworkDiagnostics demo
        ($plain.Sections.Status -join ',') | Should Be 'OK,Skipped,Skipped'
        $hostOnly = Get-RemoteNetworkDiagnostics demo -Destination localhost
        ($hostOnly.Sections.Status -join ',') | Should Be 'OK,OK,Skipped'
        $literal = Get-RemoteNetworkDiagnostics demo -Destination '::1' -Port 22 -PrepareAuthentication
        ($literal.Sections.Status -join ',') | Should Be 'OK,NotApplicable,OK'
        $literal.Sections[2].Destination | Should Be '::1'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $PrepareAuthentication -and -not $BatchMode
        }
    }
    It 'rejects malformed inputs without running SSH' {
        foreach ($value in @('-oProxyCommand=x','x;id','http://localhost','foo..bar','127.1',
                '0x7f000001','127.0.0.999','[::1]','fe80::1%eth0','1.2.3.4:22',"host`nname",'-foo','foo-','.')) {
            (Get-RemoteNetworkDiagnostics demo -Check TCP -Destination $value -Port 22).Status | Should Be InvalidInput
        }
        foreach ($port in @('0','65536','22.5','+22','22-23','22 23','')) {
            (Get-RemoteNetworkDiagnostics demo -Check TCP -Destination localhost -Port $port).Status | Should Be InvalidInput
        }
        (Get-RemoteNetworkDiagnostics demo -Check DNS -Destination '::1').Status | Should Be InvalidInput
        (Get-RemoteNetworkDiagnostics demo -Port 22).Status | Should Be InvalidInput
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'retains available sections and distinguishes transport and malformed output' {
        $dnsFrame = ($script:netFrames -split '\r?\n')[1]
        $script:netFrames = $dnsFrame + [Environment]::NewLine + 'DEVOPS_NET {invalid'
        $script:netExit = 124
        $result = Get-RemoteNetworkDiagnostics demo -Destination localhost -Port 22
        $result.Status | Should Be Partial
        $result.TransportStatus | Should Be TimedOut
        $result.Sections[1].Status | Should Be OK
        $result.Sections[2].Status | Should Be TimedOut
        $script:netExit = 0
        (Get-RemoteNetworkDiagnostics demo -Check Interfaces).Status | Should Be MalformedOutput
        $script:netExit = 255
        $result = Get-RemoteNetworkDiagnostics demo
        $result.Status | Should Be SSHFailed
        $result.Reason | Should Not Match 'private diagnostics'
    }
    It 'preserves no matching listener as a snapshot observation' {
        $result = Get-RemoteNetworkDiagnostics demo -Check Listeners -Port 22
        $result.Status | Should Be NoMatch
        $result.Reason | Should Be 'No matching TCP listener observed'
        $result.Sections[0].Observations.ProcessDetailsStatus | Should Be NotCollected
    }
    It 'runs Python outcome and parsing fixtures' {
        $python = Get-Command python -CommandType Application -ErrorAction Stop | Select-Object -First 1
        & $python.Source (Join-Path $PSScriptRoot 'RemoteNetworkDiagnosticsWorker.Tests.py') (Join-Path $root 'src/SSH/Remote/NetworkDiagnostics/RemoteNetworkDiagnostics.py') |
            Out-String | Out-Host
        $LASTEXITCODE | Should Be 0
    }
}

Describe 'Network diagnostics menu' {
    BeforeEach {
        $script:netChoices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:netChoices.Dequeue() }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'other' }; [pscustomobject]@{ Alias = 'demo' } }
        Mock Read-Host { if ($Prompt -like 'TCP port*') { '22' } else { 'localhost' } }
        Mock Get-RemoteNetworkDiagnostics { [pscustomobject]@{ HostAlias = $HostAlias } }
        Mock Show-RemoteNetworkDiagnosticsResult { }
        Mock Write-Host { }
        Mock Write-DevOpsMessage { }
    }
    It 'routes all five actions through main menu 11 and selects once per action' {
        $script:netChoices.Enqueue(11)
        foreach ($choice in 1..5) { $script:netChoices.Enqueue($choice); $script:netChoices.Enqueue(2) }
        $script:netChoices.Enqueue(0)
        $script:netChoices.Enqueue(0)
        Start-DevOpsCLI
        foreach ($expected in @('Quick', 'Interfaces', 'DNS', 'TCP', 'Listeners')) {
            Assert-MockCalled Get-RemoteNetworkDiagnostics -Times 1 -Exactly -Scope It -ParameterFilter {
                $Check -eq $expected -and $HostAlias -eq 'demo' -and $PrepareAuthentication
            }
        }
        Assert-MockCalled Show-Menu -Times 5 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
    }
    It 'skips all collection after cancellation or an empty profile list' {
        $script:netChoices.Enqueue(1); $script:netChoices.Enqueue(0)
        $script:netChoices.Enqueue(4); $script:netChoices.Enqueue(2)
        $script:netChoices.Enqueue(0)
        Mock Read-Host { '' }
        Show-RemoteNetworkDiagnosticsMenu
        Mock Get-SSHConfig { }
        $script:netChoices.Enqueue(5); $script:netChoices.Enqueue(0)
        Show-RemoteNetworkDiagnosticsMenu
        Assert-MockCalled Get-RemoteNetworkDiagnostics -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Exactly -Scope It -ParameterFilter { $Message -match 'No saved SSH profiles' }
    }
}
