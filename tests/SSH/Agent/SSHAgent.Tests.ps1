# Pester 3.4.0. All service, credential and network boundaries are isolated.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

function New-AgentFixture {
    param([bool]$Accessible = $false, [string]$State = 'Disabled')
    [pscustomobject]@{
        State = $State; Supported = $true; SSHAvailable = $true; SSHAddAvailable = $true
        ServiceAvailable = $true; StartupType = 'Disabled'; ServiceStatus = 'Stopped'
        Accessible = $Accessible; Identities = @(); IdentityCount = 0
    }
}

Describe 'Read-only Windows agent detection' {
    BeforeEach {
        Mock Get-Command { [pscustomobject]@{ Source = 'fake-native' } } -ParameterFilter { $Name -in @('ssh', 'ssh-add') }
        Mock Get-Service { [pscustomobject]@{ Status = 'Running'; StartType = 'Manual' } }
        Mock Get-CimInstance { [pscustomobject]@{ StartMode = 'Manual' } }
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 0; Lines = @('256 SHA256:fixture custom key (ED25519)') } }
        Mock Invoke-SSHAgentServiceChange { throw 'Detection must not mutate services' }
        Mock Read-Host { throw 'Detection must not prompt' }
    }
    It 'detects a running accessible agent and parses fingerprints' {
        $status = Get-SSHAgentStatus
        $status.State | Should Be 'Ready'
        $status.IdentityCount | Should Be 1
        $status.Identities[0].Fingerprint | Should Be 'SHA256:fixture'
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'distinguishes a running agent without identities (native exit 1)' {
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 1; Lines = @('The agent has no identities.') } }
        $status = Get-SSHAgentStatus
        $status.State | Should Be 'Empty'
        $status.Accessible | Should Be $true
        $status.IdentityCount | Should Be 0
    }
    It 'does not confuse a running service with accessible agent communication' {
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 2; Lines = @('Error connecting to agent') } }
        (Get-SSHAgentStatus).State | Should Be 'Inaccessible'
    }
    It 'does not treat arbitrary exit-1 errors as an empty agent' {
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 1; Lines = @('unknown option') } }
        (Get-SSHAgentStatus).Accessible | Should Be $false
    }
    It 'reports inaccessible status if the native probe cannot start' {
        Mock Invoke-SSHAgentQuery { throw 'Executable became unavailable' }
        (Get-SSHAgentStatus).State | Should Be 'Inaccessible'
    }
    It 'detects service missing' {
        Mock Get-Service { $null }
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 2; Lines = @() } }
        (Get-SSHAgentStatus).State | Should Be 'ServiceMissing'
    }
    It 'detects ssh-add missing independently' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'ssh-add' }
        (Get-SSHAgentStatus).State | Should Be 'SSHAddMissing'
    }
    It 'detects ssh missing independently' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'ssh' }
        (Get-SSHAgentStatus).State | Should Be 'SSHMissing'
    }
    It 'detects disabled service' {
        Mock Get-CimInstance { [pscustomobject]@{ StartMode = 'Disabled' } }
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 2; Lines = @() } }
        (Get-SSHAgentStatus).State | Should Be 'Disabled'
    }
    It 'detects stopped service' {
        Mock Get-Service { [pscustomobject]@{ Status = 'Stopped' } }
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 2; Lines = @() } }
        (Get-SSHAgentStatus).State | Should Be 'Stopped'
    }
}

Describe 'Approved optional agent lifecycle' {
    BeforeEach {
        $script:SSHAgentSetupOffered = $false
        $script:status = New-AgentFixture
        Mock Get-SSHAgentStatus { $script:status }
        Mock Read-Host { 'y' }
        Mock Write-Host { }
        Mock Invoke-SSHAgentServiceChange { $script:status = New-AgentFixture $true 'Empty'; $true }
    }
    It 'approves setup and verifies resulting communication' {
        (Start-SSHAgentSetup -Automatic).Accessible | Should Be $true
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 1 -Exactly -Scope It -ParameterFilter { $Action -eq 'Start' }
        Assert-MockCalled Get-SSHAgentStatus -Times 2 -Exactly -Scope It
    }
    It 'accepts mixed case confirmation' {
        Mock Read-Host { 'YeS' }
        (Start-SSHAgentSetup).Accessible | Should Be $true
    }
    It 'declines setup and suppresses subsequent automatic offers' {
        Mock Read-Host { 'n' }
        $null = Start-SSHAgentSetup -Automatic
        $null = Start-SSHAgentSetup -Automatic
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
    }
    It 'allows explicit retry after an automatic decline' {
        Mock Read-Host { 'no' }
        $null = Start-SSHAgentSetup -Automatic
        Mock Read-Host { 'YES' }
        (Start-SSHAgentSetup).Accessible | Should Be $true
    }
    It 'handles cancelled UAC and does not repeat automatic setup' {
        Mock Invoke-SSHAgentServiceChange { throw (New-Object ComponentModel.Win32Exception(1223)) }
        (Start-SSHAgentSetup -Automatic).Accessible | Should Be $false
        $null = Start-SSHAgentSetup -Automatic
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 1 -Exactly -Scope It
    }
    It 'verifies actual state even when service startup reports failure' {
        Mock Invoke-SSHAgentServiceChange { $false }
        (Start-SSHAgentSetup).Accessible | Should Be $false
        Assert-MockCalled Get-SSHAgentStatus -Times 2 -Exactly -Scope It
    }
    It 'does not mutate an accessible agent' {
        $script:status = New-AgentFixture $true 'Ready'
        $null = Start-SSHAgentSetup
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
    }
    It 'falls back without lifecycle changes on unsupported platforms' {
        $script:status.Supported = $false
        $script:status.State = 'UnsupportedPlatform'
        (Start-SSHAgentSetup).Accessible | Should Be $false
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'requires confirmation before stopping the shared service' {
        Mock Read-Host { 'n' }
        $null = Stop-SSHAgent
        Assert-MockCalled Invoke-SSHAgentServiceChange -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-Host -Times 1 -Scope It -ParameterFilter { $Object -match 'other applications' }
    }
}

Describe 'Narrow UAC service operation' {
    BeforeEach {
        Mock Test-SSHAgentAdministrator { $false }
        Mock Start-Process {
            $script:launchArguments = $ArgumentList
            $value = [pscustomobject]@{ ExitCode = 0 }
            $value | Add-Member ScriptMethod Dispose { }
            $value
        }
    }
    It 'elevates only a fixed service command with Manual startup and UAC' {
        Invoke-SSHAgentServiceChange Start | Should Be $true
        Assert-MockCalled Start-Process -Times 1 -Exactly -Scope It -ParameterFilter { $Verb -eq 'RunAs' -and $WindowStyle -eq 'Hidden' -and $Wait -and $PassThru }
        $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($script:launchArguments[-1]))
        $decoded | Should Match 'StartupType Manual'
        $decoded | Should Match 'Start-Service -Name ssh-agent'
        $decoded | Should Not Match 'Automatic|devops.ps1|ssh-add|IdentityFile'
    }
    It 'propagates elevation cancellation to the approved setup handler' {
        Mock Start-Process { throw 'UAC cancelled' }
        { Invoke-SSHAgentServiceChange Start } | Should Throw
    }
}

Describe 'Effective host identity resolution' {
    BeforeEach {
        $script:key = Join-Path $TestDrive 'custom key'
        Set-Content -LiteralPath $script:key -Value 'synthetic fixture'
        $script:configLines = @('hostname server.example', 'user alice', 'pubkeyauthentication yes', 'identitiesonly yes', "identityfile `"$script:key`"")
        $script:savedSocket = $env:SSH_AUTH_SOCK
        Remove-Item Env:SSH_AUTH_SOCK -ErrorAction SilentlyContinue
        Mock Get-Command { [pscustomobject]@{ Source = 'fake-ssh' } } -ParameterFilter { $Name -eq 'ssh' }
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 0; Lines = $script:configLines } }
    }
    AfterEach { $env:SSH_AUTH_SOCK = $script:savedSocket }
    It 'resolves a custom path containing spaces and IdentitiesOnly without editing config' {
        $target = Resolve-SSHAgentTarget work
        $target.IdentityFiles.Count | Should Be 1
        $target.IdentityFiles[0] | Should Be $script:key
        $target.IdentitiesOnly | Should Be $true
        $target.CanUseAgent | Should Be $true
        Assert-MockCalled Invoke-SSHAgentQuery -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq '-G' -and $Arguments[1] -eq 'work' }
    }
    It 'keeps multiple configured identities' {
        $second = Join-Path $TestDrive 'second'
        Set-Content -LiteralPath $second -Value fixture
        $script:configLines += "identityfile $second"
        (Resolve-SSHAgentTarget work).IdentityFiles.Count | Should Be 2
    }
    It 'records missing files and never substitutes unrelated keys' {
        $script:configLines = @('identityfile missing-private-key')
        $target = Resolve-SSHAgentTarget work
        $target.IdentityFiles.Count | Should Be 0
        $target.MissingIdentityFiles.Count | Should Be 1
    }
    It 'resolves relative paths from the PowerShell working directory' {
        Push-Location $TestDrive
        try {
            $script:configLines = @('identityfile "custom key"')
            (Resolve-SSHAgentTarget work).IdentityFiles[0] | Should Be $script:key
        }
        finally { Pop-Location }
    }
    It 'expands home paths without accessing the real SSH directory' {
        $source = (Get-Command Resolve-SSHAgentTarget).ScriptBlock.ToString().Replace('$HOME', '$TestDrive')
        $source = 'function Resolve-SSHAgentTarget {' + $source + '}'
        . ([scriptblock]::Create($source))
        $script:configLines = @('identityfile "~/custom key"')
        (Resolve-SSHAgentTarget work).IdentityFiles[0] | Should Be $script:key
    }
    It 'does not prepare hosts with public key authentication disabled' {
        $script:configLines += 'pubkeyauthentication false'
        # ssh -G emits one effective value; replace the earlier fixture value.
        $script:configLines = @($script:configLines | Where-Object { $_ -ne 'pubkeyauthentication yes' })
        (Resolve-SSHAgentTarget work).CanUseAgent | Should Be $false
    }
    It 'respects IdentityAgent none and custom agents' {
        foreach ($agent in @('none', 'custom pipe')) {
            $script:configLines = @("identityagent $agent", "identityfile $script:key")
            (Resolve-SSHAgentTarget work).CanUseAgent | Should Be $false
        }
    }
    It 'preserves environment agent overrides' {
        $env:SSH_AUTH_SOCK = 'custom socket'
        (Resolve-SSHAgentTarget work).CanUseAgent | Should Be $false
    }
    It 'leaves unresolved tokens and public-only identities to native SSH' {
        $script:configLines = @('identityfile %unknown/key', "identityfile $script:key.pub", 'identityfile none')
        Set-Content -LiteralPath "$script:key.pub" -Value fixture
        (Resolve-SSHAgentTarget work).IdentityFiles.Count | Should Be 0
    }
}

Describe 'Central authentication preparation and session offers' {
    BeforeEach {
        $script:SSHIdentityOffers = @{}
        $script:target = [pscustomobject]@{ CanUseAgent = $true; IdentityFiles = @('custom key'); MissingIdentityFiles = @() }
        $script:loaded = $false
        Mock Resolve-SSHAgentTarget { $script:target }
        Mock Get-SSHAgentStatus { New-AgentFixture $true 'Empty' }
        Mock Start-SSHAgentSetup { New-AgentFixture $false }
        Mock Test-SSHAgentIdentity { $script:loaded }
        Mock Add-SSHAgentIdentity { $script:loaded = $true; $true }
        Mock Read-Host { 'y' }
        Mock Write-Host { }
    }
    It 'does not prompt when a relevant identity is already loaded' {
        $script:loaded = $true
        @(Initialize-SSHAuthentication work).Count | Should Be 0
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'offers one relevant identity and reuses the loaded identity' {
        Initialize-SSHAuthentication work
        Initialize-SSHAuthentication work
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It -ParameterFilter { $Path -eq 'custom key' }
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It
    }
    It 'suppresses a declined identity offer but tracks another identity separately' {
        Mock Read-Host { 'no' }
        Initialize-SSHAuthentication work
        Initialize-SSHAuthentication work
        $script:target.IdentityFiles = @('other key')
        Initialize-SSHAuthentication other
        Assert-MockCalled Read-Host -Times 2 -Exactly -Scope It
        Assert-MockCalled Add-SSHAgentIdentity -Times 0 -Exactly -Scope It
    }
    It 'falls back after loading failure without retry loops' {
        Mock Add-SSHAgentIdentity { $false }
        @(Initialize-SSHAuthentication work).Count | Should Be 0
        Initialize-SSHAuthentication work
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It
    }
    It 'allows explicit loading retry after decline' {
        Mock Read-Host { 'no' }
        Initialize-SSHAuthentication work
        Mock Read-Host { 'y' }
        Initialize-SSHAuthentication work -Explicit
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It
    }
    It 'revalidates an identity removed externally and offers loading if never offered before' {
        $script:loaded = $true
        Initialize-SSHAuthentication work
        $script:loaded = $false
        Initialize-SSHAuthentication work
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It
    }
    It 'selects just one of multiple applicable identities' {
        $script:target.IdentityFiles = @('first', 'second')
        Mock Read-Host { if ($Prompt -match 'number') { '2' } else { 'y' } }
        Initialize-SSHAuthentication work
        Assert-MockCalled Add-SSHAgentIdentity -Times 1 -Exactly -Scope It -ParameterFilter { $Path -eq 'second' }
    }
    It 'permits skipping ambiguous identities and suppresses that offer' {
        $script:target.IdentityFiles = @('first', 'second')
        Mock Read-Host { '' }
        Initialize-SSHAuthentication work
        Initialize-SSHAuthentication work
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It
        Assert-MockCalled Add-SSHAgentIdentity -Times 0 -Exactly -Scope It
    }
    It 'falls back after unavailable or declined setup' {
        Mock Get-SSHAgentStatus { New-AgentFixture $false }
        @(Initialize-SSHAuthentication work).Count | Should Be 0
        Assert-MockCalled Start-SSHAgentSetup -Times 1 -Exactly -Scope It -ParameterFilter { $Automatic }
        Assert-MockCalled Add-SSHAgentIdentity -Times 0 -Exactly -Scope It
    }
    It 'does not offer agent setup for a host without an applicable key' {
        $script:target.IdentityFiles = @()
        Initialize-SSHAuthentication work
        Assert-MockCalled Get-SSHAgentStatus -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'falls back after configuration resolution fails without contaminating the success stream' {
        Mock Resolve-SSHAgentTarget { throw 'invalid config' }
        @(Initialize-SSHAuthentication work).Count | Should Be 0
    }
}

Describe 'Fingerprint identity operations' {
    BeforeEach {
        $script:key = Join-Path $TestDrive 'my custom key'
        Set-Content -LiteralPath $script:key -Value synthetic
        Mock Get-SSHIdentityFingerprint { 'SHA256:selected' }
        Mock Get-SSHAgentIdentity { @([pscustomobject]@{ Fingerprint = 'SHA256:unrelated'; Description = 'my custom key' }) }
        Mock Get-Command { [pscustomobject]@{ Source = 'fake-add' } } -ParameterFilter { $Name -eq 'ssh-add' }
        Mock Read-Host { 'y' }
    }
    It 'does not match misleading comments or filenames' { Test-SSHAgentIdentity $script:key | Should Be $false }
    It 'matches actual fingerprints' {
        Mock Get-SSHAgentIdentity { [pscustomobject]@{ Fingerprint = 'SHA256:selected'; Description = 'different comment' } }
        Test-SSHAgentIdentity $script:key | Should Be $true
    }
    It 'loads a custom spaced path with inherited console handles then verifies state' {
        $script:loadComplete = $false
        Mock Get-SSHAgentIdentity { if ($script:loadComplete) { [pscustomobject]@{ Fingerprint = 'SHA256:selected' } } }
        Mock Start-Process {
            $script:loadComplete = $true
            $process = [pscustomobject]@{ ExitCode = 0 }
            $process | Add-Member ScriptMethod Dispose { }
            $process
        }
        Add-SSHAgentIdentity $script:key | Should Be $true
        Assert-MockCalled Start-Process -Times 1 -Exactly -Scope It -ParameterFilter {
            $NoNewWindow -and $Wait -and $PassThru -and $ArgumentList[0] -eq ('"' + $script:key + '"')
        }
    }
    It 'refuses missing identity files before ssh-add' { { Add-SSHAgentIdentity (Join-Path $TestDrive 'absent') } | Should Throw }
    It 'never removes unrelated identities or uses ssh-add -D' {
        Mock Invoke-SSHAgentQuery { [pscustomobject]@{ ExitCode = 0; Lines = @() } }
        Remove-SSHAgentIdentity $script:key | Should Be $true
        Assert-MockCalled Invoke-SSHAgentQuery -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments.Count -eq 2 -and $Arguments[0] -eq '-d' -and $Arguments[1] -eq $script:key }
    }
    It 'declined removal does not change identities' {
        Mock Read-Host { 'no' }
        Mock Invoke-SSHAgentQuery { throw 'must not remove' }
        Remove-SSHAgentIdentity $script:key | Should Be $false
        Assert-MockCalled Invoke-SSHAgentQuery -Times 0 -Exactly -Scope It
    }
}
