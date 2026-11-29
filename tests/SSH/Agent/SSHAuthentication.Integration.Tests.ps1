# Native recorder verifies argv, exit codes and stream contracts without SSH credentials.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Authentication native boundary and SSH execution integration' {
    $script:probe = Join-Path $TestDrive 'agent probe.exe'
    Add-Type -OutputAssembly $script:probe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
public class AgentNativeProbe {
    public static int Main(string[] args) {
        string path = Assembly.GetExecutingAssembly().Location;
        File.WriteAllLines(path + ".args", args);
        File.WriteAllText(path + ".terminal", "stdin=" + Console.IsInputRedirected + " stdout=" + Console.IsOutputRedirected);
        Console.Write(File.ReadAllText(path + ".stdout"));
        Console.Error.Write(File.ReadAllText(path + ".stderr"));
        return Int32.Parse(File.ReadAllText(path + ".exit"));
    }
}
'@
    BeforeEach {
        [IO.File]::WriteAllText($script:probe + '.stdout', 'fixture output')
        [IO.File]::WriteAllText($script:probe + '.stderr', '')
        [IO.File]::WriteAllText($script:probe + '.exit', '0')
        Mock Get-Command { [pscustomobject]@{ Source = $script:probe } } -ParameterFilter { $Name -in @('ssh', 'ssh.exe', 'ssh-add') }
        Mock Initialize-SSHAuthentication { Write-Host 'Preparation message' }
        Mock Write-Host { }
        Mock Read-Host { throw 'Programmatic operations must not prompt' }
    }
    It 'handles native stderr and exit 2 with Stop preference' {
        [IO.File]::WriteAllText($script:probe + '.stderr', 'agent inaccessible')
        [IO.File]::WriteAllText($script:probe + '.exit', '2')
        $saved = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Stop'
            $result = Invoke-SSHAgentQuery $script:probe @('-l', '-E', 'sha256')
            $result.ExitCode | Should Be 2
            ($result.Lines -join '') | Should Match 'agent inaccessible'
            $ErrorActionPreference | Should Be 'Stop'
        }
        finally { $ErrorActionPreference = $saved }
    }
    It 'loads a spaced path through native Windows argv and preserves inherited console handles' {
        $key = Join-Path $TestDrive 'custom identity'
        Set-Content -LiteralPath $key -Value synthetic
        $script:checks = 0
        Mock Test-SSHAgentIdentity { $script:checks++; $script:checks -gt 1 }
        Add-SSHAgentIdentity $key | Should Be $true
        $received = [IO.File]::ReadAllLines($script:probe + '.args')
        $received.Count | Should Be 1
        $received[0] | Should Be $key
        [IO.File]::ReadAllText($script:probe + '.terminal') | Should Be ('stdin=' + [Console]::IsInputRedirected + ' stdout=' + [Console]::IsOutputRedirected)
    }
    It 'does not claim success when native ssh-add fails' {
        $key = Join-Path $TestDrive 'failed identity'
        Set-Content -LiteralPath $key -Value synthetic
        Mock Test-SSHAgentIdentity { $false }
        [IO.File]::WriteAllText($script:probe + '.exit', '1')
        Add-SSHAgentIdentity $key | Should Be $false
    }
    It 'preserves remote command structured output with preparation opted in' {
        $result = @(Invoke-SSHCommand work hostname -PrepareAuthentication)
        $result.Count | Should Be 1
        $result[0].Success | Should Be $true
        $result[0].Output | Should Be 'fixture output'
        $result[0].ExitCode | Should Be 0
        Assert-MockCalled Initialize-SSHAuthentication -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -eq 'work' }
    }
    It 'keeps programmatic and batch remote execution free of preparation prompts' {
        $null = Invoke-SSHCommand work hostname
        $null = Invoke-SSHCommand work hostname -BatchMode -PrepareAuthentication
        Assert-MockCalled Initialize-SSHAuthentication -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'prepares interactive connections only when opted in and retains alias invocation' {
        Connect-SSH work
        Assert-MockCalled Initialize-SSHAuthentication -Times 0 -Exactly -Scope It
        Connect-SSH work -PrepareAuthentication
        Assert-MockCalled Initialize-SSHAuthentication -Times 1 -Exactly -Scope It
        [IO.File]::ReadAllText($script:probe + '.args').Trim() | Should Be 'work'
    }
    It 'prepares interactive service actions without altering T15 terminal behavior' {
        (Invoke-RemoteServiceAction work demo Restart -PrepareAuthentication).Success | Should Be $true
        Assert-MockCalled Initialize-SSHAuthentication -Times 1 -Exactly -Scope It
        [IO.File]::ReadAllText($script:probe + '.terminal') | Should Be ('stdin=' + [Console]::IsInputRedirected + ' stdout=' + [Console]::IsOutputRedirected)
        $received = [IO.File]::ReadAllLines($script:probe + '.args')
        ($received[0..4] -join '|') | Should Be '-tt|-o|BatchMode=no|--|work'
    }
    It 'prepares standalone public key installation only when explicitly requested' {
        $pub = Join-Path $TestDrive 'selected.pub'
        Set-Content -LiteralPath $pub -Value 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        [IO.File]::WriteAllText($script:probe + '.stdout', 'DEVOPS_CLI_STATUS:INSTALLED')
        (Install-SSHPublicKey work $pub -PrepareAuthentication).Success | Should Be $true
        Assert-MockCalled Initialize-SSHAuthentication -Times 1 -Exactly -Scope It
    }
}

Describe 'Remote collector contracts and authentication propagation' {
    BeforeEach {
        Mock Invoke-SSHCommand {
            [pscustomobject]@{ Success = $true; ExitCode = 0; Error = ''; Output = $script:remoteOutput }
        }
    }
    It 'preserves T14 system information fields while forwarding the opt-in' {
        Mock Get-SSHConfig { throw 'Must not load saved profiles for an explicit alias' }
        Mock Show-Menu { throw 'Must not prompt for a profile' }
        $script:remoteOutput = "HOSTNAME=fixture`nOS=Ubuntu`nKERNEL=6`nARCH=x86_64`nCPU_COUNT=2`nMEM_TOTAL=1073741824`nMEM_USED=0`nMEM_AVAILABLE=1073741824`nDISK_TOTAL_KB=1048576`nDISK_USED_KB=0`nDISK_PERCENT=0%`nUPTIME=up 1 day"
        $result = Get-RemoteSystemInfo work -PrepareAuthentication
        $result.Hostname | Should Be 'fixture'
        $result.MemoryTotalGiB | Should Be 1
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -ceq 'work' -and $PrepareAuthentication }
        Assert-MockCalled Get-SSHConfig -Times 0 -Exactly -Scope It
        Assert-MockCalled Show-Menu -Times 0 -Exactly -Scope It
    }
    It 'preserves T15 list output and forwards authentication preparation' {
        $script:remoteOutput = 'demo.service loaded active running Demo service'
        $result = @(Get-RemoteService work -PrepareAuthentication)
        $result.Count | Should Be 1
        $result[0].Name | Should Be 'demo.service'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $PrepareAuthentication }
    }
    It 'preserves T15 status output and forwards authentication preparation' {
        $script:remoteOutput = "Id=demo.service`nLoadState=loaded`nActiveState=active`nSubState=running`nMainPID=42"
        (Get-RemoteServiceStatus work demo -PrepareAuthentication).IsRunning | Should Be $true
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $PrepareAuthentication }
    }
}

Describe 'Interactive menu and local-only boundaries' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:choices.Dequeue() }
        Mock Wait-DevOpsInput { }
        Mock Clear-Host { }
        Mock Write-Host { }
        Mock Read-Host { 'work' }
        Mock Initialize-SSHAuthentication { throw 'Must not prepare local actions' }
    }
    It 'lists local SSH config without preparing authentication' {
        Mock Get-SSHConfig { @() }
        $script:choices.Enqueue(1); $script:choices.Enqueue(0)
        Show-SSHConfigMenu
        Assert-MockCalled Initialize-SSHAuthentication -Times 0 -Exactly -Scope It
    }
    It 'shows agent status without starting services or loading keys' {
        Mock Get-SSHAgentStatus { [pscustomobject]@{ State = 'Disabled' } }
        Mock Start-SSHAgentSetup { throw 'Must not start' }
        $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Show-SSHAgentMenu
        Assert-MockCalled Start-SSHAgentSetup -Times 0 -Exactly -Scope It
        Assert-MockCalled Initialize-SSHAuthentication -Times 0 -Exactly -Scope It
    }
    It 'uses explicit preparation from Quick Agent Setup' {
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'other' }; [pscustomobject]@{ Alias = 'work' } }
        Mock Get-SSHAgentStatus { [pscustomobject]@{ Accessible = $true } }
        Mock Start-SSHAgentSetup { [pscustomobject]@{ Accessible = $true } }
        Mock Initialize-SSHAuthentication { }
        $script:choices.Enqueue(1); $script:choices.Enqueue(1); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Show-SSHAgentMenu
        Assert-MockCalled Initialize-SSHAuthentication -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -eq 'work' -and $Explicit }
    }
    It 'cancels profile selection before starting the agent' {
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'work' } }
        Mock Start-SSHAgentSetup { }
        $script:choices.Enqueue(1); $script:choices.Enqueue(1); $script:choices.Enqueue(0); $script:choices.Enqueue(0)
        Show-SSHAgentMenu
        Assert-MockCalled Start-SSHAgentSetup -Times 0 -Exactly -Scope It
        Assert-MockCalled Initialize-SSHAuthentication -Times 0 -Exactly -Scope It
    }
    It 'supports entering a private key path without a saved profile' {
        Mock Get-SSHConfig { }
        Mock Get-SSHAgentStatus { [pscustomobject]@{ Accessible = $true } }
        Mock Start-SSHAgentSetup { [pscustomobject]@{ Accessible = $true } }
        Mock Read-Host { if ($Prompt -like 'Private key path*') { 'fixture-key' } else { 'yes' } }
        Mock Add-SSHAgentIdentity { $true }
        $script:choices.Enqueue(1); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Show-SSHAgentMenu
        Assert-MockCalled Get-SSHConfig -Times 0 -Exactly -Scope It
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It
    }
    It 'routes the seventh main menu option and returns without setup' {
        Mock Show-SSHAgentMenu { }
        $script:choices.Enqueue(7); $script:choices.Enqueue(0)
        Start-DevOpsCLI
        Assert-MockCalled Show-SSHAgentMenu -Times 1 -Exactly -Scope It
    }
}

Describe 'Original operation continues through real preparation fallback' {
    function Invoke-PreparedSSHFixture { $global:LASTEXITCODE = 0; 'remote result' }
    BeforeEach {
        $script:SSHAgentSetupOffered = $false
        $script:SSHIdentityOffers = @{}
        Mock Get-Command { [pscustomobject]@{ Source = 'Invoke-PreparedSSHFixture' } } -ParameterFilter { $Name -in @('ssh', 'ssh.exe') }
        Mock Resolve-SSHAgentTarget { [pscustomobject]@{ CanUseAgent = $true; IdentityFiles = @('selected key') } }
        Mock Get-SSHAgentStatus { [pscustomobject]@{ Accessible = $false; Supported = $true; SSHAvailable = $true; SSHAddAvailable = $true; ServiceAvailable = $true; State = 'Disabled' } }
        Mock Read-Host { 'n' }
        Mock Write-Host { }
        Mock Invoke-SSHAgentServiceChange { throw 'No real service operations allowed' }
    }
    It 'executes original SSH command when service setup is declined without prompting again' {
        $first = Invoke-SSHCommand work hostname -PrepareAuthentication
        $second = Invoke-SSHCommand work hostname -PrepareAuthentication
        $first.Output | Should Be 'remote result'
        $second.Success | Should Be $true
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
    }
    It 'executes original SSH command when agent service is unavailable' {
        Mock Get-SSHAgentStatus { [pscustomobject]@{ Accessible = $false; Supported = $true; SSHAvailable = $true; SSHAddAvailable = $true; ServiceAvailable = $false; State = 'ServiceMissing' } }
        (Invoke-SSHCommand work hostname -PrepareAuthentication).Success | Should Be $true
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'executes original SSH command after identity loading fails' {
        Mock Get-SSHAgentStatus { [pscustomobject]@{ Accessible = $true } }
        Mock Read-Host { 'y' }
        Mock Test-SSHAgentIdentity { $false }
        Mock Add-SSHAgentIdentity { $false }
        (Invoke-SSHCommand work hostname -PrepareAuthentication).Output | Should Be 'remote result'
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It
    }
}
