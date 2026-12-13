# ============================================================
# DevOps CLI - Main Application
# T13: Interactive Terminal UI
#
# Compatible with Windows PowerShell 5.1.
# ============================================================

param([string]$Command, [string]$Action)

$ErrorActionPreference = "Stop"

# STEP 1: Define the project paths.
$projectRoot = $PSScriptRoot

$configDirectory = Join-Path $projectRoot "src/SSH/Config"
$connectionDirectory = Join-Path $projectRoot "src/SSH/Connection"
$keyDirectory = Join-Path $projectRoot "src/SSH/Key"
$remoteDirectory = Join-Path $projectRoot "src/SSH/Remote"


# STEP 2: Load an existing PowerShell function.
function Import-DevOpsFunction {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "Required script was not found: $FilePath"
    }

    . $FilePath
}


# STEP 3: Load the SSH functions.
#
# Dot-sourcing inside this loader function would only load
# functions into the loader's scope. Instead, load them at
# script scope below.

$scriptFiles = @(
    (Join-Path $projectRoot "src/UI/Show-Menu.ps1")
    (Join-Path $projectRoot "src/UI/Write-DevOpsUI.ps1")
    (Join-Path $projectRoot "src/SSH/Agent/SSHAgent.ps1")
    (Join-Path $projectRoot "src/SSH/Agent/Show-SSHAgentMenu.ps1")
    (Join-Path $configDirectory "New-SSHConfig.ps1")
    (Join-Path $configDirectory "Get-SSHConfig.ps1")
    (Join-Path $configDirectory "Set-SSHConfig.ps1")
    (Join-Path $configDirectory "Remove-SSHConfig.ps1")

    (Join-Path $connectionDirectory "Test-SSHConnection.ps1")
    (Join-Path $connectionDirectory "Connect-SSH.ps1")

    (Join-Path $keyDirectory "Get-SSHKey.ps1")
    (Join-Path $keyDirectory "New-SSHKey.ps1")
    (Join-Path $keyDirectory "Test-SSHKey.ps1")
    (Join-Path $keyDirectory "Install-SSHPublicKey.ps1")
    (Join-Path $projectRoot "src/SSH/Setup/Start-SSHQuickSetup.ps1")

    (Join-Path $remoteDirectory "Invoke-SSHCommand.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteSystemInfo.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteSystemInfo.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteService.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteServiceStatus.ps1"),
    (Join-Path $remoteDirectory "Invoke-RemoteServiceAction.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteLog.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteLogMenu.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteProcess.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteProcessMenu.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteServerHealth.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteServerHealthMenu.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteNetworkDiagnostics.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteNetworkDiagnosticsMenu.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteServerSecurity.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteServerSecurityMenu.ps1"),
    (Join-Path $remoteDirectory "Invoke-RemoteFileTransfer.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteFileTransferMenu.ps1"),
    (Join-Path $remoteDirectory "Get-RemoteDocker.ps1"),
    (Join-Path $remoteDirectory "Invoke-RemoteDockerSetup.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteDockerMenu.ps1"),
    (Join-Path $remoteDirectory "Invoke-RemoteBackup.ps1"),
    (Join-Path $remoteDirectory "Show-RemoteBackupMenu.ps1"),
    (Join-Path $remoteDirectory "Test-DeploymentPlan.ps1"),
    (Join-Path $remoteDirectory "Invoke-DeploymentPreflight.ps1"),
    (Join-Path $remoteDirectory "Invoke-QuickDeploy.ps1"),
    (Join-Path $remoteDirectory "DeploymentProfiles.ps1"),
    (Join-Path $remoteDirectory "Show-DeploymentMenu.ps1")
)

foreach ($file in $scriptFiles) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Required script was not found: $file"
    }

    . $file
}


# STEP 4: Define reusable UI functions.
function Wait-DevOpsInput {
    Write-DevOpsHostLine ''
    Read-Host "Press Enter to continue" | Out-Null
}


function Invoke-DevOpsAction {
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,
        [switch]$NoHeader
    )

    $consoleState = @(Get-DevOpsConsoleState)
    try {
        Clear-Host
        if (-not $NoHeader) { Show-DevOpsHeader }
        & $Action
    }
    catch {
        Write-DevOpsMessage $_.Exception.Message -Level ERROR
        Write-Verbose ($_ | Out-String)
        Write-DevOpsMessage 'Technical details are available in $Error[0] when dot-sourced.'
    }
    finally { Restore-DevOpsConsoleState $consoleState }

    Wait-DevOpsInput
}


# STEP 5: SSH Configuration menu.
function Show-SSHConfigMenu {

    while ($true) {
        $choice = Show-Menu -Title 'SSH CONFIGURATION' -Items @('List SSH configurations', 'Create SSH configuration', 'Update SSH configuration', 'Delete SSH configuration')

        switch ($choice) {

            "1" {
                Invoke-DevOpsAction {
                    Show-SSHConfigTable -Configurations @(Get-SSHConfig)
                }
            }

            "2" {
                Invoke-DevOpsAction {
                    $aliasName = Read-Host "SSH alias"
                    $hostName = Read-Host "HostName / IP address"
                    $username = Read-Host "Ubuntu username"
                    $portInput = Read-Host "SSH port (default: 22)"
                    $identityFile = Read-Host "Identity file (optional)"

                    $port = 22

                    if (-not [string]::IsNullOrWhiteSpace($portInput)) {
                        $port = [int]$portInput
                    }

                    $parameters = @{
                        Alias    = $aliasName
                        HostName = $hostName
                        Username = $username
                        Port     = $port
                    }

                    if (-not [string]::IsNullOrWhiteSpace($identityFile)) {
                        $parameters.IdentityFile = $identityFile
                    }

                    New-SSHConfig @parameters
                    Write-DevOpsMessage 'SSH configuration saved.' -Level OK
                }
            }

            "3" {
                Invoke-DevOpsAction {
                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    Write-Host ""
                    Write-Host "Leave a field empty to keep its current value."
                    Write-Host ""

                    $hostName = Read-Host "New HostName"
                    $username = Read-Host "New username"
                    $portInput = Read-Host "New port"
                    $identityFile = Read-Host "New identity file"

                    $parameters = @{
                        Alias = $profile.Alias
                    }

                    if (-not [string]::IsNullOrWhiteSpace($hostName)) {
                        $parameters.HostName = $hostName
                    }

                    if (-not [string]::IsNullOrWhiteSpace($username)) {
                        $parameters.Username = $username
                    }

                    if (-not [string]::IsNullOrWhiteSpace($portInput)) {
                        $parameters.Port = [int]$portInput
                    }

                    if (-not [string]::IsNullOrWhiteSpace($identityFile)) {
                        $parameters.IdentityFile = $identityFile
                    }

                    if ($parameters.Count -eq 1) {
                        Write-Host "No changes requested."
                    }
                    else {
                        Set-SSHConfig @parameters
                        Write-DevOpsMessage 'SSH configuration updated.' -Level OK
                    }
                }
            }

            "4" {
                Invoke-DevOpsAction {
                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    Write-Host ""
                    Write-Host "Previewing the deletion:"
                    Remove-SSHConfig -Alias $profile.Alias -WhatIf

                    Write-Host ""
                    $confirm = Read-Host "Delete this alias? (yes/no)"

                    if ($confirm -ceq "yes") {
                        Remove-SSHConfig `
                            -Alias $profile.Alias `
                            -Confirm:$false
                        Write-DevOpsMessage 'SSH configuration deleted.' -Level OK
                    }
                    else {
                        Write-DevOpsMessage 'Deletion cancelled.' -Level WARN
                    }
                }
            }

            "0" {
                return
            }

            default {
                Write-Host "Invalid option."
                Wait-DevOpsInput
            }
        }
    }
}


# STEP 6: SSH Connection menu.
function Show-SSHConnectionMenu {

    while ($true) {
        $choice = Show-Menu -Title 'SSH CONNECTION' -Items @('Test SSH connection', 'Connect to SSH server')

        switch ($choice) {

            "1" {
                Invoke-DevOpsAction {
                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    $result = Test-SSHConnection -Alias $profile.Alias
                    $result | Format-List | Out-Host
                    if ($result.Reachable) { Write-DevOpsMessage 'TCP port reachable; SSH login has not been verified.' -Level OK }
                    else { Write-DevOpsMessage "TCP port unreachable. $($result.Error)" -Level ERROR }
                }
            }

            "2" {
                Invoke-DevOpsAction {
                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    Connect-SSH -Alias $profile.Alias -PrepareAuthentication
                }
            }

            "0" {
                return
            }

            default {
                Write-Host "Invalid option."
                Wait-DevOpsInput
            }
        }
    }
}


# STEP 7: SSH Key Management menu.
function Show-SSHKeyMenu {

    while ($true) {
        $choice = Show-Menu -Title 'SSH KEY MANAGEMENT' -Items @('List SSH keys', 'Generate ED25519 SSH key', 'Validate SSH key pair', 'Install public key on Ubuntu')

        switch ($choice) {

            "1" {
                Invoke-DevOpsAction {
                    Get-SSHKey | Format-List
                }
            }

            "2" {
                Invoke-DevOpsAction {
                    $keyName = Read-Host "New key name"
                    $comment = Read-Host "Key comment (optional)"

                    $parameters = @{
                        Name = $keyName
                    }

                    if (-not [string]::IsNullOrWhiteSpace($comment)) {
                        $parameters.Comment = $comment
                    }

                    New-SSHKey @parameters | Format-List | Out-Host
                    Write-DevOpsMessage 'SSH key pair created.' -Level OK
                }
            }

            "3" {
                Invoke-DevOpsAction {
                    $privateKeyPath = Read-Host "Private key path"

                    $result = Test-SSHKey -PrivateKeyPath $privateKeyPath
                    $result | Format-List | Out-Host
                    if ($result.IsValid) { Write-DevOpsMessage 'SSH key pair is valid.' -Level OK }
                    else { Write-DevOpsMessage "Invalid SSH key pair. $($result.Error)" -Level ERROR }
                }
            }

            "4" {
                Invoke-DevOpsAction {
                    $profile = Select-SSHProfile
                    if (-not $profile) { return }
                    $publicKeyPath = Read-Host "Public key path"

                    Write-Host ""
                    Write-Host "This will modify authorized_keys on the server."
                    $confirm = Read-Host "Continue? (yes/no)"

                    if ($confirm -ceq "yes") {
                        $result = Install-SSHPublicKey `
                            -PrepareAuthentication `
                            -Alias $profile.Alias `
                            -PublicKeyPath $publicKeyPath
                        $result | Format-List | Out-Host
                        if ($result.Success) { Write-DevOpsMessage "Public key: $($result.Status)." -Level OK }
                        else { Write-DevOpsMessage 'Public key installation failed.' -Level ERROR }
                    }
                    else {
                        Write-DevOpsMessage 'Installation cancelled.' -Level WARN
                    }
                }
            }

            "0" {
                return
            }

            default {
                Write-Host "Invalid option."
                Wait-DevOpsInput
            }
        }
    }
}


# STEP 8: Remote System Information menu action.
function Invoke-RemoteSystemInfoMenuAction {
    Invoke-DevOpsAction {
        $profile = Select-SSHProfile
        if (-not $profile) { return }

        # The presentation function handles SSH and its own error messages.
        # Suppress its Boolean return value in the interactive menu.
        $null = Show-RemoteSystemInfo -HostAlias $profile.Alias -PrepareAuthentication
    }
}


# ============================================================
# T15.3: Remote Service Management menu.
# ============================================================
function Show-RemoteServiceMenu {

    while ($true) {

        $choice = Show-Menu `
            -Title 'REMOTE SERVICE MANAGEMENT' `
            -Items @(
                'List Services',
                'Check Service Status',
                'Start Service',
                'Stop Service',
                'Restart Service'
            )

        switch ($choice) {

            "1" {
                Invoke-DevOpsAction {

                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    Write-Host ""
                    Write-Host "Retrieving remote services..." `
                        -ForegroundColor Yellow
                    Write-Host ""

                    $services = @(
                        Get-RemoteService -HostAlias $profile.Alias -PrepareAuthentication
                    )

                    if ($services.Count -eq 0) {
                        Write-DevOpsMessage `
                            "No services found." `
                            -Level WARN
                    }
                    else {
                        $services |
                            Sort-Object Name |
                            Format-Table `
                                Name,
                                ActiveState,
                                SubState `
                                -AutoSize |
                            Out-Host

                        Write-Host ""
                        Write-DevOpsMessage `
                            "Retrieved $($services.Count) services." `
                            -Level OK
                    }
                }
            }

            "2" {
                Invoke-DevOpsAction {

                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    $serviceName = Read-Host "Service name (e.g. ssh)"

                    if ([string]::IsNullOrWhiteSpace($serviceName)) {
                        throw "Service name cannot be empty."
                    }

                    Write-Host ""
                    Write-Host "Retrieving service status..." `
                        -ForegroundColor Yellow
                    Write-Host ""

                    $service = Get-RemoteServiceStatus `
                        -PrepareAuthentication `
                        -HostAlias $profile.Alias `
                        -ServiceName $serviceName

                    Write-Host "SERVICE INFORMATION" `
                        -ForegroundColor Cyan

                    Write-Host "----------------------------------------" `
                        -ForegroundColor DarkGray

                    Write-Host ""

                    $service |
                        Format-List `
                            HostAlias,
                            Name,
                            Description,
                            LoadState,
                            ActiveState,
                            SubState,
                            UnitFileState,
                            MainPID,
                            IsActive,
                            IsRunning |
                        Out-Host

                    Write-DevOpsMessage `
                        "Service status retrieved." `
                        -Level OK
                }
            }

            { $_ -in @("3", "4", "5") } {

                $selectedAction = switch ($choice) {
                    "3" { "Start" }
                    "4" { "Stop" }
                    "5" { "Restart" }
                }

                Invoke-DevOpsAction {

                    $profile = Select-SSHProfile
                    if (-not $profile) { return }

                    $serviceName = Read-Host "Service name"

                    if ([string]::IsNullOrWhiteSpace($serviceName)) {
                        throw "Service name cannot be empty."
                    }

                    Write-Host ""
                    Write-Host "Requested action: $selectedAction" `
                        -ForegroundColor Yellow

                    Write-Host "SSH host: $($profile.Alias)"
                    Write-Host "Service: $serviceName"
                    Write-Host ""

                    $confirmation = Read-Host "Type YES to confirm"

                    if ($confirmation -ne "YES") {
                        Write-Host "Action cancelled." `
                            -ForegroundColor Yellow
                        return
                    }

                    Write-Host ""
                    Write-Host "Executing remote service action..." `
                        -ForegroundColor Yellow

                    $result = Invoke-RemoteServiceAction `
                        -PrepareAuthentication `
                        -HostAlias $profile.Alias `
                        -ServiceName $serviceName `
                        -Action $selectedAction

                    Write-Host ""
                    Write-Host "SERVICE ACTION RESULT" `
                        -ForegroundColor Cyan

                    Write-Host "----------------------------------------" `
                        -ForegroundColor DarkGray

                    $result |
                        Format-List `
                            HostAlias,
                            ServiceName,
                            Action,
                            Success,
                            ExitCode,
                            StatusVerified |
                        Out-Host

                    Write-DevOpsMessage `
                        "Remote service action completed." `
                        -Level OK

                    if (-not $result.StatusVerified) {
                        Write-DevOpsMessage $result.VerificationError -Level WARN
                    }
                }
            }

            "0" {
                return
            }

            default {
                Write-Host "Invalid option."
                Wait-DevOpsInput
            }
        }
    }
}


# STEP 9: Main application menu.
function Start-DevOpsCLI {

    while ($true) {
       $choice = Show-Menu `
            -Title 'Main Menu' `
            -Items @(
                'SSH Quick Setup',
                'SSH Configuration',
                'SSH Connection',
                'SSH Key Management',
                'Remote System Information',
                'Remote Service Management',
                'SSH Agent Management',
                'Remote Log Management',
                'Process Management',
                'Server Health',
                'Network Diagnostics',
                'Server Security Audit',
                'File Transfer',
                'Docker Management',
                'Backup Management',
                'Deployment Management'
            ) `
            -Root `
            -Descriptions @(
                'Configure a Linux connection',
                'Manage SSH host settings',
                'Connect to Linux servers',
                'Manage SSH authentication keys',
                'View Linux server system information',
                'Inspect Linux services and their status',
                'Manage optional SSH authentication caching',
                'Inspect Ubuntu journals and scan recent errors',
                'Inspect processes and gracefully stop one PID',
                'Check CPU, memory, storage, and inodes',
                'Inspect routes, name resolution, TCP, and listeners',
                'Review firewall, SSH, listeners, and deployment permissions',
                'Upload or download one file',
                'Check Docker, Compose, and containers',
                'Back up, verify, and test-restore selected files',
                'Check readiness, deploy, recover, or roll back'
            )

        switch ($choice) {

            "1" {
                Invoke-DevOpsAction { Start-SSHQuickSetup -InteractiveMenu | Format-List }
            }

            "2" {
                Show-SSHConfigMenu
            }

            "3" {
                Show-SSHConnectionMenu
            }

            "4" {
                Show-SSHKeyMenu
            }
            "5" {
                Invoke-RemoteSystemInfoMenuAction
            }
            "6" {
                Show-RemoteServiceMenu
            }
            "7" {
                Show-SSHAgentMenu
            }
            "8" {
                Show-RemoteLogMenu
            }
            "9" {
                Show-RemoteProcessMenu
            }
            "10" {
                Show-RemoteServerHealthMenu
            }
            "11" {
                Show-RemoteNetworkDiagnosticsMenu
            }
            "12" {
                Show-RemoteServerSecurityMenu
            }
            "13" {
                Show-RemoteFileTransferMenu
            }
            "14" {
                Show-RemoteDockerMenu
            }
            "15" {
                Show-RemoteBackupMenu
            }
            "16" {
                Show-DeploymentMenu
            }
            "0" {
                Write-Host "Goodbye!"
                return
            }
            default {
                Write-Host "Invalid option."
                Wait-DevOpsInput
            }
        }
    }
}


# STEP 10: Start the application.
if ($MyInvocation.InvocationName -ne '.') {
    if ($Command -eq 'ssh' -and $Action -eq 'setup' -and $args.Count -eq 0) {
        $result = Start-SSHQuickSetup
        $result | Format-List
        if ($result.Success) { exit 0 }
        if ($result.Status -eq 'Cancelled') { exit 2 }
        exit 1
    }
    elseif ($Command -or $Action -or $args.Count -gt 0) {
        Write-Host 'Usage: .\devops.ps1 [ssh setup]' -ForegroundColor Red
        exit 1
    }
    else {
        try { Start-DevOpsCLI }
        catch {
            Write-DevOpsMessage $_.Exception.Message -Level ERROR
            exit 1
        }
    }
}
