function ConvertTo-RemoteNetworkDestination {
    param([string]$Destination)

    if ($Destination -match '[\s\p{C}%\[\]]' -or $Destination.Length -gt 254) {
        throw 'Enter a hostname or an unbracketed IPv4 or IPv6 address without a scope or port.'
    }
    $address = $null
    if ([Net.IPAddress]::TryParse($Destination, [ref]$address)) {
        if ($address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and $address.ToString() -cne $Destination) {
            throw 'Use four decimal octets for an IPv4 address.'
        }
        return @{ Value = $address.ToString(); Literal = $true }
    }

    try { $ascii = (New-Object Globalization.IdnMapping).GetAscii($Destination) }
    catch { throw 'Enter a valid hostname or IP address.' }
    $name = $ascii.TrimEnd('.')
    if ($name.Length -gt 253 -or $ascii.EndsWith('..') -or $name -cmatch '\A[0-9.]+\z' -or
        [Net.IPAddress]::TryParse($name, [ref]$address)) {
        throw 'Enter a valid hostname or IP address.'
    }
    foreach ($label in $name.Split('.')) {
        if ($label -cnotmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z') {
            throw 'Enter a valid hostname or IP address.'
        }
    }
    @{ Value = $ascii; Literal = $false }
}

function Get-RemoteNetworkDiagnostics {
    <#
    .SYNOPSIS
        Runs on-demand network diagnostics from an existing Ubuntu SSH target.
    .DESCRIPTION
        Quick collects interfaces and routes, with optional hostname resolution
        and TCP testing. Direct callers supply inputs and use batch SSH by default.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')]
        [string]$HostAlias,
        [ValidateSet('Quick', 'Interfaces', 'DNS', 'TCP', 'Listeners')]
        [string]$Check = 'Quick',
        [string]$Destination,
        [string]$Port,
        [switch]$PrepareAuthentication
    )

    $Check = @('Quick', 'Interfaces', 'DNS', 'TCP', 'Listeners') -eq $Check | Select-Object -First 1
    $endpoint = @{ Value = $null; Literal = $false }
    $number = $null
    $hasPort = $PSBoundParameters.ContainsKey('Port')
    try {
        if ($hasPort) {
            $parsed = 0
            if ($Port -cnotmatch '\A[0-9]{1,5}\z' -or -not [int]::TryParse($Port, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 65535) {
                throw 'Enter a whole TCP port from 1 to 65535.'
            }
            $number = $parsed
        }
        if ($Destination) { $endpoint = ConvertTo-RemoteNetworkDestination $Destination }
        if ($Check -in @('DNS', 'TCP') -and -not $endpoint.Value) { throw 'Enter a destination.' }
        if ($Check -eq 'DNS' -and $endpoint.Literal) { throw 'DNS Lookup requires a hostname.' }
        if ($Check -in @('TCP', 'Listeners') -and -not $hasPort) { throw 'Enter a TCP port.' }
        if ($Check -eq 'Quick' -and $hasPort -and -not $endpoint.Value) { throw 'Enter a destination to test a TCP port.' }
        if (($hasPort -and $Check -in @('DNS', 'Interfaces')) -or ($Destination -and $Check -in @('Interfaces', 'Listeners'))) {
            throw 'This check does not use the supplied destination or port.'
        }
    }
    catch {
        return [pscustomobject]@{
            HostAlias = $HostAlias; Check = $Check; Destination = $Destination; Port = $Port
            Status = 'InvalidInput'; Success = $false; TransportStatus = 'NotRun'
            Reason = $_.Exception.Message; Sections = @()
        }
    }

    $expected = if ($Check -eq 'Quick') { 'Interfaces', 'DNS', 'TCP' } else { $Check }
    $records = @{}
    if ($Check -eq 'Quick') {
        if (-not $endpoint.Value) { $records.DNS = @{ Status = 'Skipped'; Reason = 'No destination was supplied.' } }
        elseif ($endpoint.Literal) { $records.DNS = @{ Status = 'NotApplicable'; Reason = 'Destination is an IP literal.' } }
        if (-not $hasPort) { $records.TCP = @{ Status = 'Skipped'; Reason = 'No TCP port was supplied.' } }
    }
    $remoteChecks = @($expected | Where-Object { -not $records.ContainsKey($_) })
    $invalid = @{}
    $transport = $null
    $reason = $null
    $states = @('OK', 'Partial', 'NoResult', 'ResolutionError', 'ResolutionFailed', 'Refused',
        'TimedOut', 'ConnectionError', 'NoMatch', 'ToolUnavailable', 'Restricted', 'ExecutionError',
        'MalformedOutput', 'Unavailable')
    try {
        $worker = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'NetworkDiagnostics/RemoteNetworkDiagnostics.py'))
        $options = @{ Check = $Check; Destination = $endpoint.Value; Port = $number; Literal = $endpoint.Literal }
        $input64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($options | ConvertTo-Json -Compress)))
        $scriptText = "command -v python3 >/dev/null || exit 127`npython3 -I -B - $input64 <<'DEVOPS_NETWORK_PY'`n$worker`nDEVOPS_NETWORK_PY"
        $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText.Replace("`r`n", "`n").Replace("`r", "`n")))
        $command = "timeout --kill-after=2s 25s bash -c 'command -v base64 >/dev/null || exit 127; source <(printf %s $payload | base64 -d)'"
        $response = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -LogInspection `
            -PrepareAuthentication:$PrepareAuthentication -BatchMode:(-not $PrepareAuthentication)
        if (-not $response.Success) {
            $transport = switch ($response.ExitCode) {
                255 { 'SSHFailed' }
                { $_ -in 124, 137 } { 'TimedOut' }
                127 { 'ToolUnavailable' }
                default { 'ExecutionError' }
            }
            $reason = switch ($transport) {
                SSHFailed { 'SSH connection or authentication failed. Check the SSH profile and server.' }
                TimedOut { 'Remote diagnostics reached the 25-second collection limit.' }
                ToolUnavailable { 'Ubuntu needs Bash, GNU timeout and base64, and Python 3.' }
                default { "Remote diagnostics failed (exit $($response.ExitCode))." }
            }
        }
        foreach ($line in ($response.Output -split '\r?\n')) {
            if (-not $line.StartsWith('DEVOPS_NET ', [StringComparison]::Ordinal)) { continue }
            try { $record = ConvertFrom-Json -InputObject $line.Substring(11) -ErrorAction Stop }
            catch { continue }
            $name = $record.Check
            if ($name -isnot [string] -or $name -cnotin $remoteChecks) { continue }
            if ($records.ContainsKey($name) -or $record.Status -isnot [string] -or $record.Status -cnotin $states -or
                $record.Observations -isnot [pscustomobject] -or
                ($record.Status -ne 'OK' -and [string]::IsNullOrWhiteSpace($record.Reason))) { $invalid[$name] = $true }
            if ($record.Status -in @('OK', 'NoMatch', 'Partial')) {
                $data = $record.Observations
                $usable = switch ($name) {
                    DNS { $data.Addresses -is [array] -and $data.Addresses.Count -gt 0 }
                    TCP { $data.Tested.Address -is [string] -and $data.Tested.Port -eq $number -and $data.Tested.Family -in @(4, 6) }
                    Interfaces { $null -ne $data.Interfaces -and $null -ne $data.IPv4Routes -and $null -ne $data.IPv6Routes }
                    Listeners { $null -ne $data.IPv4 -and $null -ne $data.IPv6 }
                }
                if (-not $usable) { $invalid[$name] = $true }
            }
            $records[$name] = $record
        }
    }
    catch {
        if (-not $transport) {
            $transport = 'ExecutionError'
            $reason = if ($_.Exception.Message -eq 'OpenSSH client was not found.') { $_.Exception.Message }
                else { 'Network diagnostics could not be started or completed.' }
        }
    }

    $sections = @(foreach ($name in $expected) {
        $record = $records[$name]
        if (-not $record -or $invalid[$name]) {
            $record = if ($transport -and -not $invalid[$name]) { @{ Status = $transport; Reason = $reason } }
                else { @{ Status = 'MalformedOutput'; Reason = 'The collector returned no valid record for this check.' } }
        }
        [pscustomobject]@{
            Check = $name; HostAlias = $HostAlias; Status = $record.Status; Reason = $record.Reason
            Destination = $(if ($name -in @('DNS', 'TCP')) { $endpoint.Value })
            Port = $(if ($name -in @('TCP', 'Listeners')) { $number })
            Observations = $record.Observations
        }
    })
    $status = if ($Check -ne 'Quick') { $sections[0].Status }
        else {
            $unavailable = @('SSHFailed', 'ToolUnavailable', 'Restricted', 'ExecutionError', 'MalformedOutput', 'Unavailable')
            $observed = @($sections | Where-Object { $_.Status -notin ($unavailable + @('Skipped', 'NotApplicable')) })
            if ($transport -and -not @($remoteChecks | Where-Object { $records.ContainsKey($_) -and -not $invalid[$_] }).Count) { $transport }
            elseif ($transport -or @($sections | Where-Object { $_.Status -in ($unavailable + @('Partial')) }).Count) {
                if ($observed.Count) { 'Partial' } else { 'Unavailable' }
            }
            elseif (@($observed | Where-Object Status -ne 'OK').Count) { 'Findings' }
            else { 'OK' }
        }
    if (-not $reason -and $status -ne 'OK') {
        $reason = if ($Check -eq 'Quick') { 'See the section results for incomplete checks or connection findings.' }
            else { $sections[0].Reason }
    }
    [pscustomobject]@{
        HostAlias = $HostAlias; Check = $Check; Destination = $endpoint.Value; Port = $number
        Status = $status; Success = ($status -eq 'OK' -and -not $transport)
        TransportStatus = $(if ($transport) { $transport } else { 'OK' })
        Reason = $reason; Sections = $sections
    }
}
