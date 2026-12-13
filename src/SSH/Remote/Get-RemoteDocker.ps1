function Get-RemoteDocker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [ValidateSet('Quick','Check','List','Inspect')][string]$Operation = 'Quick',
        [string]$ContainerId,
        [switch]$PrepareAuthentication,
        [ValidatePattern('\A[0-9a-f]{64}\z')][string]$SudoSocket,
        [switch]$LocalDaemon,
        [switch]$SkipCompose,
        [string]$DeploymentImage
    )

    $arguments = $Operation
    if ($Operation -eq 'Inspect') {
        if ($ContainerId -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Select a valid full Docker container ID.' }
        $arguments += " $ContainerId"
    }
    $checks = switch ($Operation) {
        'Quick' { 'DockerCli'; 'Compose'; 'Daemon'; 'Containers' }
        'Check' { 'DockerCli'; 'Compose'; 'Daemon' }
        'List' { 'Containers' }
        'Inspect' { 'ContainerInspection' }
    }
    if ($SkipCompose) {
        if ($Operation -ne 'Check' -or $SudoSocket) { throw 'Skipping Compose requires an ordinary Check operation.' }
        $checks = @($checks | Where-Object { $_ -ne 'Compose' })
        $arguments = "SkipCompose $arguments"
    }
    if ($LocalDaemon) {
        if ($Operation -ne 'Check' -or $SudoSocket) { throw 'Local daemon verification requires an ordinary Check operation.' }
        $arguments = "Local $arguments"
    }
    if ($DeploymentImage) {
        if (-not $SudoSocket -or $Operation -ne 'Check' -or
            $DeploymentImage -cnotmatch '\A[A-Za-z0-9\[][A-Za-z0-9_./@:\[\]-]{0,511}\z') {
            throw 'Deployment image checks require the approved local sudo socket and an image reference.'
        }
        $checks = @('DockerCli','Compose','Daemon','ImageCache')
        $arguments = "DeploymentSudo $SudoSocket $(ConvertTo-RemoteShellLiteral $DeploymentImage)"
    }
    elseif ($SudoSocket) {
        $checks = @($checks | Where-Object { $_ -notin @('DockerCli','Compose') })
        $arguments = "Sudo $SudoSocket $arguments"
    }
    $messages = @{
        DockerMissing = 'The Docker CLI is missing from the SSH user PATH.'
        ComposeMissing = 'The Docker Compose plugin is unavailable.'
        ImageUnavailable = 'The intended image was unavailable on the verified local daemon.'
        PermissionDenied = 'Docker denied access for the selected SSH user.'
        DaemonConnectionFailed = 'The Docker CLI could not connect to the daemon.'
        DaemonAccessRequired = 'Container queries require verified Docker daemon access.'
        NoContainers = 'The daemon is accessible. No running or stopped containers were found.'
        ContainerMissing = 'The selected container no longer exists.'
        HealthUnavailable = 'Health information was unavailable for one or more containers.'
        TimedOut = 'The Docker diagnostic timed out.'
        CommandFailed = 'The Docker command failed.'
        InvalidDockerOutput = 'The Docker command did not return usable data.'
        SshFailed = 'SSH connection, authentication, or client execution failed.'
        RemoteToolsMissing = 'Required Ubuntu tooling is unavailable (python3, bash, base64 or timeout).'
        RemoteCommandFailed = 'The remote diagnostic could not complete.'
        InvalidRemoteOutput = 'The remote diagnostic did not return usable results.'
        DaemonIdentityUnverified = 'The Docker context or local socket could not be matched to the original check.'
        SudoFailed = 'Remote sudo was unsuccessful or cancelled.'
    }

    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Docker/RemoteDocker.py')).TrimStart([char]0xfeff)
    $script = "command -v python3 >/dev/null || exit 127`npython3 - $arguments <<'DEVOPS_DOCKER_PY'`n$worker`nDEVOPS_DOCKER_PY"
    $timeout = '40s'
    if ($SudoSocket) {
        $script = "stty -echo opost onlcr -ocrnl </dev/tty || exit 70`n$script"
        $timeout = '--foreground --kill-after=3s 120s'
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
    $command = "timeout $timeout bash -c 'source <(printf %s $encoded | base64 -d)'"
    $failure = $null
    try {
        $native = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection `
            -PrepareAuthentication:$PrepareAuthentication -BatchMode:(-not ($PrepareAuthentication -or $SudoSocket)) `
            -LogInspectionSudo:([bool]$SudoSocket)
    }
    catch { $failure = 'SshFailed' }
    if (-not $failure -and -not $native.Success) {
        $failure = switch ($native.ExitCode) {
            255 { 'SshFailed' }
            127 { 'RemoteToolsMissing' }
            124 { 'TimedOut' }
            70 { if ($SudoSocket) { 'SudoFailed' } else { 'RemoteCommandFailed' } }
            130 { if ($SudoSocket) { 'SudoFailed' } else { 'RemoteCommandFailed' } }
            default { 'RemoteCommandFailed' }
        }
    }

    if (-not $failure) {
        try {
            $output = $native.Output
            if ($SudoSocket) {
                $frames = [regex]::Matches($output, '(?m)^DEVOPS_DOCKER (\{[^\r\n]+\})\r?$')
                if ($frames.Count -ne 1) { throw 'Missing or ambiguous Docker diagnostic frame.' }
                $output = $frames[0].Groups[1].Value
            }
            $payload = ConvertFrom-Json -InputObject $output -ErrorAction Stop
            $results = @($payload.Checks)
            if ((@($results | ForEach-Object { $_.Check }) -join ',') -cne ($checks -join ',')) {
                throw 'Unexpected Docker checks.'
            }
            foreach ($result in $results) {
                if ($result.Status -cnotin @('OK','UNAVAILABLE','RESTRICTED','FAILED','EMPTY','SKIPPED','PARTIAL') -or
                    ($result.Reason -and -not $messages.ContainsKey($result.Reason))) {
                    throw 'Invalid Docker finding.'
                }
            }
        }
        catch { $failure = 'InvalidRemoteOutput' }
    }
    if ($failure) {
        $status = 'FAILED'
        if ($failure -eq 'RemoteToolsMissing') { $status = 'UNAVAILABLE' }
        $results = @($checks | ForEach-Object {
            [pscustomobject]@{ Check = $_; Status = $status; Reason = $failure; Observations = [pscustomobject]@{} }
        })
    }
    [pscustomobject]@{
        HostAlias = $HostAlias
        Checks = @(foreach ($result in $results) {
            $observations = $result.Observations
            $retrySocket = $null
            if (-not $SudoSocket -and $result.Check -in @('Daemon','Containers','ContainerInspection') -and
                $result.Status -eq 'RESTRICTED' -and $result.Reason -eq 'PermissionDenied' -and
                $observations.SudoSocket -cmatch '\A[0-9a-f]{64}\z') {
                $retrySocket = $observations.SudoSocket
                $observations = [pscustomobject]@{}
            }
            if ($result.Check -eq 'ContainerInspection') {
                if ($result.Status -in @('OK','PARTIAL')) {
                    $observations = $observations | Select-Object Image, State, Health, @{
                        Name = 'PublishedPorts'
                        Expression = { @($_.PublishedPorts | Where-Object { $_ } | Select-Object ContainerPort, HostIp, HostPort) }
                    }
                }
                else { $observations = [pscustomobject]@{} }
            }
            $message = $null
            if ($result.Reason) { $message = $messages[$result.Reason] }
            [pscustomobject]@{
                Check = $result.Check
                Status = $result.Status
                Reason = $result.Reason
                Message = $message
                Observations = $observations
                SudoSocket = $retrySocket
            }
        })
    }
}
