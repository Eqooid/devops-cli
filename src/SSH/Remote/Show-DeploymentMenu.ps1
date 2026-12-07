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

function Get-QuickDeployLocalModel {
    param([string[]]$Arguments)

    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $python) { throw 'Install Windows Python 3.11 or later and PyYAML for Compose discovery.' }
    $output = & $python.Source -P (Join-Path $PSScriptRoot 'Deployment/ResolveQuickDeployCompose.py') @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'Local Compose discovery failed. Check Windows Python 3.11+, PyYAML and Docker Compose v2.' }
    $result = ConvertFrom-Json -InputObject $output -ErrorAction Stop
    if ($result.Error) { throw (ConvertTo-RemoteLogDisplayText $result.Error 1024) }
    $result
}

function Select-QuickDeploySource {
    param([string]$Saved)

    $prompt = 'Local Compose project folder or file (Enter to cancel)'
    if ($Saved) { $prompt = "Local Compose project folder or file [$Saved] (Enter to keep)" }
    $value = Read-Host $prompt
    if (-not $value) { $value = $Saved }
    while ($value) {
        try {
            $value = $value.Trim()
            if ($value.Length -ge 2 -and $value[0] -in '"', "'" -and $value[-1] -eq $value[0]) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            # The transfer helper normally requires a final filename, including when the input here is "." or a drive root.
            $path = [IO.Path]::GetDirectoryName((Get-TransferLocalPath ([IO.Path]::Combine($value, '__devops_source__'))))
            switch (Get-TransferLocalFileKind $path) {
                Regular { return $path }
                Directory {
                    $found = Get-QuickDeployLocalModel @('--candidates', $path)
                    $files = @($found.Paths)
                    if ($files.Count -eq 1) { return $files[0] }
                    if ($files.Count -gt 1) {
                        for ($i = 0; $i -lt $files.Count; $i++) { Write-Host "[$($i + 1)] $($files[$i])" }
                        do {
                            $answer = Read-Host 'Select the Compose file number (Enter or 0 to cancel)'
                            if (-not $answer -or $answer -eq '0') { return }
                            $choice = 0
                            if ([int]::TryParse($answer, [ref]$choice) -and $choice -gt 0 -and $choice -le $files.Count) {
                                return $files[$choice - 1]
                            }
                        } while ($true)
                    }
                    Write-DevOpsMessage "No Compose entry files found in '$path'." -Level WARN
                }
                default { Write-DevOpsMessage "Local Compose file or directory '$path' is unavailable." -Level WARN }
            }
        } catch { Write-DevOpsMessage $_.Exception.Message -Level WARN }
        $value = Read-Host 'Enter a replacement local Compose file or folder (Enter to cancel)'
    }
}

function Read-QuickDeployValue {
    param([string]$Prompt, [string]$Default)
    if ($Default) { $Prompt += " [$Default] (Enter to keep)" }
    $value = Read-Host $Prompt
    if ($value) { return $value }
    $Default
}

function Read-QuickDeployProbe {
    param($model, $Defaults, $plan)
    $ports = @($model.Ports)
    $port = $ports[0]
    if ($ports.Count -gt 1) {
        if ($Defaults.ProbePort) { $ports = @($ports | Sort-Object { $_.published -ne $Defaults.ProbePort }) }
        $choices = @(foreach ($p in $ports) {
            $saved = if ($Defaults.ProbePort -eq $p.published) { ' (saved probe)' }
            $address = if ($p.host_ip) { $p.host_ip } else { '0.0.0.0' }
            "${address}:$($p.published) -> $($p.target)/tcp$saved"
        })
        $choice = Show-Menu -Title 'SELECT PUBLISHED HTTP PROBE PORT' -Items $choices
        if ($choice -lt 1 -or $choice -gt $ports.Count) { return }
        $port = $ports[$choice - 1]
        $plan.ProbePort = [string]$port.published
    }
    Write-Host "Service $($plan.Service), image $($plan.Image), probe port $($port.published) -> $($port.target)/tcp."
    $health = $Defaults.HealthPath
    if (-not $health) { $health = $model.Health.([string]$port.target) }
    $plan.HealthPath = Read-QuickDeployValue 'HTTP health path on the published port' $health
    $version = Read-QuickDeployValue 'HTTP version path (Enter to omit if unset, - to omit a saved probe)' $Defaults.VersionPath
    if ($version -and $version -ne '-') {
        $plan.VersionPath = $version
        $plan.ExpectedVersion = Read-QuickDeployValue 'Expected version response body' $Defaults.ExpectedVersion
    }
    $true
}

function Read-QuickDeployPlan {
    param([System.Collections.IDictionary]$Defaults, [switch]$EditBuildSettings, [ref]$ResolvedCompose)

    $path = Select-QuickDeploySource $Defaults.ComposeFile
    if (-not $path) { return }
    Write-Host "Using $path as the only Compose file. Automatic overrides and .env loading are disabled."
    $project = $Defaults.Project
    if (-not $project) {
        $project = ([IO.DirectoryInfo]([IO.Path]::GetDirectoryName($path))).Name.ToLowerInvariant() -replace '[^a-z0-9_-]', ''
        $project = $project.TrimStart([char[]]'_-')
    }
    $project = Read-QuickDeployValue 'Stable Compose project name' $project
    if ($project -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,62}\z') { throw 'Supply a valid stable Compose project name.' }
    $model = Get-QuickDeployLocalModel @($path, $project)
    if ($model.Services.Count -le 1 -and -not $model.Image -and -not $model.Blockers) {
        $savedTag = if ($Defaults.ComposeFile -eq $path) { $Defaults.Image }
        $image = Read-QuickDeployValue 'Docker image tag to build for this release' $savedTag
        if (-not $image) { return }
        $model = Get-QuickDeployLocalModel @($path, $project, $image)
    }
    if ($model.Blockers) {
        $ports = ($model.Ports | ForEach-Object { "$($_.published) -> $($_.target)/tcp" }) -join ', '
        throw "Selected service $($model.Service), image $($model.Image), ports $ports. $($model.Blockers -join ' ')"
    }
    $plan = @{ ComposeFile = $path; Project = $project; Service = $model.Service; Image = $model.Image }
    $plan.TargetDirectory = Read-QuickDeployValue 'Canonical absolute Ubuntu deployment directory' $Defaults.TargetDirectory
    if ($model.Services.Count -gt 1) {
        $saved = @()
        if ($Defaults.ServiceProbes) { $saved = (ConvertFrom-Json $Defaults.ServiceProbes) }
        $probes = @(foreach ($item in $model.Services) {
            $values = @{ Service = $item.Service; Image = $item.Image }
            $prior = $saved | Where-Object Service -ceq $item.Service
            if (-not $prior -and $Defaults.Service -ceq $item.Service) { $prior = $Defaults }
            if ($item.Ports.Count -and -not (Read-QuickDeployProbe $item $prior $values)) { return }
            [pscustomobject]$values
        })
        if ($probes.Count -ne $model.Services.Count) { return }
        $plan.ServiceProbes = ConvertTo-Json -InputObject $probes -Compress
        $plan.Service = $probes[0].Service
        $plan.Image = $probes[0].Image
        $plan.HealthPath = if ($probes[0].HealthPath) { $probes[0].HealthPath } else { '/' }
        if ($ResolvedCompose) { $ResolvedCompose.Value = $model }
        return $plan
    }
    if (-not (Read-QuickDeployProbe $model $Defaults $plan)) { return }
    $settings = @{}
    if ($model.Build.BuildContext) {
        foreach ($prop in $model.Build.PSObject.Properties) { $settings[$prop.Name] = $prop.Value }
        $settings = Resolve-QuickDeployBuildSettings $settings
        if ($Defaults.BuildContext -and $Defaults.ComposeFile -eq $path -and
            ($Defaults.BuildContext -ne $settings.BuildContext -or $Defaults.Dockerfile -cne $settings.Dockerfile -or
             [string]$Defaults.BuildArgs -cne [string]$settings.BuildArgs)) {
            Write-Host "Compose build: $($settings.BuildContext), $($settings.Dockerfile), $($settings.BuildArgs)"
            Write-Host "Saved build: $($Defaults.BuildContext), $($Defaults.Dockerfile), $($Defaults.BuildArgs)"
            $choice = Read-Host 'Use Compose build settings [Enter], saved build settings [s], or cancel [0]'
            if ($choice -eq 's') { $settings = Resolve-QuickDeployBuildSettings $Defaults }
            elseif ($choice) { return }
        }
    } elseif ($Defaults.BuildContext) {
        foreach ($key in 'BuildContext','Dockerfile','BuildArgs') {
            if ($Defaults[$key]) { $settings[$key] = $Defaults[$key] }
        }
    }
    if ($EditBuildSettings -or ($Defaults.BuildContext -and -not $model.Build.BuildContext)) {
        $settings = Read-QuickDeployBuildSettings $settings
    }
    if ($settings) {
        $build = Resolve-QuickDeployBuildSettings $settings
        foreach ($key in $build.Keys) { $plan[$key] = $build[$key] }
    }
    if ($ResolvedCompose) { $ResolvedCompose.Value = $model }
    $plan
}

function Read-QuickDeployBuildSettings {
    param([System.Collections.IDictionary]$Defaults)

    $contextPrompt = 'Local Windows build context (Enter to omit or cancel)'
    if ($Defaults.BuildContext) { $contextPrompt = "Local Windows build context [$($Defaults.BuildContext)] (Enter to keep, - to omit)" }
    $context = Read-Host $contextPrompt
    if ($context -eq '-' -or (-not $context -and -not $Defaults.BuildContext)) { return }
    if (-not $context) { $context = $Defaults.BuildContext }
    $file = if ($Defaults.Dockerfile) { $Defaults.Dockerfile } else { 'Dockerfile' }
    $replacement = Read-Host "Relative Dockerfile [$file] (Enter to keep)"
    if ($replacement) { $file = $replacement }
    $settings = @{ BuildContext = $context; Dockerfile = $file }
    $argsPrompt = 'Non-secret NAME=value build arguments separated by spaces (Enter for none)'
    if ($Defaults.BuildArgs) { $argsPrompt = "Non-secret build arguments [$($Defaults.BuildArgs)] (Enter to keep, - to omit)" }
    $arguments = Read-Host $argsPrompt
    if (-not $arguments) { $arguments = $Defaults.BuildArgs }
    if ($arguments -and $arguments -ne '-') { $settings.BuildArgs = $arguments }
    $settings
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
                $resolved = $null
                $plan = Read-QuickDeployPlan $profile.Plan -ResolvedCompose ([ref]$resolved)
                if ($plan) { Show-QuickDeployAction $alias $plan $store $profile -ResolvedCompose $resolved }
            }
            elseif ($choice -eq 2) {
                $sshProfile = Select-SSHProfile
                if ($sshProfile) {
                    $resolved = $null
                    $plan = Read-QuickDeployPlan -ResolvedCompose ([ref]$resolved)
                    if ($plan) { Show-QuickDeployAction $sshProfile.Alias $plan -ResolvedCompose $resolved }
                }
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
                    $plan = Read-QuickDeployPlan $profile.Plan -EditBuildSettings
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
    param([string]$HostAlias, [hashtable]$Plan, $Store, $Profile, $ResolvedCompose)

    $result = Invoke-QuickDeploy -HostAlias $HostAlias -Plan $plan -ResolvedCompose $ResolvedCompose -InteractiveAuthentication -PresentPreflight {
        param($preflight)
        Show-DeploymentPreflight $preflight
    } -ApproveDockerSudo {
        param($target)
        Write-Host "Docker access as the SSH account is restricted on $target. Ubuntu will prompt here if it needs your sudo password. Quick Deploy will ask separately before making deployment changes."
        $choice = Read-Host 'Retry Docker operations with sudo? [y/N]'
        if ($choice -match '\A(?:y|yes)\z') { $true }
        elseif ($choice -match '\A(?:n|no)\z') { $false }
    } -ReadBuildSettings {
        param($image, [scriptblock]$readTerminalInputs)
        Write-Host "The requested image '$image' is absent from the verified Docker daemon."
        if (-not $readTerminalInputs) { Read-QuickDeployBuildSettings; return }
        $inputs = & $readTerminalInputs
        if ($inputs.Status -ceq 'OperatorCancelled') { return }
        if ($inputs.Status -cne 'OK') { throw (Get-QuickDeployReason $inputs.Status) }
        @{ BuildContext = $inputs.BuildContext; Dockerfile = $inputs.Dockerfile; BuildArgs = $inputs.BuildArgs }
    } -ConfirmDeployment {
        param($preview, [scriptblock]$readTerminalConfirmation)
        $preview | Select-Object -Property * -ExcludeProperty Services | Format-List | Out-Host
        if ($preview.Services) { $preview.Services | Format-List | Out-Host }
        if ($readTerminalConfirmation) { & $readTerminalConfirmation }
        else { Read-DeploymentChoice 'Approve the displayed Quick Deploy and its remote writes?' }
    }
    $result | Select-Object -Property * -ExcludeProperty Preflight, Health, Version, Observation, Services | Format-List | Out-Host
    foreach ($name in @('Health', 'Version', 'Observation','Services')) {
        if ($result.$name) {
            Write-Host $name
            $result.$name | Format-List | Out-Host
        }
    }
    if ($result.Success -and $result.DeploymentOutcome -eq 'VERIFIED') {
        $savedInputs = $Plan.Clone()
        if ($result.BuildSettings) {
            $savedInputs.Remove('BuildArgs')
            foreach ($key in $result.BuildSettings.Keys) { $savedInputs[$key] = $result.BuildSettings[$key] }
        }
        Save-QuickDeployProfile $HostAlias $savedInputs $Store $Profile
    }
}
