function Get-RemoteServerSecurity {
    <#
    .SYNOPSIS
        Audits an already-selected Ubuntu SSH alias using read-only checks.
    .DESCRIPTION
        Returns structured findings for All, Firewall, SSH, Listeners, or Permissions.
        Defaults to batch SSH. The interactive menu can opt in to authentication prompts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')]
        [string]$HostAlias,
        [ValidateSet('All', 'Firewall', 'SSH', 'Listeners', 'Permissions')]
        [string]$Check = 'All',
        [string]$DeploymentDirectory,
        [switch]$PrepareAuthentication,
        [ValidateSet('Firewall', 'SSHConfiguration', 'SSHAuthentication')]
        [string[]]$PrivilegedChecks
    )

    $Check = @('All', 'Firewall', 'SSH', 'Listeners', 'Permissions') -eq $Check | Select-Object -First 1
    $expected = switch ($Check) {
        All { 'Firewall', 'SSHConfiguration', 'SSHAuthentication', 'Listeners', 'Identity', 'DeploymentDirectory' }
        Firewall { 'Firewall' }
        SSH { 'SSHConfiguration', 'SSHAuthentication' }
        Listeners { 'Listeners' }
        Permissions { 'Identity', 'DeploymentDirectory' }
    }
    $sudo = $PrivilegedChecks.Count -gt 0
    if ($sudo) {
        $expected = @($expected | Where-Object { $_ -in $PrivilegedChecks })
        if (-not $expected.Count) { throw 'The requested sudo reads do not match the audit action.' }
    }
    $journal = 'SSHAuthentication' -in $expected
    $hasDirectory = $DeploymentDirectory.Length -gt 0
    $workerChecks = @($expected | Where-Object {
        $_ -notin @('Listeners', 'SSHAuthentication') -and ($_ -ne 'DeploymentDirectory' -or $hasDirectory)
    })
    $sample = 500
    $commands = @()
    if ($sudo -and $journal) { $commands += '[[ $sudo_rejected != yes ]] || exit 70' }
    $native = @{ Frames = @{}; Failure = $null }
    $workerFailure = $null
    if ($workerChecks.Count) {
        try {
            $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ServerSecurity/RemoteServerSecurity.py'))
            $options = @{ Checks = $workerChecks; Directory = $DeploymentDirectory; Privileged = $sudo }
            $input64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($options | ConvertTo-Json -Compress)))
            # The only shell argument derived from the path is a Base64 JSON payload.
            $commands += "if command -v python3 >/dev/null 2>&1; then`npython3 -I -B - $input64 <<'DEVOPS_SECURITY_PY'`n$worker`nDEVOPS_SECURITY_PY`nfi"
        }
        catch { $workerFailure = 'The local security audit worker could not be loaded.' }
    }
    if ($journal) {
        $commands += "journal Authentication --since='24h ago' $(Get-RemoteSSHJournalMatches)"
    }
    if ($commands.Count) {
        $native = Invoke-RemoteLogInspection -HostAlias $HostAlias -Commands $commands -Sample $sample `
            -WithoutJournalWorker:(-not $journal) -PrepareAuthentication:$PrepareAuthentication -Sudo:$sudo
    }

    $checks = @(foreach ($name in $expected) {
        $record = [pscustomobject]@{
            Check = $name; HostAlias = $HostAlias; Status = 'UNAVAILABLE'; Skipped = $false; CanRetryWithSudo = $false
            Observations = [pscustomobject]@{}
            Reason = if ($native.Failure) { $native.Failure }
                elseif ($workerFailure) { $workerFailure }
                else { 'No usable evidence was returned. Verify Python 3 and the required Ubuntu tools.' }
        }
        switch ($name) {
            Listeners {
                $record.Observations = [pscustomobject]@{
                    Collector = 'T19'; Protocols = @(); AddressFamilies = @()
                    Scope = 'Local listener inventory only. External reachability requires separate evidence.'
                }
                $record.Reason = 'T19 listener inventory is unavailable on this checkout. Its single-port TCP check requires an inventory mode for this action.'
            }
            SSHAuthentication {
                $log = ConvertFrom-RemoteLogCheck $HostAlias Authentication $native.Frames.Authentication 'Last 24 hours' 1 $sample $native.Failure -Scan
                $record.Status = if ($log.Status -eq 'FAIL') { 'UNAVAILABLE' }
                    elseif ($log.Status -eq 'WARN' -and -not $log.CountIsExact) { 'PARTIAL' }
                    else { $log.Status }
                $record.Observations = [pscustomobject]@{
                    Source = 'T16 system journal, SSH sources'; TimeRange = $log.TimeRange
                    ObservedFailureMessages = $(if ($log.CountIsExact -or $log.Count -gt 0) { $log.Count })
                    CountIsExact = $log.CountIsExact; InspectedCount = $log.InspectedCount
                    SampleLimit = $log.SampleLimit; PermissionStatus = $log.PermissionStatus
                    Scope = 'Visible and retained journal records only. Retention across the full window is unverified.'
                }
                $record.Reason = switch ($record.Status) {
                    PASS { 'The verified query observed zero matching SSH failure messages.' }
                    WARN { 'The journal contains matching SSH failure messages. Review the events in Remote Log Management.' }
                    PARTIAL {
                        if ($log.Count -gt 0) { 'Matching SSH failure messages were observed in partial coverage. Review the journal in Remote Log Management.' }
                        else { 'Journal access, sample limits, or query completion prevented verification of the failure count.' }
                    }
                    RESTRICTED { 'System journal access was restricted. An approved sudo read can verify journal coverage.' }
                    default { if ($log.Error) { $log.Error } else { 'Usable SSH journal history was unavailable.' } }
                }
                $record.CanRetryWithSudo = -not $sudo -and $log.PermissionStatus -in @('Restricted','Partial')
            }
            default {
                if ($name -eq 'DeploymentDirectory' -and -not $hasDirectory) {
                    $record.Status = 'NOT APPLICABLE'
                    $record.Skipped = $true
                    $record.Reason = 'Directory check skipped because no deployment directory was supplied.'
                }
                elseif ($native.Frames[$name].State -eq 'OK') {
                    try {
                        $data = ConvertFrom-Json -InputObject $native.Frames[$name].Body -ErrorAction Stop
                        if ($data.Status -cin @('PASS','WARN','FAIL','RESTRICTED','PARTIAL','UNAVAILABLE','NOT APPLICABLE') -and
                            $data.Observations -is [pscustomobject] -and $data.Reason -is [string] -and $data.Reason) {
                            $record.Status = $data.Status
                            $record.Observations = $data.Observations
                            $record.Reason = $data.Reason
                            $record.CanRetryWithSudo = -not $sudo -and $name -in @('Firewall','SSHConfiguration') -and
                                ($record.Status -eq 'RESTRICTED' -or $data.Observations.PrivilegedReadMayHelp -eq $true)
                        }
                    }
                    catch { $record.Reason = 'The remote worker returned malformed evidence.' }
                }
            }
        }
        $record
    })

    $summary = [ordered]@{}
    foreach ($status in @('PASS','WARN','FAIL','RESTRICTED','PARTIAL','UNAVAILABLE','NOT APPLICABLE')) {
        $summary[$status] = @($checks | Where-Object { $_.Status -eq $status -and -not $_.Skipped }).Count
    }
    $summary['SKIPPED'] = @($checks | Where-Object Skipped).Count
    $incomplete = $native.Failure -or $summary.RESTRICTED -or $summary.PARTIAL -or $summary.UNAVAILABLE
    $status = if ($checks.Count -eq 1 -and -not $native.Failure) { $checks[0].Status }
        elseif ($incomplete -and ($summary.PASS -or $summary.WARN -or $summary.FAIL -or $summary.PARTIAL)) { 'PARTIAL' }
        elseif ($incomplete -and $summary.UNAVAILABLE) { 'UNAVAILABLE' }
        elseif ($incomplete) { 'RESTRICTED' }
        elseif ($summary.FAIL) { 'FAIL' }
        elseif ($summary.WARN) { 'WARN' }
        elseif ($summary.PASS) { 'PASS' }
        else { 'NOT APPLICABLE' }

    [pscustomobject]@{
        HostAlias = $HostAlias; Check = $Check; Status = $status
        Checks = $checks; Summary = [pscustomobject]$summary; Error = $native.Failure
    }
}
