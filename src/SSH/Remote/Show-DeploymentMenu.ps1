function Read-DeploymentList {
    param([string]$Prompt)
    do {
        $entry = Read-Host "$Prompt (Enter to finish)"
        if ($entry) { $entry }
    } while ($entry)
}

function Read-DeploymentChoice {
    param([string]$Prompt, [switch]$DefaultNo, [int]$Width = $Host.UI.RawUI.WindowSize.Width)
    $hint = if ($DefaultNo) { '[y/N]' } else { '[y/n]' }
    if ($Width -lt 25) { $Width = 80 }
    $inputPrompt = "$Prompt $hint"
    if ($inputPrompt.Length + 2 -ge $Width) {
        Write-DevOpsText $Prompt -Width $Width
        $inputPrompt = "Approve $hint"
    }
    switch -Regex (Read-Host $inputPrompt) {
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

function Write-DeploymentField {
    param([string]$Label, $Value, [int]$Width = $Host.UI.RawUI.WindowSize.Width, [switch]$Nested, [switch]$Literal)

    $prefix = "${Label}: "
    if ($Nested) { $prefix = '  ' + $prefix }
    $text = [string]$Value
    $keepValue = $Literal -or $text -notmatch '\s' -or $text -match '^(?:/|\\|[A-Za-z]:[\\/])'
    Write-DevOpsText $text -Prefix $prefix -Literal:$keepValue -Width $Width
}

function Write-DeploymentFields {
    param([System.Collections.IDictionary]$Fields, [switch]$Nested)

    foreach ($entry in $Fields.GetEnumerator()) {
        Write-DeploymentField $entry.Key $entry.Value -Nested:$Nested
    }
}

function Show-DeploymentIdentity {
    param($Server, $Project, $Directory, $Release, $Result)

    Write-DeploymentFields ([ordered]@{
        'Server' = $Server
        'Project' = $Project
        'Deployment directory' = $Directory
        'Release' = $Release
        'Result' = $Result
    })
}

function Show-DeploymentOutcomes {
    param($Publication, $Completion, $Verification)

    Write-DeploymentFields ([ordered]@{
        'Compose publication' = $Publication
        'Compose completion' = $Completion
        'Workload verification' = $Verification
    })
}

function Show-DeploymentServices {
    param($Services, [switch]$Review, [switch]$Verified, [string]$Title = 'Services')

    if (-not $Services) { return }
    Show-DevOpsHeader $Title -Section
    foreach ($service in $Services) {
        if (-not $service) { continue }
        Write-DeploymentFields ([ordered]@{
            'Service' = $service.Service
            'Docker health' = $service.DockerHealth
            'Image reference' = $service.Image
        }) -Nested
        if ($Review) { Write-DeploymentField 'Reviewed image ID' $service.IntendedImageId -Nested }
        elseif ($Verified -or $service.Status -ceq 'PASS') { Write-DeploymentField 'Verified image ID' $service.ImageId -Nested }
        else { Write-DeploymentField 'Observed image ID' $service.ImageId -Nested }
        Write-DeploymentFields ([ordered]@{
            'HTTP health' = $service.Health.Status
            'Health HTTP status' = $service.Health.HttpStatus
            'HTTP version' = $service.Version.Status
            'Version HTTP status' = $service.Version.HttpStatus
            'State' = $service.State
            'Check result' = $service.Status
            'Reason' = $service.Reason
            'Container' = $service.Container
        }) -Nested
        if ($Review) {
            Write-DeploymentFields ([ordered]@{
                'Current image' = $service.CurrentImage
                'Current image ID' = $service.CurrentImageId
                'Current container' = $service.CurrentContainer
                'Container name' = $service.ContainerName
                'Shared memory bytes' = $service.SharedMemoryBytes
                'Image preparation' = $service.Action
                'Build context' = $service.BuildContext
                'Dockerfile' = $service.Dockerfile
                'Build arguments' = $service.BuildArgs
                'Build archive SHA256' = $service.BuildArchiveSHA256
                'Change' = $service.Change
                'Published ports' = $service.Bindings
                'Probe port' = $service.ProbePort
                'Health check' = $service.Health
                'Version path' = $service.Version
                'Version SHA256' = $service.VersionResponseSHA256
            }) -Nested
        }
    }
}

function Show-DeploymentStorage {
    param($Storage)

    if (-not $Storage) { return }
    Show-DevOpsHeader 'Storage' -Section
    foreach ($mount in $Storage) {
        if (-not $mount) { continue }
        Write-DeploymentFields ([ordered]@{
            'Storage for service' = $mount.Service
            'Mount type' = $mount.Type
            'Source' = $mount.Source
            'Container path' = $mount.Target
            'Destination' = $mount.Destination
            'Read only' = $mount.ReadOnly
            'Action' = $mount.Action
        }) -Nested
    }
}

function Show-DeploymentPreflight {
    param($Report, $Project, $Directory, [switch]$Section)

    Show-DevOpsHeader 'Deployment Preflight' -Section:$Section
    Show-DeploymentIdentity $Report.HostAlias $Project $Directory -Result $Report.Status
    if ($Report.CheckedAtUtc) { Write-DeploymentField 'Checked at (UTC)' ($Report.CheckedAtUtc.ToString('o')) }
    Write-DeploymentFields ([ordered]@{
        'Mode' = $Report.Summary.Mode
        'Deployment type' = $Report.Summary.Deployment
        'Free bytes required' = $Report.Summary.MinimumFreeBytes
        'Free inodes required' = $Report.Summary.MinimumFreeInodes
    })
    if ($Report.Checks) { Show-DevOpsHeader 'Readiness checks' -Section }
    foreach ($check in $Report.Checks) {
        $nextStep = $check.NextStep
        if ($check.Effect -eq 'Blocker' -and -not $nextStep) {
            $nextStep = 'Resolve this required check on the selected server, then rerun preflight.'
        }
        Write-DeploymentFields ([ordered]@{
            'Check' = '{0} [{1}]' -f $check.Check, $check.Status
            'Reason' = $check.Reason
            'Scope' = $check.Evidence.Observations.Scope
            'Next step' = $nextStep
        }) -Nested
    }
}

function Show-DeploymentMenu {
    while ($true) {
        $choice = Show-Menu -Title 'Deployment Management' -Items @(
            'Quick Pre-Deployment Check', 'Validate Deployment Configuration', 'Quick Deploy', 'Manage Deployment Profiles',
            'Rollback Deployment'
        )
        if ($choice -eq 0) { return }
        if ($choice -eq 3) { Show-QuickDeployMenu; continue }
        if ($choice -eq 4) { Show-DeploymentProfileMenu; continue }
        if ($choice -eq 5) { Invoke-DevOpsAction { Show-DeploymentRollback } -NoHeader; continue }
        if ($choice -notin @(1, 2)) { continue }
        Invoke-DevOpsAction {
            if ($choice -eq 1) {
                $profile = Select-SSHProfile
                if (-not $profile) { return }
                $plan = Read-DeploymentPlan
                Write-DevOpsMessage 'Checking deployment readiness' -Progress
                Show-DeploymentPreflight (Invoke-DeploymentPreflight -HostAlias $profile.Alias -Plan $plan -InteractiveAuthentication) -Directory $plan.TargetDirectory -Section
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
        } -NoHeader
    }
}

function Select-DeploymentRollbackRelease {
    param($History)

    $releases = @($History.Releases | Where-Object { $_ })
    $releaseIds = @($releases.ReleaseId)
    $items = @($releases | ForEach-Object {
        $availability = if ($_.Available) { 'Available' } else { "Unavailable ($($_.Reason))" }
        if ($_.Active) { $availability = "Active / $availability" }
        $time = if ($_.DeployedAt) { $_.DeployedAt } else { 'Time unknown' }
        $shortId = Get-DeploymentIdPrefix $_.ReleaseId $releaseIds
        "$availability  [$shortId]  $time  $($_.Label)"
    })
    $action = if ($History.CanVerify) { 'Verify Current Deployment' }
    if (-not $items.Count -and -not $action) {
        Write-DeploymentField 'Result' 'No verified releases are available for this project.'
        return
    }
    $initialChoice = 1
    while ($true) {
        $choice = Show-Menu -Title 'SELECT ROLLBACK RELEASE' -Items $items -InitialChoice $initialChoice -ActionLabel $action
        if ($choice -eq 0) { return }
        if ($action -and $choice -eq $releases.Count + 1) { return 'verify' }
        $entry = $releases[$choice - 1]
        if ($entry.Available -eq $true) { return $entry.ReleaseId }
        Show-DevOpsHeader 'Release unavailable'
        Write-DeploymentField 'Release' $entry.ReleaseId
        Write-DeploymentField 'Images' $entry.Label
        Write-DeploymentField 'Reason' (Get-QuickDeployReason $entry.Reason)
        Write-DeploymentField 'Diagnostic code' $entry.Reason
        $null = Read-Host 'Press Enter to return to release history'
        $initialChoice = $choice
    }
}

function Get-RollbackImageTag {
    param([string]$Reference)

    $repository = ($Reference -split '@', 2)[0]
    if ($repository -cmatch ':([A-Za-z0-9_][A-Za-z0-9_.-]*)$') { $Matches[1] }
}

function Show-DeploymentRollbackReview {
    param($Plan, $Target)

    $arrow = [char]0x2192
    $currentRelease = if ($Target.ShortCurrentRelease) { $Target.ShortCurrentRelease } else { 'Unknown' }
    Show-DevOpsHeader 'Rollback review'
    Show-DeploymentIdentity $Target.Server $Target.Project -Release "$currentRelease $arrow $($Target.ShortRelease)"
    Write-DeploymentField 'Backup to restore' $Target.ShortBackup
    if ($Plan.PreviousCompletionUnconfirmed) {
        Write-DeploymentField 'Warning' 'The previous Compose run is unconfirmed. This rollback replaces its pending marker and keeps its recovery files.'
    }
    if ($Plan.Services) {
        Show-DevOpsHeader 'Services' -Section
        $digests = @(foreach ($service in $Plan.Services) {
            $Plan.CurrentImages.$service -replace '^sha256:', ''
            $Plan.Images.$service -replace '^sha256:', ''
        })
        foreach ($service in $Plan.Services) {
            $before = Get-RollbackImageTag $Plan.CurrentImageReferences.$service
            $after = Get-RollbackImageTag $Plan.SelectedImageReferences.$service
            if (-not $before -or -not $after -or $before -ceq $after) {
                $currentId = Get-DeploymentIdPrefix ($Plan.CurrentImages.$service -replace '^sha256:', '') $digests
                $selectedId = Get-DeploymentIdPrefix ($Plan.Images.$service -replace '^sha256:', '') $digests
                if ($currentId) { $before = $currentId }
                if ($selectedId) { $after = $selectedId }
            }
            if (-not $before) { $before = 'Unknown' }
            if (-not $after) { $after = 'Unknown' }
            Write-DeploymentField $service "$before $arrow $after" -Nested
        }
    }
    Write-DevOpsHostLine ''
    Write-DevOpsText 'Enter d for full review details.'
}

function Show-DeploymentRollbackDetails {
    param($Plan, $Target)

    Show-DevOpsHeader 'Rollback details' -Section
    Show-DeploymentIdentity $Target.Server $Target.Project $Target.Directory $Target.ReleaseId
    Write-DeploymentFields ([ordered]@{
        'Selected deployment (UTC)' = $Plan.DeployedAt
        'Current release' = $Plan.CurrentReleaseId
        'Current deployment (UTC)' = $Plan.CurrentDeployedAt
        'Backup to restore' = $Target.BackupId
        'Backup to create' = $Plan.BackupId
        'Bind inputs to restore' = $Plan.RestoreBinds -join ', '
        'Volumes to preserve' = $Plan.PreserveVolumes -join ', '
    })
    if ($Plan.Services) { Show-DevOpsHeader 'Service details' -Section }
    foreach ($service in $Plan.Services) {
        Write-DeploymentFields ([ordered]@{
            'Service' = $service
            'Current image' = $Plan.CurrentImageReferences.$service
            'Current image ID' = $Plan.CurrentImages.$service
            'Selected image' = $Plan.SelectedImageReferences.$service
            'Selected image ID' = $Plan.Images.$service
        }) -Nested
    }
    Write-DevOpsHostLine ''
}

function Show-DeploymentRollback {
    $profile = Select-SSHProfile
    if (-not $profile) { return }
    $options = @{
        HostAlias = $profile.Alias
        ApproveDockerSudo = { param($alias) Read-DeploymentChoice "Retry Docker access with sudo on ${alias}?" }
    }
    Show-DevOpsHeader 'Rollback Deployment'
    Write-DeploymentField 'Server' $profile.Alias
    Write-DevOpsMessage 'Finding managed projects' -Progress
    $discovery = Invoke-QuickDeployHistory @options
    if ($discovery.Status -cne 'OK') {
        Write-DeploymentField 'Result' 'Could not list deployment projects'
        Write-DeploymentField 'Reason' (Get-QuickDeployReason $discovery.Status)
        Write-DeploymentField 'Diagnostic code' $discovery.Status
        Write-DeploymentField 'Next step' 'Check the server or SSH profile, then reopen Rollback Deployment.'
        return
    }
    $projects = @($discovery.Projects | Where-Object { $_ })
    if (-not $projects.Count) {
        Write-DeploymentField 'Result' 'No managed Compose projects found'
        Write-DeploymentField 'Next step' 'Choose the server that hosts the deployment.'
        return
    }
    $choice = Show-Menu -Title 'SELECT MANAGED COMPOSE PROJECT' -Items @(
        $projects | ForEach-Object { "$($_.Project) ($($_.Directory))" })
    if ($choice -eq 0) { return }
    $project = $projects[$choice - 1]
    $selection = @{ ReleaseId = $null; Label = $null; Reviewed = $false }
    $result = Invoke-QuickDeployHistory @options -Project $project -ShowProgress -ShowRollbackDetails {
        param($plan, $target)
        Show-DeploymentRollbackDetails $plan $target
    } -SelectRelease {
        param($history)
        $releaseId = Select-DeploymentRollbackRelease $history
        if ($releaseId -and $releaseId -cne 'verify') {
            $selection.ReleaseId = $releaseId
            $selection.Label = ($history.Releases | Where-Object ReleaseId -CEQ $releaseId).Label
        }
        $releaseId
    } -ConfirmRollback {
        param($plan, $terminal, $target)
        $selection.Reviewed = $true
        Show-DeploymentRollbackReview $plan $target
        if ($terminal) { return $true }
        do {
            $answer = Read-Host "Apply rollback to $($target.ShortRelease)? [y/N]"
            if ($answer -eq 'd') { Show-DeploymentRollbackDetails $plan $target }
        } while ($answer -eq 'd')
        $answer -match '\A(?:y|yes)\z'
    }
    if ($result.Status -ceq 'VerifyPending') {
        Show-QuickDeployPendingRecovery -Alias $profile.Alias -Project $project.Project -Directory $project.Directory -VerifyOnly
        return
    }

    $stoppedBeforeRestore = $result.Published -eq $false -or $result.RollbackStage -in 'Review','Confirmation'
    $outcome = if ($result.Status -ceq 'OK') { 'Rollback verified' }
        elseif ($result.Status -ceq 'OperatorCancelled' -and $result.Published -ne $true) { 'Rollback canceled' }
        elseif ($stoppedBeforeRestore) { 'Rollback stopped before restoring the release' }
        elseif ($result.Status -ceq 'ComposeUpFailed') { 'Rollback failed during Compose' }
        elseif ($result.Status -in 'HttpHealthFailed','DockerHealthFailed') { 'Rollback health verification failed' }
        else { 'Rollback outcome unknown' }
    Show-DevOpsHeader 'Rollback Result' -Section:$selection.Reviewed
    Show-DeploymentIdentity $profile.Alias $project.Project $project.Directory $selection.ReleaseId $outcome
    if ($result.Status -ceq 'OK') {
        Write-DeploymentField 'Backup ID' $result.BackupId
        Show-DeploymentStagingCleanup $result.StageCleanup $result.StagingPath
        Show-DeploymentServices $result.Runtime -Verified
    } elseif ($outcome -ne 'Rollback canceled') {
        $reason = if ($result.Status -in 'TransportUnverified','SshFailed','SudoSessionLost','InvalidRemoteOutput') {
            if ($result.RollbackStage) { "The CLI could not confirm the $($result.RollbackStage.ToLowerInvariant()) reply from the server." }
            else { 'The CLI could not confirm the rollback reply from the server.' }
        } else { Get-QuickDeployReason $result.Status }
        Write-DeploymentField 'Release images' $selection.Label -Literal
        switch ($outcome) {
            'Rollback outcome unknown' { Show-DeploymentOutcomes 'Unknown' 'Unknown' 'Unknown' }
            'Rollback failed during Compose' { Show-DeploymentOutcomes 'Confirmed' 'Failed' 'Not completed' }
            'Rollback health verification failed' { Show-DeploymentOutcomes 'Confirmed' 'Completed' 'Failed' }
        }
        Write-DeploymentField 'Reason' $reason
        Write-DeploymentField 'Affected inputs' ($result.Changed -join ', ')
        Write-DeploymentField 'Diagnostic code' $result.Status
        if ($stoppedBeforeRestore) {
            Write-DeploymentField 'Next step' 'Resolve the reported error, then reopen Rollback Deployment to review the release.'
        } else {
            Write-DeploymentField 'Next step' 'Inspect the active release in Rollback Deployment or Recover Pending Deployment before retrying.'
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
    Write-DeploymentField 'Service' $plan.Service
    Write-DeploymentField 'Image reference' $plan.Image
    Write-DeploymentField 'Probe port' "$($port.published) -> $($port.target)/tcp"
    $health = $Defaults.HealthPath
    if (-not $health) { $health = $model.Health.([string]$port.target) }
    $prompt = 'HTTP health path on the published port'
    if ($model.DockerHealth) { $prompt += ' (- to use the Docker health check)' }
    $plan.HealthPath = Read-QuickDeployValue $prompt $health
    if ($plan.HealthPath -ceq '-') {
        if (-not $model.DockerHealth) { throw 'The service needs a configured Docker health check to omit HTTP verification.' }
        return $true
    }
    $version = Read-QuickDeployValue 'HTTP version path (Enter to omit if unset, - to omit a saved probe)' $Defaults.VersionPath
    if ($version -and $version -ne '-') {
        $plan.VersionPath = $version
        $plan.ExpectedVersion = Read-QuickDeployValue 'Expected version response body' $Defaults.ExpectedVersion
    }
    $true
}

function Read-QuickDeployPlan {
    param([System.Collections.IDictionary]$Defaults, [switch]$EditBuildSettings, [ref]$ResolvedCompose, [switch]$FixedTarget)

    $path = Select-QuickDeploySource $Defaults.ComposeFile
    if (-not $path) { return }
    Write-DeploymentField 'Compose file' $path
    Write-DevOpsText 'A project .env file supplies interpolation when present. Overrides are disabled.'
    $project = $Defaults.Project
    if (-not $project) {
        $project = ([IO.DirectoryInfo]([IO.Path]::GetDirectoryName($path))).Name.ToLowerInvariant() -replace '[^a-z0-9_-]', ''
        $project = $project.TrimStart([char[]]'_-')
    }
    if (-not $FixedTarget) { $project = Read-QuickDeployValue 'Stable Compose project name' $project }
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
    $plan.TargetDirectory = if ($FixedTarget) { $Defaults.TargetDirectory }
        else { Read-QuickDeployValue 'Canonical absolute Ubuntu deployment directory' $Defaults.TargetDirectory }
    if (-not ($EditBuildSettings -or $FixedTarget)) {
        $recovery = Read-Host 'Update recovery [Enter for automatic rollback, m for manual]'
        $recovery = "$recovery".Trim()
        if ($recovery -eq 'm') { $plan.ManualRecovery = $true }
        elseif ($recovery) { throw 'Enter m for manual recovery or press Enter to require automatic rollback for updates.' }
    }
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
            Write-DeploymentField 'Compose build context' $settings.BuildContext
            Write-DeploymentField 'Dockerfile' $settings.Dockerfile
            Write-DeploymentField 'Build arguments' $settings.BuildArgs
            Write-DeploymentField 'Saved build context' $Defaults.BuildContext
            Write-DeploymentField 'Saved Dockerfile' $Defaults.Dockerfile
            Write-DeploymentField 'Saved build arguments' $Defaults.BuildArgs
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
        if ($available) { Write-DeploymentField 'Saved server' $Profile.HostAlias }
        if ((Read-DeploymentChoice 'Choose a different SSH host alias?') -ne $true) { return $Profile.HostAlias }
        return (Select-SSHProfile).Alias
    }
    (Select-SSHProfile -Title "$message - select a replacement").Alias
}

function Show-QuickDeployMenu {
    while ($true) {
        $choice = Show-Menu -Title 'Quick Deploy' -Items @('Use Saved Profile', 'Enter Deployment Details', 'Recover Pending Deployment')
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
            elseif ($choice -eq 3) { Show-QuickDeployPendingRecovery }
        } -NoHeader
    }
}

function Show-QuickDeployPendingRecovery {
    param([string]$Alias, [string]$Project, [string]$Directory, [switch]$VerifyOnly)

    $store = $null
    $storeChecked = $false
    if (-not $Alias) {
        $storeChecked = $true
        try { $store = Read-DeploymentProfileStore }
        catch { Write-DevOpsMessage $_.Exception.Message -Level WARN }
        $profile = $null
        $profiles = @($store.Profiles | Sort-Object -CaseSensitive -Unique -Property { $_.Plan.Project },
            { $_.HostAlias.ToLowerInvariant() }, { $_.Plan.TargetDirectory })
        if ($profiles.Count) {
            $items = @($profiles | ForEach-Object { "$($_.Plan.Project) ($($_.HostAlias) / $($_.Plan.TargetDirectory))" })
            $choice = Show-Menu -Title 'SELECT RECOVERY PROJECT' -Items ($items + 'Enter Deployment Details')
            if ($choice -eq 0) { return }
            if ($choice -le $profiles.Count) { $profile = $profiles[$choice - 1] }
        }
        if ($profile) {
            $Alias = $profile.HostAlias
            $Project = $profile.Plan.Project
            $Directory = $profile.Plan.TargetDirectory
            if (-not (Get-SSHConfig | Where-Object Alias -eq $Alias)) {
                Write-DevOpsMessage "The saved SSH alias '$Alias' is unavailable. Select Enter Deployment Details to specify the target." -Level WARN
                return
            }
        } else {
            $Alias = (Select-SSHProfile).Alias
            if (-not $Alias) { return }
            $Project = Read-QuickDeployValue 'Stable Compose project name'
            $Directory = Read-QuickDeployValue 'Canonical absolute Ubuntu deployment directory'
        }
    }
    if (-not $Project -or -not $Directory) { return }
    $heading = if ($VerifyOnly) { 'Verify Running Release' } else { 'Recover Pending Deployment' }
    Show-DevOpsHeader $heading
    Show-DeploymentIdentity $Alias $Project $Directory
    $backup = if (-not $VerifyOnly) { Read-Host 'Previous Quick Deploy backup ID (Enter to look it up automatically)' }
    $verification = @{ Blocked = $false }
    Show-DevOpsHeader 'Progress' -Section
    Write-DevOpsMessage 'Inspecting the pending deployment' -Progress
    $result = Invoke-QuickDeployPendingRecovery $Alias $Project $Directory $backup -ShowProgress -ApproveDockerSudo {
        param($alias)
        Read-DeploymentChoice "Retry Docker inspection and recovery with sudo on $alias?"
    } -ConfirmRecovery {
        param($review, $terminal)
        if ($VerifyOnly -and $review.Disposition -cne 'UNLOCK') {
            $verification.Blocked = $true
            return $false
        }
        Show-DevOpsHeader 'Pending Deployment Review' -Section
        Show-DeploymentIdentity $Alias $Project $Directory $review.Release
        Write-DeploymentFields ([ordered]@{
            'Backup ID' = $review.BackupId
            'Active Compose SHA256' = $review.ComposeSHA256
            'Affected services' = $review.AffectedServices -join ', '
            'Bind inputs to restore' = $review.RestoreBinds -join ', '
        })
        if ($review.Disposition -ceq 'RESTORE') {
            foreach ($service in $review.AffectedServices) {
                Write-DeploymentField 'Service to restore' $service
                Write-DeploymentField 'Reviewed image ID' $review.RestoreImages.$service
            }
            Write-DeploymentField 'Action' 'Restore the reviewed Compose archive and bind inputs, recreate the listed services, and verify the previous release.'
            $operation = 'Restore'
        } else {
            Write-DeploymentField 'Action' 'The running release passed verification. Approval records the release and clears the pending marker.'
            $operation = 'ClearPending'
        }
        Show-DeploymentServices $review.Services
        Write-Host ''
        if ($terminal) { $true }
        else { Read-DeploymentChoice (Get-QuickDeployApprovalPrompt $operation $Alias $Project) -DefaultNo }
    }
    $title = if ($VerifyOnly) { 'Release Verification Result' } else { 'Pending Deployment Result' }
    Show-DevOpsHeader $title -Section
    if ($verification.Blocked) {
        Show-DeploymentIdentity $Alias $Project $Directory -Result 'Running release verification incomplete'
        Write-DeploymentField 'Next step' 'Return to Rollback Deployment to select an eligible release, or use Quick Deploy to review a corrected release.'
    } elseif ($result.Status -cne 'OK') {
        if ($result.Status -ceq 'OperatorCancelled' -and $result.Published -ne $true) {
            $status = if ($VerifyOnly) { 'Verification canceled' } else { 'Recovery canceled' }
            Show-DeploymentIdentity $Alias $Project $Directory -Result $status
        } else {
            $status = if ($VerifyOnly) { 'Verification outcome unknown' } else { 'Recovery outcome unknown' }
            Show-DeploymentIdentity $Alias $Project $Directory -Result $status
            Write-DeploymentField 'Reason' (Get-QuickDeployReason $result.Status)
            Write-DeploymentField 'Diagnostic code' $result.Status
            Write-DeploymentField 'Next step' 'Open Recover Pending Deployment again to inspect the current state before retrying.'
        }
    } elseif ($result.Disposition -ceq 'VERIFIED') {
        $status = if ($VerifyOnly) { 'Running release verified. Pending marker cleared.' }
            else { 'Recovery verified. Pending marker cleared.' }
        Show-DeploymentIdentity $Alias $Project $Directory $result.Release $status
        Show-DeploymentStagingCleanup $result.StageCleanup $result.StagingPath
    } elseif ($result.Disposition -ceq 'NONE') {
        Show-DeploymentIdentity $Alias $Project $Directory -Result 'No pending deployment marker found'
    } else {
        Show-DeploymentIdentity $Alias $Project $Directory $result.Release 'Pending marker still present'
        Write-DeploymentFields ([ordered]@{
            'Backup ID' = $result.BackupId
            'Active Compose SHA256' = $result.ComposeSHA256
            'Reason' = Get-QuickDeployReason $result.Reason
            'Diagnostic code' = $result.Reason
        })
        Show-DeploymentServices $result.Services
        if (-not $VerifyOnly -and $result.Reason -in 'RecoveryEvidenceUnavailable','PreviousChecksUnavailable','PreviousComposeUnverified') {
            if (-not $storeChecked) {
                try { $store = Read-DeploymentProfileStore }
                catch { Write-DevOpsMessage $_.Exception.Message -Level WARN }
            }
            Show-QuickDeployRecoveryReference $Alias $Project $Directory $store
        } else {
            Write-DeploymentField 'Next step' 'Review the observed state and the retained backup before retrying.'
        }
    }
}

function Show-QuickDeployRecoveryReference {
    param([string]$Alias, [string]$Project, [string]$Directory, $Store)

    $references = @($Store.Profiles | Where-Object {
        $_.HostAlias -eq $Alias -and $_.Plan.Project -ceq $Project -and $_.Plan.TargetDirectory -ceq $Directory -and
            (Test-Path -LiteralPath $_.Plan.ComposeFile -PathType Leaf)
    })
    if ($references.Count -eq 1) {
        $selected = $references[0]
        $reference = @{}
        foreach ($key in $selected.Plan.Keys) { $reference[$key] = $selected.Plan[$key] }
        Write-DeploymentField 'Verification profile' $selected.Name
        Show-QuickDeployAction -HostAlias $Alias -Plan $reference -VerifyPendingRelease
        return
    }
    $choice = Show-Menu -Title 'RECOVERY EVIDENCE UNAVAILABLE' -Items @('Verify Known-Good Release')
    if ($choice -eq 1) {
        Write-DevOpsText "Select the known-good Compose file and health checks for $Project on $Alias."
        $resolved = $null
        $reference = Read-QuickDeployPlan @{ Project = $Project; TargetDirectory = $Directory } -FixedTarget -ResolvedCompose ([ref]$resolved)
        if ($reference) {
            Show-QuickDeployAction -HostAlias $Alias -Plan $reference -ResolvedCompose $resolved -VerifyPendingRelease
        }
    }
}

function Save-QuickDeployProfile {
    param([string]$HostAlias, [hashtable]$Plan, $Store, $Profile)

    try {
        Write-Host ''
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
        Write-DevOpsMessage "Profile save failed. $($_.Exception.Message)" -Level WARN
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
                Show-DevOpsHeader 'Saved Deployment Profiles'
                foreach ($entry in ($store.Profiles | Sort-Object Name)) {
                    Write-DeploymentField 'Profile' $entry.Name
                    Show-DeploymentIdentity $entry.HostAlias $entry.Plan.Project $entry.Plan.TargetDirectory
                }
                return
            }
            $profile = Select-DeploymentProfile $store
            if (-not $profile) { return }
            switch ($choice) {
                2 {
                    Show-DevOpsHeader 'Deployment Profile'
                    Write-DeploymentField 'Profile' $profile.Name
                    Show-DeploymentIdentity $profile.HostAlias $profile.Plan.Project $profile.Plan.TargetDirectory
                    Write-DeploymentFields ([ordered]@{
                        'Compose file' = $profile.Plan.ComposeFile
                        'Build context' = $profile.Plan.BuildContext
                        'Dockerfile' = $profile.Plan.Dockerfile
                        'Build arguments' = $profile.Plan.BuildArgs
                        'Manual recovery' = $profile.Plan.ManualRecovery
                    })
                    if ($profile.Plan.ServiceProbes) {
                        Show-DeploymentServices (ConvertFrom-Json $profile.Plan.ServiceProbes)
                    } else {
                        Write-DeploymentField 'Service' $profile.Plan.Service
                        Write-DeploymentField 'Image reference' $profile.Plan.Image
                        Write-DeploymentField 'Probe port' $profile.Plan.ProbePort
                        Write-DeploymentField 'Health path' $profile.Plan.HealthPath
                        Write-DeploymentField 'Version path' $profile.Plan.VersionPath
                        Write-DeploymentField 'Expected version response' $profile.Plan.ExpectedVersion
                    }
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
        } -NoHeader
    }
}

function Show-DeploymentStagingCleanup {
    param($Status, $Path, [string]$Label = 'Staging cleanup')

    if ($Status -notin 'UNVERIFIED','UNCONFIRMED') { return }
    Write-DeploymentField $Label 'Unconfirmed. Check the staging location on the server for retained files.'
    Write-DeploymentField 'Staging path' $Path
}

function Show-QuickDeployReview {
    param($Preview, $Directory, [switch]$VerifyPendingRelease)

    $title = if ($VerifyPendingRelease) { 'Running Release Review' } else { 'Quick Deploy Review' }
    Show-DevOpsHeader $title -Section
    $status = if ($Preview.ApprovalBlocked) { 'Approval blocked' }
    Show-DeploymentIdentity $Preview.Target $Preview.Project $Directory $Preview.ReleaseId $status
    Write-DeploymentFields ([ordered]@{
        'Deployment type' = $Preview.Type
        'Local Compose file' = $Preview.ComposeFile
        'Environment file' = $Preview.EnvironmentFile
        'Active Compose file' = $Preview.Destination
        'Effective model SHA256' = $Preview.EffectiveModelHash
        'Active Compose SHA256' = $Preview.ActiveComposeSHA256
        'Effective service' = $Preview.EffectiveService
        'Published ports' = $Preview.PublishedPorts
        'Current image' = $Preview.PreviousVersion
        'Current image ID' = $Preview.PreviousImageId
        'Image preparation' = $Preview.ImageAction
        'Build context' = $Preview.BuildContext
        'Dockerfile' = $Preview.Dockerfile
        'Build arguments' = $Preview.BuildArgs
        'Staging file' = $Preview.Staging
        'Probe origin' = $Preview.ProbeOrigin
        'Health path' = $Preview.HealthPath
        'Version path' = $Preview.VersionPath
        'Docker mode' = $Preview.DockerMode
        'Ordinary Docker access' = $Preview.OrdinaryDockerAccess
        'Sudo Docker access' = $Preview.SudoDockerAccess
        'Backup plan' = $Preview.Backup
        'Rollback readiness' = $Preview.RollbackReadiness
        'Rollback services' = $Preview.RollbackServices
        'Prior Compose SHA256' = $Preview.PreviousComposeSHA256
        'Rollback policy' = $(if (-not $Preview.ApprovalBlocked) { $Preview.RollbackPolicy })
        'Action' = $Preview.Action
    })
    if ($Preview.Services) {
        Show-DeploymentServices $Preview.Services -Review:(-not $VerifyPendingRelease) -Verified:$VerifyPendingRelease
    } elseif ($Preview.Service) {
        Show-DeploymentServices ([pscustomobject]@{
            Service = $Preview.Service; Image = $Preview.IntendedVersion; IntendedImageId = $Preview.IntendedImageId
        }) -Review
    }
    Show-DeploymentStorage $Preview.Storage
}

function Show-QuickDeployResult {
    param($Report, $HostAlias, $Plan, [switch]$VerifyPendingRelease, [switch]$Section, [switch]$CanRecheck)

    $title = 'Quick Deploy Result'
    $status = switch ($Report.Status) {
        BLOCKED { 'Deployment blocked' }
        FAILED { 'Deployment failed' }
        CANCELLED { 'Deployment canceled' }
        UNVERIFIED { 'Deployment outcome unknown' }
        default { $Report.Status }
    }
    if ($VerifyPendingRelease) {
        $title = 'Release Verification Result'
        if ($Report.Success) {
            $status = if ($Report.PendingMarkerCleared) { 'Running release verified. Pending marker cleared.' }
                else { 'Running release verified and recorded as the rollback baseline.' }
        } elseif ($Report.Status -ceq 'CANCELLED') { $status = 'Verification canceled' }
        else { $status = 'Release verification incomplete' }
    } elseif ($Report.DeploymentOutcome -ceq 'VERIFIED') {
        $status = 'Deployment verified'
    }
    Show-DevOpsHeader $title -Section:$Section
    $releaseId = if ($Report.ReleaseId) { $Report.ReleaseId } else { $Report.AttemptedReleaseId }
    Show-DeploymentIdentity $HostAlias $Plan.Project $Plan.TargetDirectory $releaseId $status

    $reason = $Report.Reason
    if ($Report.Stage -ceq 'Backup') {
        switch -Wildcard ($reason) {
            'T23b did not confirm*' { $reason = 'Backup creation or integrity is unconfirmed. Check the backup ID in Backup Management.' }
            'Independent T23b verification*' { $reason = 'The backup was created, but its integrity check did not pass. Inspect it in Backup Management.' }
        }
    }
    $uncertainty = $Report.Uncertainty -replace 'Private staging cleanup is unconfirmed\.', ''
    $nextStep = $null
    if (-not $VerifyPendingRelease -and -not $Report.Success -and $Report.ComposeOutcome) {
        $publication = if ($Report.ComposePublished -eq $true) { 'Confirmed' }
            elseif ($Report.ComposePublished -eq $false) { 'Active Compose file unchanged by this attempt' }
            else { 'Unknown' }
        $completion = switch ($Report.ComposeOutcome) {
            COMPLETED { 'Completed' }
            FAILED { 'Failed' }
            UNVERIFIED { 'Unknown' }
            'NOT RUN' { 'Not run' }
        }
        $verification = if ($Report.DeploymentOutcome -ceq 'VERIFIED') { 'Passed' }
            elseif ($Report.ComposeOutcome -ceq 'COMPLETED' -and $Report.Status -ceq 'FAILED') { 'Failed' }
            elseif ($Report.ComposeOutcome -in 'UNVERIFIED','COMPLETED') { 'Unknown' }
            else { 'Not completed' }
        Show-DeploymentOutcomes $publication $completion $verification
        if ($Report.Stage -ceq 'Apply' -and $Report.OutcomeCode -in 'TransportUnverified','SshFailed','SudoSessionLost','InvalidRemoteOutput') {
            $reason = 'SSH returned no verified reply to the apply request.'
            $nextStep = 'Inspect the active release and backup before retrying.'
            $uncertainty = $null
        } elseif ($Report.OutcomeCode -ceq 'ComposeUpFailed') {
            $reason = 'Docker Compose returned an error.'
            $nextStep = 'Check the affected services and any rollback result before retrying.'
            $uncertainty = $null
        } elseif ($Report.OutcomeCode -ceq 'ComposeUnconfirmed') {
            $reason = 'The server did not confirm completion of Docker Compose.'
            $nextStep = 'Inspect the active release and backup before retrying.'
            $uncertainty = $null
        } elseif ($Report.OutcomeCode -in 'HttpHealthFailed','DockerHealthFailed') {
            $health = if ($Report.OutcomeCode -ceq 'HttpHealthFailed') { 'HTTP' } else { 'Docker' }
            $affected = if ($Report.FailedServices) { $Report.FailedServices } else { $Report.Service }
            $reason = "The $health health check failed for $affected."
            $nextStep = 'Check the affected service logs before retrying.'
        }
    }
    if ($CanRecheck) { $nextStep = 'Use Recheck to inspect this target before retrying.' }
    switch -CaseSensitive ($Report.InspectionCode) {
        StorageRecoveryRequired { $reason = 'A pending operation blocks this deployment.' }
        OperationCompletionUnknown { $reason = 'Completion of the previous Compose run is unknown.' }
        RecoveryStateAmbiguous { $reason = 'The server could not verify the active configuration, images, or mounts.' }
    }
    Write-DeploymentFields ([ordered]@{
        'Reason' = $reason
        'Next step' = $nextStep
        'Stage' = $Report.Stage -creplace '(?<=[a-z])(?=[A-Z])', ' '
        'Diagnostic code' = $(if ($Report.OutcomeCode) { $Report.OutcomeCode } elseif ($Report.InspectionCode -cne 'OK') { $Report.InspectionCode })
        'Last verified' = $(if (-not $Report.Success -and $Report.LastVerified -ne 'None') {
            $Report.LastVerified -replace '^T22 published the private staged copy$', 'Compose file uploaded to staging'
        })
        'Failed services' = $Report.FailedServices
        'Changed fields' = $Report.ChangedFields -join ', '
        'Backup status' = $(if ($Report.BackupStatus -ne 'NOT RUN') { $Report.BackupStatus })
        'Backup ID' = $Report.BackupId
        'Backup location' = $Report.BackupLocation
        'Rollback result' = $(if ($Report.RollbackStatus -ne 'SKIPPED') { $Report.RollbackStatus })
        'Rollback reason' = $Report.RollbackReason
        'Recovery instructions' = $Report.RecoveryAction
        'Uncertainty' = $uncertainty
        'Retained staging file' = $(if (-not $Report.StageCleanup) { $Report.StagingPath })
    })
    Show-DeploymentStagingCleanup $Report.StageCleanup $Report.StagingPath
    Show-DeploymentStagingCleanup $Report.BuildCleanupStatus $Report.BuildStagingPath 'Build staging cleanup'

    $services = $Report.Services
    if (-not $services -and $Report.Service) {
        $services = [pscustomobject]@{
            Service = $Report.Service; Image = $Report.RequestedVersion; ImageId = $Report.ObservedImageId
            DockerHealth = $Report.DockerHealth; Health = $Report.Health; Version = $Report.Version
        }
    }
    $verified = $Report.Success -and ($VerifyPendingRelease -or $Report.DeploymentOutcome -ceq 'VERIFIED')
    Show-DeploymentServices $services -Verified:$verified
    Show-DeploymentStorage $Report.Storage
    if ($Report.Observation) {
        Show-DevOpsHeader 'Observed state' -Section
        Write-DeploymentFields ([ordered]@{
            'Inspection status' = $(if ($Report.Observation.Status -cne 'OK') { $Report.Observation.Status })
            'Active Compose file' = $Report.Observation.ActiveFile
            'Container state' = $Report.Observation.Container
            'Observed image ID' = $Report.Observation.ObservedImageId
            'Pending marker' = $Report.Observation.StoragePending
        })
        if (-not $Report.Services) { Show-DeploymentServices $Report.Observation.Services }
    }
    if ($Report.RollbackRuntime) {
        Show-DeploymentServices $Report.RollbackRuntime -Verified -Title 'Restored services'
    }
}

function Show-QuickDeployRecheck {
    param([string]$HostAlias, [string]$Project, [string]$Directory, [string]$BackupId)

    Show-DevOpsHeader 'Deployment Recheck' -Section
    Show-DeploymentIdentity $HostAlias $Project $Directory
    Write-DevOpsMessage 'Inspecting the pending deployment' -Progress
    $state = Invoke-QuickDeployPendingRecovery $HostAlias $Project $Directory $BackupId -InspectOnly -ApproveDockerSudo {
        param($target)
        Read-DeploymentChoice "Use sudo to inspect the pending operation on ${target}?" -DefaultNo
    }
    $status = if ($state.Status -cne 'OK') { 'Inspection incomplete' }
        elseif ($state.Disposition -ceq 'NONE') { 'No pending deployment marker found' }
        else { 'Pending deployment inspected' }
    Write-DeploymentField 'Result' $status
    Write-DeploymentField 'Release' $state.Release
    if ($state.Status -cne 'OK') {
        Write-DeploymentField 'Reason' (Get-QuickDeployReason $state.Status)
        Write-DeploymentField 'Diagnostic code' $state.Status
        Write-DeploymentField 'Next step' 'Open Recover Pending Deployment for this target to inspect it again.'
    } elseif ($state.Disposition -ceq 'NONE') {
        Write-DeploymentField 'Next step' 'Use Rollback Deployment to compare the active release with the requested release before retrying.'
    } else {
        if ($state.Reason) { Write-DeploymentField 'Reason' (Get-QuickDeployReason $state.Reason) }
        Write-DeploymentFields ([ordered]@{
            'Backup ID' = $state.BackupId
            'Active Compose SHA256' = $state.ComposeSHA256
            'Diagnostic code' = $state.Reason
            'Next step' = 'Open Recover Pending Deployment to review any available recovery action.'
        })
        Show-DeploymentServices $state.Services
    }
}

function Show-QuickDeployAction {
    param([string]$HostAlias, [hashtable]$Plan, $Store, $Profile, $ResolvedCompose, [switch]$VerifyPendingRelease)

    $title = if ($VerifyPendingRelease) { 'Verify Running Release' } else { 'Quick Deploy' }
    Show-DevOpsHeader $title
    Show-DeploymentIdentity $HostAlias $Plan.Project $Plan.TargetDirectory
    $result = Invoke-QuickDeploy -HostAlias $HostAlias -Plan $Plan -ResolvedCompose $ResolvedCompose -InteractiveAuthentication -ShowProgress -VerifyPendingRelease:$VerifyPendingRelease -PresentPreflight {
        param($preflight)
        Show-DeploymentPreflight $preflight $Plan.Project $Plan.TargetDirectory -Section
    } -ApproveDockerSudo {
        param($target)
        Write-DeploymentField 'Warning' "The SSH account on $target cannot access Docker. Ubuntu may ask for a sudo password. Deployment approval follows separately."
        $choice = Read-Host 'Retry Docker operations with sudo? [y/N]'
        if ($choice -match '\A(?:y|yes)\z') { $true }
        elseif ($choice -match '\A(?:n|no)\z') { $false }
    } -ConfirmDeployment {
        param($preview, [scriptblock]$readTerminalConfirmation)
        Show-QuickDeployReview $preview $Plan.TargetDirectory -VerifyPendingRelease:$VerifyPendingRelease
        if ($preview.ApprovalBlocked) { return $false }
        Write-Host ''
        if ($readTerminalConfirmation) { & $readTerminalConfirmation }
        else {
            $prompt = if ($preview.ApprovalPrompt) { $preview.ApprovalPrompt }
                else { Get-QuickDeployApprovalPrompt Deploy $HostAlias $Plan.Project }
            Read-DeploymentChoice $prompt -DefaultNo
        }
    }
    $blockedByPendingState = -not $VerifyPendingRelease -and
        $result.InspectionCode -cin 'StorageRecoveryRequired','OperationCompletionUnknown','RecoveryStateAmbiguous'
    $canRecheck = $result.Status -ceq 'UNVERIFIED' -or $blockedByPendingState
    Show-QuickDeployResult $result $HostAlias $Plan -VerifyPendingRelease:$VerifyPendingRelease -Section -CanRecheck:$canRecheck
    if (-not $VerifyPendingRelease -and $result.InspectionCode -ceq 'RollbackNotReady' -and
        $result.RollbackReason -ceq 'PreviousChecksUnavailable') {
        if (-not $Store) {
            try { $Store = Read-DeploymentProfileStore }
            catch { Write-DevOpsMessage $_.Exception.Message -Level WARN }
        }
        Show-QuickDeployRecoveryReference $HostAlias $Plan.Project $Plan.TargetDirectory $Store
        return
    }
    if ($blockedByPendingState) {
        Write-Host ''
        $null = Read-Host 'Press Enter for recovery options'
        $choice = Show-Menu -Title 'DEPLOYMENT BLOCKED' -Items @('Recover This Project', 'Rollback Deployment', 'Recheck')
        if ($choice -eq 1) {
            Show-QuickDeployPendingRecovery -Alias $HostAlias -Project $Plan.Project -Directory $Plan.TargetDirectory
        } elseif ($choice -eq 2) {
            Show-DeploymentRollback
        } elseif ($choice -eq 3) {
            Show-QuickDeployRecheck $HostAlias $Plan.Project $Plan.TargetDirectory $result.BackupId
        }
        return
    }
    if ($result.Status -ceq 'UNVERIFIED') {
        Write-Host ''
        if ((Read-DeploymentChoice 'Recheck this target (inspection only)?' -DefaultNo) -eq $true) {
            Show-QuickDeployRecheck $HostAlias $Plan.Project $Plan.TargetDirectory $result.BackupId
        }
    }
    if (-not $VerifyPendingRelease -and $result.Success -and $result.DeploymentOutcome -eq 'VERIFIED') {
        $savedInputs = $Plan.Clone()
        if ($result.BuildSettings) {
            $savedInputs.Remove('BuildArgs')
            foreach ($key in $result.BuildSettings.Keys) { $savedInputs[$key] = $result.BuildSettings[$key] }
        }
        Save-QuickDeployProfile $HostAlias $savedInputs $Store $Profile
    }
}
