function Test-RemoteDockerSetupTerminal {
    $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected
}

function Invoke-RemoteDockerSetup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [Parameter(Mandatory=$true)][ValidateSet('Present','Missing','Unclear')][string]$Detection,
        [ValidatePattern('\A[0-9a-f]{64}\z')][string]$ApprovedPlan
    )

    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Docker/RemoteDockerSetup.py'))
    $timeout = '180s'
    $interactive = $false
    $script = "exec /usr/bin/python3 -I -B - $Detection <<'DEVOPS_SETUP_PY'`n$worker`nDEVOPS_SETUP_PY"
    if ($ApprovedPlan) {
        $timeout = '--foreground --kill-after=3s 900s'
        $interactive = Test-RemoteDockerSetupTerminal
        $script = @'
export LC_ALL=C
sudo_options=(-n)
if [[ -t 0 ]] && stty -echo opost onlcr -ocrnl </dev/tty; then
    sudo_options=(-p DEVOPS_SUDO_PASSWORD:)
fi
worker=$(cat <<'DEVOPS_SETUP_PY'
print("\nDEVOPS_DOCKER_SETUP_STARTED", flush=True)
'@
        # Load code as an argument, leaving sudo's stdin attached to the SSH terminal.
        $script += "`n$worker`nDEVOPS_SETUP_PY`n) || exit 70`n"
        $script += 'exec /usr/bin/sudo "${sudo_options[@]}" -- /usr/bin/python3 -I -B -c "$worker" ' + "$Detection $ApprovedPlan"
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
    $command = "timeout $timeout bash -c 'source <(printf %s $encoded | base64 -d)'"
    $steps = @()
    $exitCode = $null
    $native = $null
    $stage = 'Launching the Ubuntu precheck'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $native = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection -LogInspectionSudo:$interactive
        $exitCode = $native.ExitCode
        $events = @(foreach ($frame in [regex]::Matches($native.Output, '(?m)^DEVOPS_DOCKER_SETUP (\{[^\r\n]+\})\r?$')) {
            ConvertFrom-Json -InputObject $frame.Groups[1].Value -ErrorAction Stop
        })
        $steps = @($events | Where-Object Step | ForEach-Object Step)
        $lastStage = $events | Where-Object {
            $_.Stage -cin @('Inspecting Ubuntu and APT','Downloading the Docker signing key',
                'Refreshing temporary APT metadata','Resolving the package plan')
        } | Select-Object -Last 1
        if ($lastStage) { $stage = $lastStage.Stage }
        $results = @($events | Where-Object Status)
        if ($native.Success -and $results.Count -eq 1 -and $results[0].Status -cin @('Ready','Existing','Blocked','Success','Failed')) {
            $result = $results[0]
            $result | Add-Member -NotePropertyName Steps -NotePropertyValue $steps
            $result | Add-Member -NotePropertyMembers @{ Stage = $stage; ExitCode = $exitCode; ElapsedMilliseconds = $watch.ElapsedMilliseconds }
            if (-not $ApprovedPlan -and $result.Status -eq 'Ready' -and
                ($result.Token -cnotmatch '\A[0-9a-f]{64}\z' -or -not $result.Plan)) {
                $result.Status = 'Failed'
                $result.Stage = 'Verifying the precheck report'
                $result | Add-Member -NotePropertyName Message -NotePropertyValue 'The worker returned a Ready report without a usable package plan or approval token.' -Force
            }
            return $result
        }
    }
    catch {}
    $status = 'Failed'
    $sudoError = ''
    if ($ApprovedPlan -and -not $steps.Count -and $native.Output -notmatch '(?m)^DEVOPS_DOCKER_SETUP_STARTED\r?$') {
        $sudoError = "$($native.Output)`n$($native.Error)"
    }
    $message = if ($ApprovedPlan -and $exitCode -eq 130) {
            $status = 'Cancelled'
            'The remote installation was interrupted.'
        }
        elseif ($sudoError -match 'PTY allocation request failed|(?m)^sudo:.*(?:a password is required|terminal is required|must have a tty|no tty present)') {
            'Sudo requires a usable terminal. Run Quick Docker Setup from an interactive PowerShell console on an SSH profile that permits a remote TTY.'
        }
        elseif ($sudoError -match '(?m)^(?:sudo:.*|Sorry, user .*|\S+ is )(?:(?:not in the sudoers)|(?:not allowed to (?:execute|run))|(?:may not run sudo)|(?:is not permitted))') {
            'Sudo policy denied the Docker Setup command for the selected Ubuntu account.'
        }
        elseif ($sudoError -match '(?m)^sudo:.*(?:no password was provided|timed out reading password)') {
            'The sudo password prompt closed or timed out. Restart and complete the Ubuntu terminal prompt.'
        }
        elseif ($sudoError -match '(?m)^sudo:.*(?:incorrect password|authentication fail(?:ed|ure)|password attempts)') {
            'Ubuntu sudo authentication failed.'
        }
        elseif ($exitCode -eq 255) {
            if ($stage -eq 'Launching the Ubuntu precheck') { $stage = 'Connecting over SSH' }
            switch -Regex ($native.Error) {
                'Could not resolve hostname' { 'OpenSSH could not resolve the profile host. Check the saved HostName and DNS.'; break }
                'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' { 'Verify the server host key through a trusted channel and review the saved host key.'; break }
                'Permission denied \(|Too many authentication failures' { 'OpenSSH rejected authentication. Check the saved user and identity.'; break }
                default { 'SSH transport or authentication failed. Test the same saved profile in SSH Connection.' }
            }
        }
        elseif ($exitCode -eq 124) {
            'The remote operation timed out. Check HTTPS access to Docker and the configured APT mirrors if the download or metadata refresh stalled.'
        }
        elseif ($exitCode -eq 127 -and -not $ApprovedPlan) { 'Check that python3, bash, base64, and timeout are available on the Ubuntu host.' }
        elseif ($exitCode -eq 0 -and -not $ApprovedPlan) {
            $stage = 'Verifying the precheck report'
            'The remote command exited successfully but returned a missing, malformed, or ambiguous setup report.'
        }
        elseif ($ApprovedPlan -and $exitCode -in @(1,70)) { 'Remote sudo or setup exited before returning its final result.' }
        else { 'The remote setup did not return a complete report.' }
    if ($ApprovedPlan) { $message += ' Inspect the current host state before retrying.' }
    [pscustomobject]@{
        Status = $status; Steps = $steps; Message = $message; Stage = $stage
        ExitCode = $exitCode; ElapsedMilliseconds = $watch.ElapsedMilliseconds
    }
}

function Show-RemoteDockerSetupPackages {
    param($Packages)
    foreach ($package in $Packages) {
        Write-Host (ConvertTo-RemoteLogDisplayText ("{0} {1} {2} {3}" -f
            $package.Name, $package.Version, $package.Architecture, $package.Origin) 200)
    }
}

function Show-RemoteDockerSetup {
    param([string]$HostAlias)

    $initial = Get-RemoteDocker -HostAlias $HostAlias -Operation Check -PrepareAuthentication
    Show-RemoteDockerReport $initial
    if ($initial.Checks[0].Reason -in @('SshFailed','RemoteToolsMissing','RemoteCommandFailed','InvalidRemoteOutput','TimedOut')) {
        Write-Host 'Installation: PRECHECK FAILED'
        Write-Host "$HostAlias | Running the initial T23 Docker check"
        Write-Host 'Check the saved SSH profile and the Ubuntu tools shown above, then rerun setup.'
        return
    }
    $detection = if ($initial.Checks[0].Status -eq 'OK' -and $initial.Checks[1].Status -eq 'OK' -and
        ($initial.Checks[2].Status -eq 'OK' -or $initial.Checks[2].SudoSocket)) { 'Present' }
        elseif ($initial.Checks[0].Reason -eq 'DockerMissing') { 'Missing' }
        else { 'Unclear' }
    Write-Host 'Checking Ubuntu and resolving the read-only APT plan...'
    $preview = Invoke-RemoteDockerSetup -HostAlias $HostAlias -Detection $detection
    if ($preview.OS) {
        Write-Host (ConvertTo-RemoteLogDisplayText ("Target {0} | {1} {2} ({3}) | {4} | APT available: {5}" -f
            $HostAlias, $preview.OS, $preview.Release, $preview.Suite, $preview.Architecture, $preview.AptAvailable) 200)
    }
    foreach ($package in $preview.ExistingPackages) {
        Write-Host (ConvertTo-RemoteLogDisplayText ("Package state [{0}] {1} {2}" -f $package.State, $package.Name, $package.Version) 160)
    }
    if ($preview.Status -eq 'Existing') {
        Write-Host 'Installation: ALREADY INSTALLED'
        return
    }
    if ($preview.Status -ne 'Ready' -or $preview.Token -cnotmatch '\A[0-9a-f]{64}\z' -or -not $preview.Plan) {
        if ($preview.Status -eq 'Blocked') { Write-Host 'Installation: BLOCKED' }
        else { Write-Host 'Installation: PRECHECK FAILED' }
        $nativeExit = if ($null -eq $preview.ExitCode) { 'unavailable' } else { $preview.ExitCode }
        Write-Host "$HostAlias | $($preview.Stage) | SSH exit $nativeExit | $($preview.ElapsedMilliseconds) ms"
        if ($preview.Message) { Write-Host (ConvertTo-RemoteLogDisplayText $preview.Message 250) }
        return
    }

    Write-Host 'Docker package source: https://download.docker.com/linux/ubuntu (stable, signed)'
    Write-Host 'Packages and required dependencies to install'
    Show-RemoteDockerSetupPackages $preview.Plan
    $keyAction = if ($preview.Repository -eq 'New') { 'Create' } else { 'Reuse' }
    $sourceAction = if ($preview.Repository -eq 'Ready') { 'Reuse' } else { 'Create' }
    Write-Host "$keyAction /etc/apt/keyrings/docker.asc"
    Write-Host "$sourceAction /etc/apt/sources.list.d/docker.sources"
    Write-Host 'Refresh APT indexes from the configured sources. Package scripts may create the docker group, enable and start Docker and containerd, and add Docker networking and firewall rules.'
    if ((Read-Host 'Type INSTALL to approve this plan (Enter cancels)') -cne 'INSTALL') {
        Write-Host 'Installation: CANCELLED'
        return
    }

    Write-Host 'Applying the approved plan. Ubuntu may request your sudo password in the terminal.'
    $result = Invoke-RemoteDockerSetup -HostAlias $HostAlias -Detection $detection -ApprovedPlan $preview.Token
    foreach ($step in $result.Steps) { Write-Host (ConvertTo-RemoteLogDisplayText $step 160) }
    if ($result.Status -ne 'Success') {
        Write-Host "Installation: $($result.Status.ToUpperInvariant())"
        if ($result.Message) { Write-Host (ConvertTo-RemoteLogDisplayText $result.Message 250) }
        if ($result.Plan) {
            $before = @($preview.Plan | ForEach-Object { "$($_.Name) $($_.Version) $($_.Architecture) $($_.Origin)" })
            $after = @($result.Plan | ForEach-Object { "$($_.Name) $($_.Version) $($_.Architecture) $($_.Origin)" })
            foreach ($difference in (Compare-Object $before $after -CaseSensitive)) {
                $label = if ($difference.SideIndicator -eq '<=') { 'Approved only' } else { 'Current only' }
                Write-Host (ConvertTo-RemoteLogDisplayText ("${label}: $($difference.InputObject)") 220)
            }
        }
        foreach ($package in $result.ExistingPackages) {
            Write-Host (ConvertTo-RemoteLogDisplayText ("Package state [{0}] {1} {2}" -f $package.State, $package.Name, $package.Version) 160)
        }
        return
    }

    Write-Host 'Installation: SUCCESS'
    $normal = Get-RemoteDocker -HostAlias $HostAlias -Operation Check -LocalDaemon -PrepareAuthentication
    Show-RemoteDockerReport $normal
    $daemon = $normal.Checks | Where-Object Check -eq 'Daemon'
    Write-Host "SSH user access: $($daemon.Status)"
    if (@($normal.Checks | Where-Object Status -ne 'OK').Count) {
        Write-Host 'Docker readiness for SSH user: UNVERIFIED'
    }
    if ($daemon.Status -eq 'RESTRICTED' -and $daemon.Reason -eq 'PermissionDenied') {
        Invoke-RemoteDockerDiagnosticRetry -Denied $daemon -Options @{ HostAlias = $HostAlias; Operation = 'Check' } | Out-Null
    }
}
