function ConvertTo-RemoteProcessId {
    param([string]$ProcessId, [switch]$ForStop)
    $number = 0
    if ($ProcessId -cnotmatch '\A[1-9][0-9]*\z' -or -not [int]::TryParse($ProcessId, [ref]$number)) {
        throw 'Enter one positive integer PID.'
    }
    if ($ForStop -and $number -eq 1) { throw 'Stopping PID 1 is blocked.' }
    return $number
}

function Invoke-RemoteProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [ValidateSet('List','Inspect','Stop')][string]$Operation = 'List',
        [string]$ProcessId,
        [string]$Identity,
        [switch]$PrepareAuthentication
    )
    $arguments = $Operation
    if ($Operation -ne 'List') {
        $number = ConvertTo-RemoteProcessId $ProcessId -ForStop:($Operation -eq 'Stop')
        $arguments += " $number"
    }
    if ($Operation -eq 'Stop') {
        if ($Identity -cnotmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[0-9]+\z') {
            throw 'Process identity cannot be verified. No signal sent.'
        }
        $arguments += " $Identity"
    }
    $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Processes/RemoteProcess.py')).TrimStart([char]0xfeff)
    $script = "command -v python3 >/dev/null || exit 127`npython3 - $arguments <<'DEVOPS_PROCESS_PY'`n$worker`nDEVOPS_PROCESS_PY"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script.Replace("`r`n", "`n")))
    $command = "timeout 15s bash -c 'source <(printf %s $encoded | base64 -d)'"
    $native = $null
    try {
        $native = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection `
            -PrepareAuthentication:$PrepareAuthentication -BatchMode:(-not $PrepareAuthentication)
        if ($native.ExitCode -eq 255) { throw 'SSH connection or authentication failed; stop outcome is unverified.' }
        if ($native.ExitCode -eq 127) { throw 'Required remote python3, bash, base64 or timeout tool is unavailable.' }
        if (-not $native.Success) { throw "Remote command failed (exit $($native.ExitCode)); stop outcome is unverified." }
        $result = ConvertFrom-Json -InputObject $native.Output -ErrorAction Stop
        if ($result.Status -notin @('OK','Missing','IdentityChanged','Unavailable','PermissionDenied','Unknown','Exited','StillRunning')) {
            throw 'Malformed remote process output.'
        }
        if ($result.Status -eq 'OK') {
            if ($Operation -eq 'Stop') { throw 'Malformed stop result.' }
            if ($null -eq $result.Rows) { throw 'Malformed remote process rows.' }
            foreach ($row in $result.Rows) {
                if ($row.PID -isnot [int] -or $row.PID -le 0 -or $row.ParentPID -isnot [int] -or
                    $row.CPU -isnot [ValueType] -or $row.Memory -isnot [ValueType] -or
                    $row.ElapsedSeconds -isnot [ValueType] -or [string]::IsNullOrWhiteSpace($row.Name) -or
                    [string]::IsNullOrWhiteSpace($row.Owner) -or [string]::IsNullOrWhiteSpace($row.State)) {
                    throw 'Malformed remote process rows.'
                }
            }
            if ($Operation -eq 'Inspect' -and (@($result.Rows).Count -ne 1 -or $result.Rows[0].PID -ne $number -or
                $result.Identity -cnotmatch '\A[0-9a-f-]{36}:[0-9]+\z')) { throw 'Malformed process identity output.' }
        }
        if ($Operation -eq 'Stop' -and $result.Status -in @('OK','Exited','StillRunning') -and
            ($result.Status -eq 'OK' -or $result.SignalDelivered -ne $true)) { throw 'Malformed stop verification output.' }
    }
    catch {
        $result = [pscustomobject]@{ Status = 'Unknown'; Message = 'SSH execution failed or OpenSSH is unavailable; stop outcome is unverified.' }
        if ($native -and $native.Success) { $result.Message = 'Malformed remote process output; stop outcome is unverified.' }
        # Only fixed diagnostics are displayed; native stderr may contain sensitive data.
        if ($native -and $native.ExitCode -ne 0) {
            $result.Message = if ($native.ExitCode -eq 255) { 'SSH connection or authentication failed; stop outcome is unverified.' }
                elseif ($native.ExitCode -eq 127) { 'Required remote tooling is unavailable.' }
                else { "Remote command failed (exit $($native.ExitCode)); stop outcome is unverified." }
        }
    }
    $result | Add-Member NoteProperty HostAlias $HostAlias -Force
    return $result
}

function Find-RemoteProcess {
    param([object[]]$Rows, [string]$Term)
    if ([string]::IsNullOrWhiteSpace($Term)) { throw 'Enter a non-empty process name search term.' }
    $Rows | Where-Object { $_.Name.IndexOf($Term, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
}
