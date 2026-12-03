function Test-RemoteServerHealthRecord {
    param($Record)

    if ($Record.Status -isnot [string] -or $Record.Status -cnotin @('OK', 'Partial', 'Unavailable') -or
        $Record.Measurements -isnot [pscustomobject] -or $Record.Issues -isnot [array] -or
        @($Record.Issues | Where-Object { $_ -isnot [string] }).Count) { return $false }

    $measurements = $Record.Measurements
    $fields = @($measurements)
    if ($Record.Check -eq 'Storage' -and @($measurements.PSObject.Properties).Count -ne 0) {
        if ($measurements.Filesystems -isnot [array] -or -not $measurements.Filesystems.Count) { return $false }
        $fields = $measurements.Filesystems
        foreach ($row in $fields) {
            if ($row -isnot [pscustomobject] -or $row.MountPoint -isnot [string] -or
                -not $row.MountPoint.StartsWith('/') -or $row.InodeStatus -cnotin @('OK', 'Unsupported', 'Unavailable')) { return $false }
        }
    }

    foreach ($object in $fields) {
        foreach ($property in $object.PSObject.Properties) {
            if ($property.Name -match 'Bytes$|Percent$|Seconds$|Inodes$|^Load|^LogicalCPUs$|^MountId$') {
                $value = $property.Value
                if (($value -isnot [int] -and $value -isnot [long] -and $value -isnot [double] -and
                        $value -isnot [decimal]) -or $value -lt 0) { return $false }
            }
        }
    }
    if ($Record.Status -ne 'OK') { return ($Record.Issues.Count -gt 0) }
    if ($Record.Issues.Count) { return $false }

    $required = switch ($Record.Check) {
        Identity { 'Hostname', 'OS', 'Uptime' }
        CPU { 'LogicalCPUs', 'UtilizationPercent', 'SampleSeconds', 'Load1Minute', 'Load5Minutes', 'Load15Minutes' }
        Memory { 'MemoryTotalBytes', 'MemoryAvailableBytes', 'SwapStatus', 'SwapTotalBytes', 'SwapUsedBytes' }
        Storage { 'MountPoint', 'MountId', 'TotalBytes', 'UsedBytes', 'AvailableBytes', 'UsagePercent', 'TotalInodes', 'UsedInodes', 'AvailableInodes' }
    }
    foreach ($object in $fields) {
        foreach ($name in $required) {
            if ($null -eq $object.PSObject.Properties[$name] -or $null -eq $object.$name) { return $false }
        }
    }
    return $true
}

function Get-RemoteServerHealth {
    <#
    .SYNOPSIS
        Collects read-only Ubuntu health measurements through an existing SSH alias.
    .DESCRIPTION
        Quick collects identity, CPU, memory, and storage in one SSH command.
        Results include per-section collection status and numeric measurements.
        The default uses batch SSH. Interactive CLI callers opt in to authentication prompts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')]
        [string]$HostAlias,
        [ValidateSet('Quick', 'CPU', 'Memory', 'Storage')]
        [string]$Check = 'Quick',
        [switch]$PrepareAuthentication
    )

    # Use canonical spelling as a fixed worker argument.
    $Check = @('Quick', 'CPU', 'Memory', 'Storage') -eq $Check | Select-Object -First 1
    $expected = if ($Check -eq 'Quick') { 'Identity', 'CPU', 'Memory', 'Storage' } else { $Check }
    $records = @{}
    $invalid = @{}
    $message = $null
    try {
        $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ServerHealth/RemoteServerHealth.py'))
        $scriptText = (Get-RemoteSystemFactsScript) + "`n" + @'
command -v python3 >/dev/null || exit 127
if [ "$1" = Quick ]; then
    export DEVOPS_HEALTH_HOSTNAME="$(system_hostname 2>/dev/null)"
    export DEVOPS_HEALTH_OS="$(system_os 2>/dev/null)"
    export DEVOPS_HEALTH_UPTIME="$(system_uptime 2>/dev/null)"
fi
if [ "$1" = Quick ] || [ "$1" = CPU ]; then
    export DEVOPS_HEALTH_CPU_COUNT="$(system_cpu_count 2>/dev/null)"
fi
'@
        $scriptText += "`npython3 -B - $Check <<'DEVOPS_HEALTH_PY'`n$worker`nDEVOPS_HEALTH_PY"
        $scriptText = $scriptText.Replace("`r`n", "`n").Replace("`r", "`n")
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText))
        $command = "timeout --kill-after=2s 20s bash -c 'command -v base64 >/dev/null || exit 127; source <(printf %s $encoded | base64 -d)' bash $Check"
        $response = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection `
            -BatchMode:(-not $PrepareAuthentication) -PrepareAuthentication:$PrepareAuthentication
        if (-not $response.Success) {
            $message = switch ($response.ExitCode) {
                255 { 'SSH connection or authentication failed.' }
                { $_ -in 124, 137 } { 'Remote health collection reached its time limit.' }
                127 { 'Required remote tooling (Bash, timeout, base64, or Python 3) is unavailable.' }
                default { "Remote health collection failed (exit $($response.ExitCode))." }
            }
        }

        foreach ($line in ($response.Output -split '\r?\n')) {
            if (-not $line.StartsWith('DEVOPS_HEALTH ', [StringComparison]::Ordinal)) { continue }
            try { $record = ConvertFrom-Json -InputObject $line.Substring(14) -ErrorAction Stop }
            catch { continue }
            if ($record.Check -isnot [string] -or $record.Check -cnotin $expected) { continue }
            try { $valid = Test-RemoteServerHealthRecord $record }
            catch { $valid = $false }
            if ($records.ContainsKey($record.Check) -or -not $valid) {
                $invalid[$record.Check] = $true
            }
            $records[$record.Check] = $record
        }
    }
    catch {
        if ($_.Exception.Message -eq 'OpenSSH client was not found.') { $message = $_.Exception.Message }
        elseif (-not $message) { $message = 'Health collection could not be started or completed.' }
    }

    $sections = @(foreach ($name in $expected) {
        if ($records.ContainsKey($name) -and -not $invalid[$name]) { $records[$name] }
        else {
            [pscustomobject]@{
                Check = $name; Status = 'Unavailable'; Measurements = [pscustomobject]@{}
                Issues = @('Remote collector returned no valid record for this check.')
            }
        }
    })
    $status = if (@($sections | Where-Object Status -ne 'Unavailable').Count -eq 0) { 'Unavailable' }
        elseif ($message -or @($sections | Where-Object Status -ne 'OK').Count) { 'Partial' }
        else { 'OK' }

    [pscustomobject]@{
        HostAlias = $HostAlias
        Check = $Check
        Status = $status
        Success = $status -eq 'OK'
        Sections = $sections
        Message = $message
    }
}
