function Read-DeploymentList {
    param([string]$Prompt)
    do {
        $entry = Read-Host "$Prompt (Enter to finish)"
        if ($entry) { $entry }
    } while ($entry)
}

function Read-DeploymentChoice {
    param([string]$Prompt)
    switch -Regex (Read-Host "$Prompt [y/n]") {
        '\A(?:y|yes)\z' { $true }
        '\A(?:n|no)\z' { $false }
        default { $null }
    }
}

function Read-DeploymentPlan {
    $plan = @{
        Mode = Read-Host 'Deployment mode [Artifact/Docker]'
        Deployment = Read-Host 'Deployment type [First/Update]'
        TargetDirectory = Read-Host 'Canonical absolute Ubuntu target directory'
        AllowCreateTarget = $false
    }
    if ($plan.Deployment -eq 'First') { $plan.AllowCreateTarget = Read-DeploymentChoice 'May the deployment create a missing target?' }
    switch ($plan.Mode) {
        Artifact {
            $plan.ArtifactPath = Read-Host 'Local artifact file'
            $runtime = Read-Host 'Required executable on the Ubuntu account PATH (Enter for none)'
            $plan.Runtime = if ($runtime) { $runtime } else { $null }
        }
        Docker {
            $plan.ImageReference = Read-Host 'Docker image reference (without registry credentials)'
            $plan.RequireCompose = Read-DeploymentChoice 'Does the plan require Docker Compose?'
        }
    }
    $plan.RequiredPorts = @(Read-DeploymentList 'TCP port that must be free')
    if ($plan.Deployment -eq 'Update') {
        $plan.ApplicationPorts = @(Read-DeploymentList 'TCP port expected to belong to the application being updated')
        $plan.BackupFiles = @(Read-DeploymentList 'Absolute Ubuntu file path to back up')
    }
    $plan.RequiredEndpoints = @(Read-DeploymentList 'Required TCP endpoint as host:port or [IPv6]:port')
    $plan.EnvironmentFiles = @(Read-DeploymentList 'Required environment file path (path only)')
    $plan.RequiredSecurityChecks = @(Read-DeploymentList 'Mandatory audit finding (Firewall, SSHConfiguration, SSHAuthentication, Listeners, Identity, DeploymentDirectory)')
    $bytes = Read-Host 'Minimum target free bytes (Enter for the documented default)'
    $inodes = Read-Host 'Minimum target free inodes (Enter for the documented default)'
    if ($bytes) { $plan.MinimumFreeBytes = $bytes }
    if ($inodes) { $plan.MinimumFreeInodes = $inodes }
    $plan
}

function Show-DeploymentPreflight {
    param($Report)
    Write-Host "Target $($Report.HostAlias)"
    Write-Host "Checked at $($Report.CheckedAtUtc.ToString('o'))"
    $Report.Summary | Format-List | Out-Host
    foreach ($check in $Report.Checks) {
        $reason = ConvertTo-RemoteLogDisplayText $check.Reason 512
        Write-Host "[$($check.Status)] $($check.Check) ($($check.Requirement), $($check.Verification), $($check.Effect))"
        Write-Host "  $reason"
        if ($check.Evidence.Observations.Scope) {
            Write-Host "  $(ConvertTo-RemoteLogDisplayText $check.Evidence.Observations.Scope 512)"
        }
        if ($check.NextStep) { Write-Host "  $($check.NextStep)" }
    }
    Write-Host $Report.Status
    if ($Report.Blockers.Count) {
        Write-Host 'Blockers'
        foreach ($finding in $Report.Blockers) {
            Write-Host "  $($finding.Check) - $(ConvertTo-RemoteLogDisplayText $finding.Reason 512)"
        }
    }
}

function Show-DeploymentMenu {
    while ($true) {
        $choice = Show-Menu -Title 'DEPLOYMENT MANAGEMENT' -Items @(
            'Quick Pre-Deployment Check', 'Validate Deployment Configuration', 'Quick Deploy'
        )
        if ($choice -eq 0) { return }
        if ($choice -notin @(1, 2, 3)) { continue }
        Invoke-DevOpsAction {
            if ($choice -in @(1, 3)) {
                $profile = Select-SSHProfile
                if (-not $profile) { return }
                if ($choice -eq 3) { Show-QuickDeployAction $profile.Alias; return }
                $plan = Read-DeploymentPlan
                Show-DeploymentPreflight (Invoke-DeploymentPreflight -HostAlias $profile.Alias -Plan $plan -InteractiveAuthentication)
            }
            else {
                $validation = Test-DeploymentPlan (Read-DeploymentPlan)
                if ($validation.Valid) { Write-DevOpsMessage 'Configuration is valid. Run Quick Pre-Deployment Check to assess server readiness.' }
                else {
                    foreach ($issue in $validation.Issues) {
                        Write-DevOpsMessage "$($issue.Field) - $($issue.Reason)" -Level ERROR
                    }
                }
            }
        }
    }
}

function Show-QuickDeployAction {
    param([string]$HostAlias)

    $plan = @{
        ComposeFile = Read-Host 'Local Compose file'
        TargetDirectory = Read-Host 'Canonical absolute Ubuntu deployment directory'
        Project = Read-Host 'Stable Compose project name'
        Service = Read-Host 'Expected Compose service'
        Image = Read-Host 'Prebuilt Docker image with explicit tag or digest'
        HealthPath = Read-Host 'HTTP health path on the published port (example /health)'
        VersionPath = Read-Host 'HTTP version path (example /version, Enter to omit)'
    }
    if ($plan.VersionPath) { $plan.ExpectedVersion = Read-Host 'Expected version response body' }
    $result = Invoke-QuickDeploy -HostAlias $HostAlias -Plan $plan -InteractiveAuthentication -PresentPreflight {
        param($preflight)
        Show-DeploymentPreflight $preflight
    } -ApproveDockerSudo {
        param($target)
        Write-Host "Docker access as the SSH account is restricted on $target. Ubuntu will prompt here if it needs your sudo password. Quick Deploy will ask separately before making deployment changes."
        $choice = Read-Host 'Retry Docker operations with sudo? [y/N]'
        if ($choice -match '\A(?:y|yes)\z') { $true }
        elseif ($choice -match '\A(?:n|no)\z') { $false }
    } -ConfirmDeployment {
        param($preview, [scriptblock]$readTerminalConfirmation)
        $preview | Format-List | Out-Host
        if ($readTerminalConfirmation) { & $readTerminalConfirmation }
        else { Read-DeploymentChoice 'Approve the displayed Quick Deploy and its remote writes?' }
    }
    $result | Select-Object -Property * -ExcludeProperty Preflight, Health, Version, Observation | Format-List | Out-Host
    foreach ($name in @('Health', 'Version', 'Observation')) {
        if ($result.$name) {
            Write-Host $name
            $result.$name | Format-List | Out-Host
        }
    }
}
