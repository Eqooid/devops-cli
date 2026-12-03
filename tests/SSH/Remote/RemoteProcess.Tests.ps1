# Windows PowerShell 5.1 / Pester 3.4.0; no real SSH or signals.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')
$marker = '11111111-1111-1111-1111-111111111111:100'
function New-ProcessFixture {
    [pscustomobject]@{ PID=42; ParentPID=1; Owner='alice'; CPU=2.5; Memory=1.0; State='S';
        ElapsedSeconds=10; StartTime='Sun Nov 29 12:00:00 2026'; Name='demo[.*];$(id)' }
}
Describe 'Remote process contracts' {
    BeforeEach {
        $script:response = @{ Status='OK'; Rows=@((New-ProcessFixture)); Identity=$marker } | ConvertTo-Json -Depth 5 -Compress
        $script:exitCode = 0
        $script:workerText = ''
        Mock Invoke-SSHCommand {
            $encoded = [regex]::Match($Command, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $script:workerText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
            [pscustomobject]@{ Success=($script:exitCode -eq 0); ExitCode=$script:exitCode; Output=$script:response; Error='sensitive stderr' }
        }
        Mock Write-Host { }
    }
    It 'retrieves parsed rows through existing SSH authentication and fixed envelope' {
        $result = Invoke-RemoteProcess demo -PrepareAuthentication
        $result.Rows[0].PID | Should Be 42
        $result.HostAlias | Should Be demo
        $script:workerText | Should Not Match '\r'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $LogInspection -and $PrepareAuthentication -and -not $BatchMode }
    }
    It 'searches literal punctuation and matches case insensitively' {
        @(Find-RemoteProcess @((New-ProcessFixture)) '[.*];$(ID)').Count | Should Be 1
        @(Find-RemoteProcess @((New-ProcessFixture)) '.*other').Count | Should Be 0
        { Find-RemoteProcess @() ' ' } | Should Throw
    }
    It 'rejects invalid PIDs and PID 1 before SSH' {
        foreach ($value in @('0','-1','1','42,43','4-8','demo','1;id',' 42','+42','1.0','2147483648',"42`n")) {
            { Invoke-RemoteProcess demo -Operation Stop -ProcessId $value -Identity $marker } | Should Throw
        }
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'rejects missing or injected identity before SSH' {
        { Invoke-RemoteProcess demo -Operation Stop -ProcessId 42 -Identity '100;id' } | Should Throw
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'distinguishes missing processes from transport failures and malformed data' {
        $script:response = '{"Status":"Missing","Message":"Process not found."}'
        (Invoke-RemoteProcess demo -Operation Inspect -ProcessId 42).Status | Should Be Missing
        $script:exitCode = 255
        $result = Invoke-RemoteProcess demo
        $result.Status | Should Be Unknown
        $result.Message | Should Match 'SSH connection'
        $result.Message | Should Not Match 'sensitive'
        $script:exitCode = 0
        $script:response = '{broken'
        (Invoke-RemoteProcess demo).Status | Should Be Unknown
    }
    It 'accepts an empty collection and rejects malformed rows' {
        $script:response = '{"Status":"OK","Rows":[]}'
        (Invoke-RemoteProcess demo).Status | Should Be OK
        $script:response = '{"Status":"OK","Rows":[{"PID":"oops"}]}'
        (Invoke-RemoteProcess demo).Status | Should Be Unknown
    }
    It 'requires explicit yes and sends no stop operation on cancellation' {
        Mock Read-Host { '' }
        Stop-RemoteProcess demo 42
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It
        $script:workerText | Should Match 'python3 - Inspect 42'
        $script:workerText | Should Not Match 'python3 - Stop'
    }
    It 'does not offer a stop for an identity mismatch during inspection' {
        $script:response = '{"Status":"IdentityChanged","Message":"Retry"}'
        Mock Read-Host { throw 'Must not confirm' }
        Stop-RemoteProcess demo 42
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It
        $script:workerText | Should Not Match 'python3 - Stop'
    }
    It 'passes the inspected identity only after confirmation' {
        Mock Read-Host { 'yes' }
        Stop-RemoteProcess demo 42
        Assert-MockCalled Invoke-SSHCommand -Times 2 -Exactly -Scope It
        $script:workerText | Should Match "python3 - Stop 42 $marker"
    }
    It 'preserves permission denial and delivery without confirmed exit' {
        foreach ($state in @('PermissionDenied','StillRunning','Exited','Unknown','IdentityChanged')) {
            $script:response = @{ Status=$state; SignalDelivered=$true; Message='fixture' } | ConvertTo-Json -Compress
            (Invoke-RemoteProcess demo -Operation Stop -ProcessId 42 -Identity $marker).Status | Should Be $state
        }
    }
    It 'runs kernel identity and signal fixtures without real processes' {
        $python = Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $python) { throw 'Python is needed for the fixed-worker unit fixtures.' }
        & $python.Source (Join-Path $PSScriptRoot 'RemoteProcessWorker.Tests.py') (Join-Path $root 'src/SSH/Remote/Processes/RemoteProcess.py') 2>&1 | Out-String | Write-Host
        $LASTEXITCODE | Should Be 0
    }
}

Describe 'Process menu integration' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { if (-not $script:choices.Count) { throw 'Unexpected prompt' }; $script:choices.Dequeue() }
        Mock Clear-Host { }
        Mock Write-Host { }
        Mock Wait-DevOpsInput { }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias='other' }; [pscustomobject]@{ Alias='demo' } }
        Mock Read-Host { if ($Prompt -like 'PID*') { '42' } elseif ($Prompt -like 'Literal*') { 'demo' } else { '' } }
        Mock Invoke-RemoteProcess { [pscustomobject]@{ Status='OK'; Rows=@((New-ProcessFixture)); Identity=$marker; HostAlias='demo' } }
    }
    It 'reaches all five actions through numeric choices and returns' {
        Mock Stop-RemoteProcess { }
        foreach ($action in 1..5) { $script:choices.Enqueue($action); $script:choices.Enqueue(2) }
        $script:choices.Enqueue(0)
        Show-RemoteProcessMenu
        Assert-MockCalled Invoke-RemoteProcess -Times 4 -Exactly -Scope It -ParameterFilter { $HostAlias -eq 'demo' }
        Assert-MockCalled Stop-RemoteProcess -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -eq 'demo' -and $ProcessId -eq '42' -and $PrepareAuthentication }
    }
    It 'handles no profiles without SSH' {
        $script:choices.Enqueue(1); $script:choices.Enqueue(0)
        Mock Get-SSHConfig { }
        Mock Write-DevOpsMessage { }
        Show-RemoteProcessMenu
        Assert-MockCalled Invoke-RemoteProcess -Times 0 -Exactly -Scope It
    }
    It 'handles profile cancellation without SSH' {
        $script:choices.Enqueue(1); $script:choices.Enqueue(0); $script:choices.Enqueue(0)
        Show-RemoteProcessMenu
        Assert-MockCalled Invoke-RemoteProcess -Times 0 -Exactly -Scope It
    }
}

Describe 'Main process routing' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:choices.Dequeue() }
        Mock Write-Host { }
    }
    It 'routes main option 9 to process management' {
        $script:choices.Enqueue(9); $script:choices.Enqueue(0)
        Mock Show-RemoteProcessMenu { }
        Start-DevOpsCLI
        Assert-MockCalled Show-RemoteProcessMenu -Times 1 -Exactly -Scope It
    }
}
