function New-DeploymentFinding {
    param($Check, $Required, $Status, $Reason, $Evidence, $NextStep)
    $applicable = $Status -ne 'NOT APPLICABLE'
    [pscustomobject]@{
        Check = $Check; Target = $null; Effect = $null
        Requirement = if (-not $applicable) { 'NotApplicable' } elseif ($Required) { 'Required' } else { 'Advisory' }
        Status = $Status
        Verification = if (-not $applicable) { 'NotApplicable' } elseif ($Status -eq 'UNVERIFIED') { 'Unverified' } else { 'Verified' }
        Reason = $Reason; Evidence = $Evidence; NextStep = $NextStep
    }
}

function Get-DeploymentReadiness {
    param([string]$HostAlias, $Summary, [object[]]$Checks, [DateTimeOffset]$StartedAtUtc)

    foreach ($finding in $Checks) {
        $finding.Target = $HostAlias
        $finding.Effect = if ($finding.Status -in @('PASS','NOT APPLICABLE')) { 'None' }
            elseif ($finding.Requirement -eq 'Required') { 'Blocker' }
            else { 'Warning' }
    }
    $blockers = @($Checks | Where-Object Effect -eq 'Blocker')
    $warnings = @($Checks | Where-Object Effect -eq 'Warning')
    [pscustomobject]@{
        HostAlias = $HostAlias; Summary = $Summary; Checks = $Checks
        StartedAtUtc = $StartedAtUtc; CheckedAtUtc = [DateTimeOffset]::UtcNow
        Blockers = $blockers; Warnings = $warnings
        Status = if ($blockers.Count) { 'BLOCKED' } elseif ($warnings.Count) { 'READY WITH WARNINGS' } else { 'READY' }
    }
}

function Invoke-DeploymentProbe {
    param([string]$HostAlias, $Inputs, [switch]$InteractiveAuthentication, [switch]$SkipOrdinaryImage)

    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Deployment/RemoteDeploymentPreflight.sh'))
    $stage = if ($Inputs.Deployment -eq 'First') { 'First' } else { 'Update' }
    $create = if ($Inputs.AllowCreateTarget) { 'yes' } else { 'no' }
    $image = if (-not $SkipOrdinaryImage) { $Inputs.ImageReference }
    $arguments = @($Inputs.TargetDirectory, $stage, $create, $Inputs.Runtime, $image) + $Inputs.EnvironmentFiles
    $literals = @($arguments | ForEach-Object { ConvertTo-RemoteShellLiteral ([string]$_) })
    $scriptText = ("set -- $($literals -join ' ')" + [char]10 + $worker).Replace([string][char]13, '')
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText))
    $command = "timeout --kill-after=2s 25s bash -c 'source <(printf %s $encoded | base64 -d)'"
    if ($command.Length -gt 28000) { throw 'The deployment probe exceeds the SSH command size limit.' }
    $remote = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -NoRemoteTerminal -BatchMode:(-not $InteractiveAuthentication)
    $frames = @{}
    $duplicates = @{}
    foreach ($line in ($remote.Output -split '\r?\n')) {
        if ($line -cmatch '\ADEVOPS_PREFLIGHT ([A-Za-z]+(?:\.[1-9][0-9]*)?) ([A-Za-z]+)((?: [0-9a-fA-F]+)*)\z') {
            $name = $Matches[1]
            if ($frames.ContainsKey($name)) { $duplicates[$name] = $true }
            $frames[$name] = [pscustomobject]@{ State = $Matches[2]; Data = $Matches[3].Trim() }
        }
    }
    foreach ($name in $duplicates.Keys) { $frames.Remove($name) }
    $failure = if ($remote.ExitCode -eq 255) {
        switch -Regex ($remote.Error) {
            'connection timed out|operation timed out' { 'ConnectionTimedOut'; break }
            'connection refused' { 'ConnectionRefused'; break }
            'could not resolve hostname' { 'HostResolutionFailed'; break }
            'host key verification failed|remote host identification has changed' { 'HostKeyRejected'; break }
            'permission denied' { 'AuthenticationDenied'; break }
            default { 'ConnectionFailed' }
        }
    }
    [pscustomobject]@{ Frames = $frames; ExitCode = $remote.ExitCode; SshFailure = $failure }
}

function Invoke-DeploymentRead {
    param([bool]$Connected, [scriptblock]$Collector)
    if ($Connected) {
        try { & $Collector }
        catch { Write-Verbose 'A preflight collector could not be started or completed.' }
    }
}

function Get-DeploymentHostFindings {
    param($Inputs, $Frames, $Unavailable)

    switch ($Frames.Ubuntu.State) {
        OK { New-DeploymentFinding Ubuntu $true PASS 'Ubuntu was identified from /etc/os-release.' }
        Other { New-DeploymentFinding Ubuntu $true FAIL 'The host does not identify as Ubuntu.' $null 'Select the intended Ubuntu server.' }
        default { New-DeploymentFinding Ubuntu $true UNVERIFIED "Ubuntu identity was not established. $Unavailable" $null 'Check access to /etc/os-release.' }
    }
    $targetState = $Frames.Destination.State
    $targetEvidence = @{ Observation = $targetState; CreationAllowed = $Inputs.AllowCreateTarget }
    switch ($targetState) {
        Present { New-DeploymentFinding Destination $true PASS 'The target exists without symlink components. See the required security finding for effective permissions.' $targetEvidence }
        Creatable { New-DeploymentFinding Destination $true PASS 'The nearest existing parent permits traversal and writing by the deploy account.' $targetEvidence }
        Unsafe { New-DeploymentFinding Destination $true FAIL 'The destination contains a symlink or a non-directory component.' $targetEvidence 'Choose a canonical directory.' }
        Missing { New-DeploymentFinding Destination $true FAIL 'The target is missing and the plan requires it to exist.' $targetEvidence 'Review the path and deployment type.' }
        Restricted { New-DeploymentFinding Destination $true FAIL 'The deploy account lacks traversal or write access.' $targetEvidence 'Check permissions for the deploy account.' }
        default { New-DeploymentFinding Destination $true UNVERIFIED "The destination or its permissions could not be evaluated. $Unavailable" $targetEvidence 'Check the target and its parent directories.' }
    }
    if ($Inputs.Deployment -eq 'First') {
        switch ($Frames.FirstState.State) {
            { $_ -in @('Absent','Empty') } { New-DeploymentFinding FirstState $true PASS "The target is $($_.ToLowerInvariant())." @{ Observation = $_ } }
            Occupied { New-DeploymentFinding FirstState $true FAIL 'The target contains prior state, including hidden entries.' @{ Observation = $_ } 'Review prior state and use an Update plan with explicit backup files.' }
            default { New-DeploymentFinding FirstState $true UNVERIFIED "An empty or absent target could not be established. $Unavailable" $null 'Verify the intended target and its contents.' }
        }
    }
    [long]$bytes = 0
    [long]$inodes = 0
    if ($Frames.Storage.State -eq 'OK' -and $Frames.Storage.Data -cmatch '\A([0-9]+) ([0-9]+) ([a-fA-F0-9]+)\z' -and
        [long]::TryParse($Matches[1], [ref]$bytes) -and [long]::TryParse($Matches[2], [ref]$inodes)) {
        $capacity = @{
            AvailableBytes = $bytes; AvailableInodes = $inodes; FilesystemId = $Matches[3]
            MinimumFreeBytes = $Inputs.MinimumFreeBytes; MinimumFreeInodes = $Inputs.MinimumFreeInodes
        }
        $description = "Destination filesystem has $bytes free bytes and $inodes free inodes. Plan minimums are $($Inputs.MinimumFreeBytes) bytes and $($Inputs.MinimumFreeInodes) inodes."
        if ($bytes -lt $Inputs.MinimumFreeBytes -or $inodes -lt $Inputs.MinimumFreeInodes) {
            New-DeploymentFinding Storage $true FAIL $description $capacity 'Choose a filesystem with sufficient capacity or free space through maintenance.'
        } else { New-DeploymentFinding Storage $true PASS $description $capacity }
    }
    else { New-DeploymentFinding Storage $true UNVERIFIED "Available bytes and inodes for the destination filesystem could not be measured. $Unavailable" $null 'Verify the target mount and Ubuntu filesystem tools.' }

    if ($Inputs.Mode -eq 'Artifact' -and $Inputs.Runtime) {
        switch ($Frames.Runtime.State) {
            OK { New-DeploymentFinding Runtime $true PASS 'The required executable is on the deploy account PATH.' }
            Missing { New-DeploymentFinding Runtime $true FAIL 'The required runtime executable was not found on the deploy account PATH.' $null 'Verify the runtime installation and noninteractive SSH PATH.' }
            default { New-DeploymentFinding Runtime $true UNVERIFIED "The required executable could not be checked. $Unavailable" $null 'Verify the runtime for the deploy account.' }
        }
    } elseif ($Inputs.Mode -eq 'Artifact') {
        New-DeploymentFinding Runtime $false 'NOT APPLICABLE' 'The artifact plan explicitly declares no required executable.'
    }
    if (-not $Inputs.EnvironmentFiles.Count) {
        New-DeploymentFinding Environment $false 'NOT APPLICABLE' 'The plan explicitly requires no environment files.'
    }
    for ($i = 1; $i -le $Inputs.EnvironmentFiles.Count; $i++) {
        $name = "Environment.$i"
        if ($Frames[$name].State -eq 'OK') {
            New-DeploymentFinding $name $true PASS 'The required environment file is regular and readable. Contents were not read.'
        } else {
            New-DeploymentFinding $name $true UNVERIFIED "Required environment file $i could not be verified as a readable regular file. $Unavailable" $null 'Check the path and deploy-account access without disclosing its contents.'
        }
    }
    Get-DeploymentMaintenanceFindings $Frames $Unavailable
}

function Get-DeploymentMaintenanceFindings {
    param($Frames, $Unavailable)

    switch ($Frames.Reboot.State) {
        Required { New-DeploymentFinding Maintenance.Reboot $false WARN 'Ubuntu reports that a reboot is required.' @{ RebootRequired = $true } 'Review reboot timing with the server owner.' }
        Clear { New-DeploymentFinding Maintenance.Reboot $false PASS 'No Ubuntu reboot-required marker was observed.' @{ RebootRequired = $false } }
        default { New-DeploymentFinding Maintenance.Reboot $false UNVERIFIED "Ubuntu reboot marker evidence is unavailable. $Unavailable" $null 'Verify reboot status through maintenance.' }
    }
    if ($Frames.AptMetadata.State -eq 'OK' -and $Frames.AptMetadata.Data -cmatch '\A([0-9]{1,12}) ([0-9]{1,12})\z') {
        $metadata = @{ UpdatedUnixSeconds = [long]$Matches[1]; AgeSeconds = [long]$Matches[2] }
        if ($metadata.AgeSeconds -gt 172800) {
            New-DeploymentFinding Maintenance.Metadata $false WARN 'The APT successful-update stamp is older than 48 hours.' $metadata 'Review package metadata freshness through maintenance.'
        } else { New-DeploymentFinding Maintenance.Metadata $false PASS 'The APT successful-update stamp is at most 48 hours old.' $metadata }
    } else { New-DeploymentFinding Maintenance.Metadata $false UNVERIFIED "APT successful-update stamp age is unavailable. $Unavailable" $null 'Check the package-index refresh history.' }
    if ($Frames.AptUpdates.State -eq 'OK' -and $Frames.AptUpdates.Data -cmatch '\A[0-9]{1,9}\z') {
        $count = [int]$Frames.AptUpdates.Data
        $updateEvidence = @{ UpgradableCount = $count; Scope = 'Installed local APT indexes' }
        if ($count) {
            New-DeploymentFinding Maintenance.Updates $false WARN "The local APT indexes identify $count upgradable packages." $updateEvidence 'Review pending updates through maintenance.'
        } else { New-DeploymentFinding Maintenance.Updates $false PASS 'The local APT indexes identify no upgradable packages.' $updateEvidence }
    } else { New-DeploymentFinding Maintenance.Updates $false UNVERIFIED "Local APT candidate evidence is unavailable. $Unavailable" $null 'Check local APT indexes and package tooling.' }
}

function Get-DeploymentCollectorFindings {
    param([string]$HostAlias, $Inputs, [bool]$Connected, [switch]$InteractiveAuthentication, $Unavailable, [string]$DestinationState,
        [string]$DockerSudoSocket, [scriptblock]$QuickDeployDockerCheck, [switch]$QuickDeployImageMissing)

    $options = @{ HostAlias = $HostAlias; PrepareAuthentication = $InteractiveAuthentication }
    $health = Invoke-DeploymentRead $Connected { Get-RemoteServerHealth @options -Check Quick }
    foreach ($name in @('Identity','CPU','Memory','Storage')) {
        $section = $health.Sections | Where-Object Check -eq $name
        if ($section.Status -eq 'OK') {
            $data = $section.Measurements
            $reason = switch ($name) {
                Identity { "T18 identified host $($data.Hostname) running $($data.OS)." }
                CPU { "T18 sampled $($data.UtilizationPercent)% CPU utilization and a one-minute load of $($data.Load1Minute)." }
                Memory { "T18 measured $($data.MemoryAvailableBytes) available bytes of memory." }
                Storage { "T18 reported $($data.Filesystems.Count) filesystem entries. See Storage for the target filesystem." }
            }
            New-DeploymentFinding "Health.$name" $false PASS $reason $section
        } else { New-DeploymentFinding "Health.$name" $false UNVERIFIED "T18 $name measurements are incomplete or unavailable. $Unavailable" $section 'Review Server Health.' }
    }

    $security = Invoke-DeploymentRead $Connected {
        Get-RemoteServerSecurity @options -Check All -DeploymentDirectory $Inputs.TargetDirectory
    }
    foreach ($name in @('Firewall','SSHConfiguration','SSHAuthentication','Listeners','Identity','DeploymentDirectory')) {
        $section = $security.Checks | Where-Object Check -eq $name
        $required = $name -in $Inputs.RequiredSecurityChecks -or ($name -eq 'DeploymentDirectory' -and $DestinationState -eq 'Present')
        $status = switch ($section.Status) {
            PASS { 'PASS' }
            FAIL { 'FAIL' }
            WARN { if ($required) { 'FAIL' } else { 'WARN' } }
            default { 'UNVERIFIED' }
        }
        $reason = if ($section.Reason) { $section.Reason } else { "Security Check All did not return $name evidence. $Unavailable" }
        $next = if ($status -ne 'PASS') { "Review $name in Server Security Audit." }
        New-DeploymentFinding "Security.$name" $required $status $reason $section $next
    }

    $log = Invoke-DeploymentRead $Connected { Get-RemoteLog @options -Category Errors -Limit 1 }
    $logEvidence = @{
        Status = $log.Status; Count = $log.Count; CountIsExact = $log.CountIsExact
        PermissionStatus = $log.PermissionStatus; Scope = 'Visible, retained system journal, last 24 hours'
    }
    if ($log.Count -gt 0) {
        $status = if ($log.CountIsExact) { 'WARN' } else { 'UNVERIFIED' }
        New-DeploymentFinding Maintenance.RecentErrors $false $status 'T16 observed recent system journal error messages. Coverage is limited to visible, retained records.' $logEvidence 'Review Remote Log Management.'
    }
    elseif ($log.CountIsExact -and $log.Status -eq 'PASS') {
        New-DeploymentFinding Maintenance.RecentErrors $false PASS 'T16 observed no errors in the visible, retained system journal.' $logEvidence
    }
    else { New-DeploymentFinding Maintenance.RecentErrors $false UNVERIFIED "T16 could not establish recent system-journal error coverage. $Unavailable" $logEvidence 'Review journal access and retention in Remote Log Management.' }

    if (-not ($Inputs.RequiredPorts.Count + $Inputs.ApplicationPorts.Count)) {
        New-DeploymentFinding Network.Ports $false 'NOT APPLICABLE' 'The plan explicitly requires no local TCP listeners or free ports.'
    }
    foreach ($port in ($Inputs.RequiredPorts + $Inputs.ApplicationPorts)) {
        $network = Invoke-DeploymentRead $Connected { Get-RemoteNetworkDiagnostics @options -Check Listeners -Port $port }
        $name = "Network.Port.$port"
        $section = $network.Sections | Where-Object Check -eq 'Listeners'
        $expected = $port -in $Inputs.ApplicationPorts
        $status = 'UNVERIFIED'
        $reason = "TCP port $port listener evidence is incomplete or unavailable. $Unavailable"
        if ($network.TransportStatus -eq 'OK') {
            if ($section.Status -eq 'NoMatch') {
                if ($expected) { $status = 'FAIL'; $reason = "No application listener was observed on TCP port $port." }
                else { $status = 'PASS'; $reason = "No IPv4 or IPv6 listener was observed on required free TCP port $port." }
            }
            elseif ($section.Status -eq 'OK') {
                if ($expected) { $reason = "TCP port $port has a listener. T19 cannot verify whether it belongs to the application being updated." }
                else { $status = 'FAIL'; $reason = "A listener occupies TCP port $port, which the plan requires to be free." }
            }
            elseif ($section.Reason) { $reason = "TCP port $($port). $($section.Reason)" }
        }
        $next = if ($status -ne 'PASS') { 'Verify binding and ownership on the server and review the plan.' }
        New-DeploymentFinding $name $true $status $reason $section $next
    }
    if (-not $Inputs.RequiredEndpoints.Count) { New-DeploymentFinding Network.Endpoints $false 'NOT APPLICABLE' 'The plan explicitly requires no remote TCP endpoints.' }
    for ($i = 0; $i -lt $Inputs.RequiredEndpoints.Count; $i++) {
        $endpoint = $Inputs.RequiredEndpoints[$i]
        $network = Invoke-DeploymentRead $Connected { Get-RemoteNetworkDiagnostics @options -Check TCP -Destination $endpoint.Destination -Port $endpoint.Port }
        $finding = $network.Sections | Where-Object Check -eq 'TCP'
        $name = "Network.Endpoint.$($i + 1)"
        if ($network.TransportStatus -eq 'OK' -and $finding.Status -eq 'OK') {
            New-DeploymentFinding $name $true PASS 'T19 established a TCP connection from the server.' $finding
        } else {
            $status = if ($network.TransportStatus -eq 'OK' -and $finding.Status -in @('Refused','TimedOut','ConnectionError','ResolutionFailed','NoResult')) { 'FAIL' } else { 'UNVERIFIED' }
            $reason = if ($finding.Reason) { $finding.Reason } else { "Required endpoint $($i + 1) was not verified. $Unavailable" }
            New-DeploymentFinding $name $true $status $reason $finding 'Verify the endpoint address, DNS, route and service.'
        }
    }

    if ($Inputs.Mode -eq 'Docker') {
        $docker = Invoke-DeploymentRead $Connected {
            if ($QuickDeployDockerCheck) {
                & $QuickDeployDockerCheck
            } elseif ($DockerSudoSocket) {
                Get-RemoteDocker @options -Operation Check -SudoSocket $DockerSudoSocket -DeploymentImage $Inputs.ImageReference
            } else {
                Get-RemoteDocker @options -Operation Check -LocalDaemon -SkipCompose:(-not $Inputs.RequireCompose)
            }
        }
        foreach ($name in @('DockerCli','Daemon','Compose')) {
            if ($name -eq 'Compose' -and -not $Inputs.RequireCompose) {
                New-DeploymentFinding Docker.Compose $false 'NOT APPLICABLE' 'The Docker plan does not require Compose.'
                continue
            }
            $finding = $docker.Checks | Where-Object Check -eq $name
            $verified = $finding.Status -eq 'OK' -and $(if ($name -eq 'Daemon') { $finding.Observations.Accessible -eq $true } else { $finding.Observations.Available -eq $true })
            if ($verified) {
                $mode = if ($DockerSudoSocket) { 'in the approved sudo mode on the verified local socket' } else { 'as the ordinary SSH deploy account' }
                New-DeploymentFinding "Docker.$name" $true PASS "T23 verified access $mode." $finding
            } else {
                $reason = if ($finding.Message) { $finding.Message } else { "T23 $name evidence is unavailable. $Unavailable" }
                $next = switch ($finding.Reason) {
                    { $_ -in @('DockerMissing','ComposeMissing') } { 'Review Quick Docker Setup in Docker Management.' }
                    PermissionDenied { 'Verify ordinary deploy-account access to the local Docker daemon.' }
                    default { 'Review Docker Management and verify access as the deploy account.' }
                }
                $status = if ($finding.Reason -in @('DockerMissing','ComposeMissing')) { 'FAIL' } else { 'UNVERIFIED' }
                New-DeploymentFinding "Docker.$name" $true $status $reason $finding $next
            }
        }
        if ($DockerSudoSocket) {
            $cache = $docker.Checks | Where-Object Check -eq ImageCache
            if ($cache.Status -eq 'OK') {
                New-DeploymentFinding Source.ImageCache $true PASS 'The image resolved on the verified local daemon in the approved sudo mode.' $cache
            } else {
                if ($cache.Reason -ceq 'ImageUnavailable' -and $QuickDeployImageMissing) {
                    New-DeploymentFinding Source.ImageCache $false PASS 'The image is confirmed absent. Quick Deploy requires image preparation and verification after approval.' $cache
                } elseif ($cache.Reason -ceq 'ImageUnavailable') {
                    New-DeploymentFinding Source.ImageCache $true FAIL "The approved local daemon is missing the prebuilt image '$($Inputs.ImageReference)'." $cache 'Make the prebuilt image available on that daemon and retry.'
                } else {
                    $reason = if ($cache.Message) { $cache.Message } elseif ($docker.FailureMessage) { $docker.FailureMessage }
                        else { "The sudo image-cache check was unavailable. $Unavailable" }
                    New-DeploymentFinding Source.ImageCache $true UNVERIFIED $reason $cache 'Verify SSH and Docker access in the approved mode, then retry the image check.'
                }
            }
        }
    } else { New-DeploymentFinding Docker $false 'NOT APPLICABLE' 'The artifact plan uses its own runtime.' }
}

function Invoke-DeploymentPreflight {
    <#
    .SYNOPSIS
        Checks readiness for an explicit plan and an already-selected SSH alias.
    .DESCRIPTION
        Returns structured checks and gate status without deploying. Defaults to
        SSH batch mode. InteractiveAuthentication enables shared OpenSSH prompts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$HostAlias,
        [System.Collections.IDictionary]$Plan,
        [switch]$InteractiveAuthentication,
        [ValidatePattern('\A[0-9a-f]{64}\z')][string]$DockerSudoSocket,
        [scriptblock]$QuickDeployDockerCheck,
        [ValidateSet('Cached','Missing')][string]$QuickDeployImageState
    )

    $started = [DateTimeOffset]::UtcNow
    $validation = Test-DeploymentPlan $Plan
    $aliasValid = $HostAlias -cmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z'
    if (-not $aliasValid) { $HostAlias = '[invalid alias]' }
    $checks = @(
        if (-not $aliasValid) { New-DeploymentFinding Configuration.HostAlias $true FAIL 'Supply an already-selected valid SSH alias.' $null 'Select a saved SSH profile.' }
        if ($validation.Valid) { New-DeploymentFinding Configuration $true PASS 'Deployment configuration passed local validation.' }
        foreach ($issue in $validation.Issues) {
            New-DeploymentFinding "Configuration.$($issue.Field)" $true FAIL $issue.Reason $null "Correct $($issue.Field) and rerun validation."
        }
        if (($QuickDeployDockerCheck -and -not $DockerSudoSocket) -or
            ($DockerSudoSocket -and (-not ($InteractiveAuthentication -or $QuickDeployDockerCheck) -or
                $validation.Inputs.Mode -ne 'Docker' -or -not $validation.Inputs.RequireCompose))) {
            New-DeploymentFinding Configuration.DockerSudo $true FAIL 'Docker sudo preflight requires an approved interactive Compose deployment.'
        }
    )
    if (-not ($aliasValid -and $validation.Valid) -or $checks.Check -contains 'Configuration.DockerSudo') {
        return Get-DeploymentReadiness $HostAlias $validation.Summary $checks $started
    }

    $inputs = $validation.Inputs
    if ($InteractiveAuthentication) { Initialize-SSHAuthentication -HostAlias $HostAlias }
    $probe = Invoke-DeploymentRead $true { Invoke-DeploymentProbe $HostAlias $inputs -InteractiveAuthentication:$InteractiveAuthentication -SkipOrdinaryImage:([bool]$DockerSudoSocket -or [bool]$QuickDeployImageState) }
    $connected = $probe.Frames.SSH.State -eq 'OK' -and $probe.Frames.SSH.Data -cmatch '\A[0-9]{1,10}\z'
    $unavailable = if (-not $connected) { 'SSH command execution was not verified.' } else { '' }
    $frames = if ($connected) { $probe.Frames } else { @{} }
    $checks += @(
        if ($inputs.Mode -eq 'Artifact') {
            New-DeploymentFinding Source.Artifact $true PASS 'The local artifact is a readable regular file.' @{ Bytes = $inputs.ArtifactBytes }
        } else {
            New-DeploymentFinding Source.ImageReference $true PASS 'The image reference passed local syntax validation.'
            if (-not $DockerSudoSocket) {
                if ($QuickDeployImageState -eq 'Missing' -and $connected) {
                    New-DeploymentFinding Source.ImageCache $false PASS 'Quick Deploy confirmed the image is absent. Image preparation and verification are pending.'
                } elseif ($QuickDeployImageState -eq 'Cached' -and $connected) {
                    New-DeploymentFinding Source.ImageCache $false PASS 'Quick Deploy verified the cached image ID on the local Docker daemon.'
                } elseif ($frames.ImageCache.State -eq 'OK') {
                    New-DeploymentFinding Source.ImageCache $false PASS 'The image reference resolved in the local Docker engine cache.'
                } else {
                    New-DeploymentFinding Source.ImageCache $false UNVERIFIED "The image was not verified in the local engine cache. Registry availability and pull authorization were not tested. $unavailable" $null 'Verify image availability for the approved deployment.'
                }
            }
        }
        if ($connected) {
            New-DeploymentFinding SSH $true PASS 'Authentication and harmless command execution succeeded.' @{ EffectiveUid = [long]$frames.SSH.Data }
        } else {
            $reason = switch ($probe.SshFailure) {
                ConnectionTimedOut { 'OpenSSH timed out connecting to the selected target.' }
                ConnectionRefused { 'The selected target refused the SSH connection.' }
                HostResolutionFailed { 'OpenSSH could not resolve the configured hostname.' }
                HostKeyRejected { 'Strict SSH host-key verification did not succeed.' }
                AuthenticationDenied { 'OpenSSH reported authentication denial.' }
                default { 'Authentication or harmless command execution could not be verified.' }
            }
            New-DeploymentFinding SSH $true UNVERIFIED $reason @{ ExitCode = $probe.ExitCode; SshFailure = $probe.SshFailure } 'Verify network access, host trust, authentication and required Ubuntu shell tooling.'
        }
        Get-DeploymentHostFindings $inputs $frames $unavailable
        Get-DeploymentCollectorFindings $HostAlias $inputs $connected -InteractiveAuthentication:$InteractiveAuthentication -Unavailable $unavailable -DestinationState $frames.Destination.State -DockerSudoSocket $DockerSudoSocket -QuickDeployDockerCheck $QuickDeployDockerCheck -QuickDeployImageMissing:($QuickDeployImageState -eq 'Missing')
        if ($inputs.Deployment -eq 'First') {
            if ($frames.FirstState.State -in @('Absent','Empty')) {
                New-DeploymentFinding Backup $false 'NOT APPLICABLE' 'The first deployment target was verified empty or absent.'
            } else {
                New-DeploymentFinding Backup $true UNVERIFIED "The first deployment could not establish that there is no prior state to preserve. $unavailable" $null 'Verify the target or use an Update plan with backup files.'
            }
        } else {
            $backup = Invoke-DeploymentRead $connected {
                Invoke-RemoteBackup -HostAlias $HostAlias -Operation Plan -SourcePath $inputs.BackupFiles -InteractiveAuthentication:$InteractiveAuthentication
            }
            $evidence = @{ Status = $backup.Status; FileCount = $inputs.BackupFiles.Count; Operation = 'Plan' }
            if ($backup.Success -and $backup.Status -eq 'Success') {
                New-DeploymentFinding Backup $true PASS 'T23b verified the selected source files and proposed store checks. Archive creation and integrity remain for Quick Deploy.' $evidence
            } else {
                $reason = if ($backup.Error) { $backup.Error } else { "The backup source files or storage location could not be verified. $unavailable" }
                $status = if ($backup.Status -in @('InvalidInput','DestinationConflict')) { 'FAIL' } else { 'UNVERIFIED' }
                New-DeploymentFinding Backup $true $status $reason $evidence 'Review the reported backup requirement in Backup Management.'
            }
        }
    )
    Get-DeploymentReadiness $HostAlias $validation.Summary $checks $started
}
