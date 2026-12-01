function Get-RemoteDocker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [ValidateSet('Quick','Check','List','Inspect')][string]$Operation = 'Quick',
        [string]$ContainerId,
        [switch]$PrepareAuthentication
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
    $messages = @{
        DockerMissing = 'The Docker CLI is missing from the SSH user PATH.'
        ComposeMissing = 'The Docker Compose plugin is unavailable.'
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
    }

    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'RemoteDocker.py')).TrimStart([char]0xfeff)
    $script = "command -v python3 >/dev/null || exit 127`npython3 - $arguments <<'DEVOPS_DOCKER_PY'`n$worker`nDEVOPS_DOCKER_PY"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
    $command = "timeout 40s bash -c 'source <(printf %s $encoded | base64 -d)'"
    $failure = $null
    try {
        $native = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection `
            -PrepareAuthentication:$PrepareAuthentication -BatchMode:(-not $PrepareAuthentication)
    }
    catch { $failure = 'SshFailed' }
    if (-not $failure -and -not $native.Success) {
        $failure = switch ($native.ExitCode) {
            255 { 'SshFailed' }
            127 { 'RemoteToolsMissing' }
            124 { 'TimedOut' }
            default { 'RemoteCommandFailed' }
        }
    }

    if (-not $failure) {
        try {
            $payload = ConvertFrom-Json -InputObject $native.Output -ErrorAction Stop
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
            }
        })
    }
}
