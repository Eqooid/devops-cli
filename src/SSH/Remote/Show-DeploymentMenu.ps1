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
            'Quick Pre-Deployment Check', 'Validate Deployment Configuration', 'Quick Deploy', 'Manage Deployment Profiles'
        )
        if ($choice -eq 0) { return }
        if ($choice -eq 3) { Show-QuickDeployMenu; continue }
        if ($choice -eq 4) { Show-DeploymentProfileMenu; continue }
        if ($choice -notin @(1, 2)) { continue }
        Invoke-DevOpsAction {
            if ($choice -eq 1) {
                $profile = Select-SSHProfile
                if (-not $profile) { return }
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

function Read-QuickDeployPlan {
    param([System.Collections.IDictionary]$Defaults, [switch]$RequireAvailableCompose)

    $prompts = [ordered]@{
        ComposeFile = 'Local Compose file'
        TargetDirectory = 'Canonical absolute Ubuntu deployment directory'
        Project = 'Stable Compose project name'
        Service = 'Expected Compose service'
        Image = 'Prebuilt Docker image with explicit tag or digest'
        HealthPath = 'HTTP health path on the published port (example /health)'
        VersionPath = 'HTTP version path (example /version)'
        ExpectedVersion = 'Expected version response body'
    }
    if ($Defaults) { Write-Host 'Press Enter to keep the displayed value, or type a replacement.' }
    $plan = @{}
    foreach ($field in $prompts.Keys) {
        if ($field -eq 'ExpectedVersion' -and -not $plan.VersionPath) { continue }
        $prompt = $prompts[$field]
        $saved = if ($Defaults) { $Defaults[$field] }
        if ($saved) { $prompt += " [$(ConvertTo-Json -InputObject $saved -Compress)]" }
        if ($field -eq 'VersionPath') {
            if ($saved) { $prompt += ' (type - to omit)' }
            else { $prompt += ' (Enter to omit)' }
        }
        $value = Read-Host $prompt
        if ($field -eq 'VersionPath' -and ($value -eq '-' -and $saved)) { continue }
        if ($value -ceq '' -and $saved) { $value = $saved }
        if ($field -ne 'VersionPath' -or $value) { $plan[$field] = $value }

        if ($RequireAvailableCompose -and $field -eq 'ComposeFile') {
            while ($true) {
                try {
                    $path = Resolve-QuickDeployComposePath $plan.ComposeFile
                    if ((Get-TransferLocalFileKind $path) -eq 'Regular') { $plan.ComposeFile = $path; break }
                    throw 'The path does not point to an available regular file.'
                }
                catch { Write-DevOpsMessage "Local Compose file '$($plan.ComposeFile)'. $($_.Exception.Message)" -Level WARN }
                $plan.ComposeFile = Read-Host 'Enter a replacement local Compose file (Enter to cancel)'
                if (-not $plan.ComposeFile) { return }
            }
        }
    }
    $plan
}

function Select-DeploymentProfile {
    param($Store)

    $profiles = @($Store.Profiles | Sort-Object Name)
    if (-not $profiles.Count) {
        Write-DevOpsMessage 'No saved deployment profiles. Use Enter Deployment Details to deploy and save one.' -Level INFO
        return
    }
    $choice = Show-Menu -Title 'SELECT DEPLOYMENT PROFILE' -Items @(
        $profiles | ForEach-Object { "$($_.Name) ($($_.HostAlias) / $($_.Plan.Project))" }
    )
    if ($choice -gt 0) { $profiles[$choice - 1] }
}

function Select-DeploymentProfileHost {
    param($Profile, [switch]$AllowUnavailable)

    $available = @(Get-SSHConfig | Where-Object Alias -eq $Profile.HostAlias).Count -gt 0
    $message = "Saved SSH host alias '$($Profile.HostAlias)'"
    if (-not $available) {
        $message += ' is unavailable'
        Write-DevOpsMessage "$message." -Level WARN
    }
    if ($available -or $AllowUnavailable) {
        if ($available) { Write-Host $message }
        if ((Read-DeploymentChoice 'Choose a different SSH host alias?') -ne $true) { return $Profile.HostAlias }
        return (Select-SSHProfile).Alias
    }
    (Select-SSHProfile -Title "$message - select a replacement").Alias
}

function Show-QuickDeployMenu {
    while ($true) {
        $choice = Show-Menu -Title 'QUICK DEPLOY' -Items @('Use Saved Profile', 'Enter Deployment Details')
        if ($choice -eq 0) { return }
        Invoke-DevOpsAction {
            if ($choice -eq 1) {
                $store = Read-DeploymentProfileStore
                $profile = Select-DeploymentProfile $store
                if (-not $profile) { return }
                $alias = Select-DeploymentProfileHost $profile
                if (-not $alias) { return }
                $plan = Read-QuickDeployPlan $profile.Plan -RequireAvailableCompose
                if ($plan) { Show-QuickDeployAction $alias $plan $store $profile }
            }
            elseif ($choice -eq 2) {
                $sshProfile = Select-SSHProfile
                if ($sshProfile) { Show-QuickDeployAction $sshProfile.Alias (Read-QuickDeployPlan) }
            }
        }
    }
}

function Save-QuickDeployProfile {
    param([string]$HostAlias, [hashtable]$Plan, $Store, $Profile)

    try {
        $prompt = if ($Profile) { "Save deployment inputs? [u] Update '$($Profile.Name)' / [n] New profile / Enter to skip" }
            else { 'Save deployment inputs as a new profile? [y/N]' }
        $choice = Read-Host $prompt
        if ($Profile -and $choice -eq 'u') {
            $record = New-DeploymentProfileRecord $Profile.Id $Profile.Name $HostAlias $Plan
        }
        elseif (($Profile -and $choice -eq 'n') -or (-not $Profile -and $choice -match '\A(?:y|yes)\z')) {
            $name = Read-Host 'New deployment profile name (Enter to cancel)'
            if (-not $name) { return }
            if (-not $Store) { $Store = Read-DeploymentProfileStore }
            $record = New-DeploymentProfileRecord ([guid]::NewGuid().ToString('N')) $name $HostAlias $Plan
        }
        else { return }
        Write-DeploymentProfileStore $Store $record
        Write-DevOpsMessage "Saved deployment profile '$($record.Name)'." -Level OK
    }
    catch {
        Write-DevOpsMessage "Deployment verified. Profile save failed. $($_.Exception.Message)" -Level WARN
    }
}

function Show-DeploymentProfileMenu {
    while ($true) {
        $choice = Show-Menu -Title 'MANAGE DEPLOYMENT PROFILES' -Items @(
            'List Saved Profiles', 'View Profile', 'Edit Profile', 'Delete Profile'
        )
        if ($choice -eq 0) { return }
        Invoke-DevOpsAction {
            $store = Read-DeploymentProfileStore
            if ($choice -eq 1 -and $store.Profiles.Count) {
                $store.Profiles | Sort-Object Name | Format-Table Name, HostAlias, @{ Label = 'Project'; Expression = { $_.Plan.Project } } -Wrap | Out-Host
                return
            }
            $profile = Select-DeploymentProfile $store
            if (-not $profile) { return }
            switch ($choice) {
                2 {
                    Write-Host "Profile $($profile.Name) on SSH alias $($profile.HostAlias)"
                    $profile.Plan | ConvertTo-Json | Write-Host
                }
                3 {
                    $alias = Select-DeploymentProfileHost $profile -AllowUnavailable
                    if (-not $alias) { return }
                    $name = Read-Host "Profile name [$($profile.Name)] (Enter to keep)"
                    if (-not $name) { $name = $profile.Name }
                    $plan = Read-QuickDeployPlan $profile.Plan
                    if (-not $plan) { return }
                    $record = New-DeploymentProfileRecord $profile.Id $name $alias $plan
                    if ((Read-DeploymentChoice "Save changes to profile '$($profile.Name)'?") -ne $true) { return }
                    Write-DeploymentProfileStore $store $record
                    Write-DevOpsMessage "Saved deployment profile '$name'." -Level OK
                }
                4 {
                    if ((Read-DeploymentChoice "Delete local profile '$($profile.Name)' ($($profile.HostAlias) / $($profile.Plan.Project))?") -ne $true) { return }
                    Write-DeploymentProfileStore $store -DeleteId $profile.Id
                    Write-DevOpsMessage "Deleted deployment profile '$($profile.Name)'." -Level OK
                }
            }
        }
    }
}

function Show-QuickDeployAction {
    param([string]$HostAlias, [hashtable]$Plan, $Store, $Profile)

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
    if ($result.Success -and $result.DeploymentOutcome -eq 'VERIFIED') {
        Save-QuickDeployProfile $HostAlias $Plan $Store $Profile
    }
}
