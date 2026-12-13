function Get-RemoteLog {
    <#
    .SYNOPSIS
        Collects bounded Ubuntu journal entries.
    .DESCRIPTION
        Defaults to 50 entries over 24 hours. Boot defaults to the whole selected
        boot. Custom timestamps use yyyy-MM-ddTHH:mm:ssZ. Priority includes more
        severe entries. Keyword filters messages literally. Sudo requires prior
        caller approval and an interactive terminal.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [ValidateSet('System','Service','Boot','Kernel','Authentication','Errors','Search')][string]$Category = 'System',
        [ValidatePattern('\A(?:[a-zA-Z0-9:_.@-]|\\x[0-9a-fA-F]{2}){1,255}\z')][string]$ServiceName,
        [ValidateSet('1h','6h','24h','7d','CurrentBoot','Custom')][string]$TimeRange = '24h',
        [string]$SinceUtc,
        [string]$UntilUtc,
        [ValidateSet('Current','Previous')][string]$Boot = 'Current',
        [ValidateSet('Emergency','Alert','Critical','Error','Warning','Notice','Info','Debug')][string]$Priority,
        [ValidateRange(1,500)][int]$Limit = 50,
        [ValidateLength(1,256)][string]$Keyword,
        [switch]$PrepareAuthentication,
        [switch]$Sudo
    )
    if ($Category -eq 'Service' -and (-not $ServiceName -or $ServiceName.StartsWith('-'))) { throw 'Enter a valid systemd service name.' }
    if ($Category -eq 'Search' -and [string]::IsNullOrWhiteSpace($Keyword)) { throw 'A search keyword is required.' }
    if ($Category -eq 'Errors' -and -not $Priority) { $Priority = 'Error' }
    if ($Category -eq 'Boot' -and $Boot -eq 'Previous' -and $TimeRange -eq 'CurrentBoot') { throw 'Previous boot conflicts with the current boot range.' }

    $filters = @()
    $scope = $TimeRange
    if ($TimeRange -eq 'Custom') {
        $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        $start = [DateTime]::MinValue
        $end = [DateTime]::MinValue
        $culture = [Globalization.CultureInfo]::InvariantCulture
        if (-not [DateTime]::TryParseExact($SinceUtc, $format, $culture, 'None', [ref]$start) -or
            -not [DateTime]::TryParseExact($UntilUtc, $format, $culture, 'None', [ref]$end) -or $start -ge $end) {
            throw 'Enter an increasing UTC range using yyyy-MM-ddTHH:mm:ssZ.'
        }
        $filters += "--since='$SinceUtc'", "--until='$UntilUtc'"
        $scope = "$SinceUtc to $UntilUtc"
    }
    elseif ($SinceUtc -or $UntilUtc) { throw 'Custom timestamps require -TimeRange Custom.' }
    elseif ($TimeRange -eq 'CurrentBoot') {
        if ($Category -ne 'Boot') { $filters += '--boot=0' }
    }
    elseif ($Category -ne 'Boot' -or $PSBoundParameters.ContainsKey('TimeRange')) {
        $filters += "--since='$TimeRange ago'"
    }
    if ($Category -eq 'Boot') {
        $offset = if ($Boot -eq 'Previous') { -1 } else { 0 }
        $scope = if ($filters.Count) { "$Boot boot ($scope)" } else { "$Boot boot" }
        $filters += "--boot=$offset"
    }
    if ($Priority) {
        $levels = @('emergency','alert','critical','error','warning','notice','info','debug')
        $filters += "--priority=$([array]::IndexOf($levels, $Priority.ToLowerInvariant()))"
    }

    $command = "journal $Category $($filters -join ' ')"
    switch ($Category) {
        Service {
            if ($ServiceName -cnotmatch '\.service$') { $ServiceName += '.service' }
            if ($ServiceName.Length -gt 255) { throw 'Systemd service name is too long.' }
            $command = "if service_exists '$ServiceName'; then $command --unit='$ServiceName'; fi"
        }
        Kernel { $command += ' _TRANSPORT=kernel' }
        Authentication { $command += ' ' + (Get-RemoteSSHJournalMatches) + ' + SYSLOG_FACILITY=4 + SYSLOG_FACILITY=10 + SYSLOG_IDENTIFIER=sudo' }
    }
    $sample = if ($Keyword) { 500 } else { $Limit }
    $options = @{
        HostAlias = $HostAlias; Commands = @($command); Sample = $sample; Sudo = $Sudo
        PrepareAuthentication = $PrepareAuthentication
    }
    $native = Invoke-RemoteLogInspection @options
    ConvertFrom-RemoteLogCheck $HostAlias $Category $native.Frames[$Category] $scope $Limit $sample $native.Failure -Keyword $Keyword
}

function Get-RemoteLogScan {
    <#
    .SYNOPSIS
        Runs seven read-only checks over one SSH connection.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z')][string]$HostAlias,
        [ValidateRange(1,500)][int]$Limit = 50,
        [switch]$PrepareAuthentication,
        [switch]$Sudo
    )
    $commands = @(
        "journal Critical --since='24h ago' --priority=2"
        "journal Errors --since='24h ago' --priority=3"
        'query FailedServices unit systemctl --no-pager --no-legend --plain --full list-units --type=service --state=failed'
        "journal ServiceErrors --since='24h ago' --priority=3"
        "journal Kernel --since='24h ago' --priority=3 _TRANSPORT=kernel"
        "journal Authentication --since='24h ago' $(Get-RemoteSSHJournalMatches)"
        "journal Boot --since='24h ago' --boot=0 --priority=3"
    )
    $sample = 500
    $native = Invoke-RemoteLogInspection -HostAlias $HostAlias -Commands $commands -Sample $sample -Sudo:$Sudo -PrepareAuthentication:$PrepareAuthentication
    $checks = @(foreach ($category in @('Critical','Errors','FailedServices','ServiceErrors','Kernel','Authentication','Boot')) {
        $scope = switch ($category) {
            FailedServices { 'Current systemd state' }
            Boot { 'Last 24 hours, current boot' }
            default { 'Last 24 hours' }
        }
        ConvertFrom-RemoteLogCheck $HostAlias $category $native.Frames[$category] $scope $Limit $sample $native.Failure -Scan
    })
    $summary = @{}
    foreach ($status in @('PASS','WARN','FAIL','RESTRICTED','PARTIAL','UNAVAILABLE')) {
        $summary[$status] = @($checks | Where-Object Status -eq $status).Count
    }
    $overall = if ($summary.FAIL -or $native.Failure) { 'FAIL' } elseif ($summary.RESTRICTED -or $summary.PARTIAL -or $summary.UNAVAILABLE) {
        'PARTIAL'
    } elseif ($summary.WARN) { 'WARN' } else { 'PASS' }
    [pscustomobject]@{
        HostAlias = $HostAlias; TimeRange = 'Last 24 hours'; Status = $overall
        Success = $overall -in @('PASS','WARN'); Checks = $checks; Summary = $summary
        Recommendations = @($checks.Recommendations | Where-Object { $_ } | Select-Object -Unique)
        Error = $native.Failure
    }
}

function Get-RemoteSSHJournalMatches {
    '_SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + SYSLOG_IDENTIFIER=sshd + SYSLOG_IDENTIFIER=sshd-session + SYSLOG_IDENTIFIER=sshd-auth'
}

function Invoke-RemoteLogInspection {
    param([string]$HostAlias, [string[]]$Commands, [int]$Sample, [switch]$Sudo,
        [switch]$PrepareAuthentication, [switch]$WithoutJournalWorker)
    $frames = @{}
    $failure = $null
    try {
        $scriptParts = @()
        if (-not $WithoutJournalWorker) {
            $scriptParts += "sample_limit=$($Sample + 1)"
            if ($Sudo) {
                $scriptParts += 'privileged=yes', 'query_timeout=45s',
                    'journal_command=(sudo -p DEVOPS_SUDO_PASSWORD: -- /usr/bin/journalctl)'
            }
            else { $scriptParts += 'privileged=no', 'query_timeout=10s', 'journal_command=(journalctl)' }
            $scriptParts += Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'Logs/RemoteLogInspection.sh')
        }
        elseif ($Sudo) { $scriptParts += 'stty -echo opost onlcr -ocrnl 2>/dev/null || exit 70' }
        $scriptText = (($scriptParts + $Commands + "printf '\nDEVOPS_LOG_END\n'") -join "`n").Replace("`r", '')
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText))
        # Source the decoded code from its own descriptor, leaving SSH stdin free.
        $command = "timeout --foreground --kill-after=3s 120s bash -c 'source <(printf %s $encoded | base64 -d)'"
        $options = @{
            HostAlias = $HostAlias; Command = $command; LogInspection = $true; LogInspectionSudo = $Sudo
            BatchMode = -not ($PrepareAuthentication -or $Sudo); PrepareAuthentication = $PrepareAuthentication
        }
        $response = Invoke-SSHCommand @options
        if (-not $response.Success) {
            $failure = if ($response.ExitCode -eq 255) { 'SSH connection or authentication failed.' } elseif ($response.ExitCode -eq 124) {
                'Remote inspection reached its time limit.'
            } else { "Remote inspection failed (exit $($response.ExitCode))." }
        }
        $complete = $false
        $invalid = @{}
        foreach ($line in ($response.Output -split "\r?\n")) {
            if ($line -ceq 'DEVOPS_LOG_END') { $complete = $true; continue }
            if ($line -cmatch '\ADEVOPS_LOG ([A-Za-z]+) (OK|FAIL|PARTIAL|ACCESSPARTIAL|RESTRICTED|UNAVAILABLE|MISSING) ([01])(?: ([A-Za-z0-9+/=]*))?\z') {
                $name = $Matches[1]
                $state = $Matches[2]
                $limited = $Matches[3] -eq '1'
                $data = [string]$Matches[4]
                if ($frames.ContainsKey($name)) { $invalid[$name] = $true; continue }
                try {
                    if ($data.Length -gt 699056) { throw 'Oversized frame.' }
                    $body = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($data))
                    $frames[$name] = @{ State = $state; Limited = $limited; Body = $body }
                }
                catch { $invalid[$name] = $true }
            }
        }
        foreach ($name in $invalid.Keys) { $frames.Remove($name); $failure = 'Remote inspection returned invalid or duplicate result frames.' }
        if (-not $complete -and -not $failure) { $failure = 'Remote inspection did not return a completion marker.' }
    }
    catch { $failure = 'SSH inspection could not be started or completed.' }
    @{ Frames = $frames; Failure = $failure }
}

function ConvertFrom-RemoteLogCheck {
    param([string]$HostAlias, [string]$Category, [hashtable]$Frame, [string]$TimeRange,
        [int]$Limit, [int]$Sample, [string]$Failure, [string]$Keyword, [switch]$Scan)
    $names = @{
        Critical = 'Critical System Errors'; Errors = 'System Errors'; FailedServices = 'Failed Services'
        ServiceErrors = 'Service Errors'; Kernel = 'Kernel Logs'; Authentication = 'SSH Authentication'
        Boot = 'Boot Logs'; Service = 'Service Logs'; System = 'System Logs'; Search = 'Log Search'
    }
    $name = $names[$Category]
    if ($Scan -and $Category -eq 'Kernel') { $name = 'Kernel Errors' }
    if ($Scan -and $Category -eq 'Boot') { $name = 'Boot Errors' }
    $state = if ($Frame) { $Frame.State } else { 'FAIL' }
    $issue = 'None'
    $permission = 'Unknown'
    if ($state -eq 'ACCESSPARTIAL') { $state = 'PARTIAL'; $permission = 'Partial' }
    $exact = $false
    $truncated = $false
    $entries = @()
    $count = 0
    $inspected = 0
    $errorText = $null
    $recommendations = @()
    if ($state -in @('OK','PARTIAL')) {
        $parsed = @()
        $bad = $false
        $lines = @($Frame.Body -split "\n" | Where-Object { $_.Trim() })
        $inspected = [Math]::Min($lines.Count, $Sample)
        $exact = $state -eq 'OK' -and $lines.Count -le $Sample
        $truncated = [bool]$Frame.Limited -or $lines.Count -gt $Sample
        for ($i = 0; $i -lt $inspected; $i++) {
            $line = $lines[$i]
            if ($Category -eq 'FailedServices') {
                if ($line -match '^\s*([^\s]+\.service)\s+\S+\s+failed\s+\S+\s*(.*)$') {
                    $parsed += [pscustomobject]@{ Service = $Matches[1]; Message = $Matches[2]; State = 'failed' }
                } elseif (-not $Frame.Limited -or $i -lt $lines.Count - 1) { $bad = $true }
                continue
            }
            try {
                $record = ConvertFrom-Json -InputObject $line -ErrorAction Stop
                [long]$micros = 0
                if (-not [long]::TryParse([string]$record.__REALTIME_TIMESTAMP, [ref]$micros) -or $micros -lt 0) { throw 'Invalid timestamp.' }
                $stamp = [DateTimeOffset]::FromUnixTimeMilliseconds([long][Math]::Floor($micros / 1000.0)).UtcDateTime
                $messageText = $record.MESSAGE
                if ($messageText -is [array] -and @($messageText | Where-Object { $_ -isnot [int] -or $_ -lt 0 -or $_ -gt 255 }).Count -eq 0) {
                    $messageText = [Text.Encoding]::UTF8.GetString([byte[]]$messageText)
                }
                $messageAvailable = $messageText -is [string]
                if (-not $messageAvailable) { $messageText = '[Message omitted by journalctl]' }
                $sshRecord = $Scan -or $record._SYSTEMD_UNIT -in @('ssh.service','sshd.service') -or
                    $record.SYSLOG_IDENTIFIER -in @('sshd','sshd-session','sshd-auth')
                $authFailure = $Category -eq 'Authentication' -and $sshRecord -and $messageAvailable -and
                    $messageText -match '^(?:Failed (?:password|publickey|keyboard-interactive(?:/pam)?|none) for |Invalid user \S+ from |error: PAM: Authentication failure for |pam_unix\(sshd:auth\): authentication failure\b|error: maximum authentication attempts exceeded\b)'
                if (-not $messageAvailable -and ($Keyword -or ($Scan -and $Category -eq 'Authentication'))) { $exact = $false; $state = 'PARTIAL' }
                if ($Keyword -and (-not $messageAvailable -or $messageText.IndexOf($Keyword, [StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
                if ($Scan -and $Category -eq 'Authentication' -and -not $authFailure) { continue }
                if ($Category -eq 'ServiceErrors' -and $record._SYSTEMD_UNIT -notlike '*.service') { continue }
                $parsed += [pscustomobject]@{
                    TimestampUtc = $stamp; Priority = $record.PRIORITY; Service = $record._SYSTEMD_UNIT
                    Identifier = $record.SYSLOG_IDENTIFIER; Transport = $record._TRANSPORT
                    Message = $messageText; MessageAvailable = $messageAvailable; AuthenticationFailure = $authFailure
                }
            }
            catch { if (-not $Frame.Limited -or $i -lt $lines.Count - 1) { $bad = $true } }
        }
        $count = $parsed.Count
        $entries = @($parsed | Select-Object -First $Limit)
        $truncated = $truncated -or $count -gt $Limit
        if ($bad) {
            $state = if ($parsed.Count) { 'PARTIAL' } else { 'FAIL' }
            $exact = $false
            $errorText = 'Unexpected remote output.'
        }
        if ($Scan -and $count) {
            $issue = if ($Category -eq 'FailedServices') { 'CurrentFailure' } else { 'HistoricalIssue' }
            $recommendations += "Review $name."
        }
        if ($state -eq 'OK') {
            $state = if ($issue -eq 'CurrentFailure') { 'FAIL' } elseif ($issue -eq 'HistoricalIssue') { 'WARN' }
                elseif (-not $exact -and ($Scan -or $Keyword)) { 'PARTIAL' } else { 'PASS' }
            $permission = 'Accessible'
        }
    }
    if ($Failure -and $state -in @('PASS','WARN')) {
        $state = 'PARTIAL'
        $exact = $false
        $errorText = $Failure
    }
    if ($state -eq 'RESTRICTED') {
        $permission = 'Restricted'
        $recommendations += "Check permissions for $name."
    }
    $message = switch ($state) {
        PASS { 'Inspection completed in the available scope.' }
        WARN { 'Historical events matched. Review their context.' }
        FAIL {
            if ($issue -eq 'CurrentFailure') { 'Systemd reports currently failed services.' }
            else { if (-not $errorText) { $errorText = $Failure }; if (-not $errorText) { $errorText = 'Remote query failed.' }; $errorText }
        }
        RESTRICTED { 'The required journal access or sudo authorization was unavailable.' }
        PARTIAL { 'Only part of the requested scope could be inspected.' }
        UNAVAILABLE {
            if ($Category -eq 'Boot') { 'Requested boot history or journal capability is unavailable.' }
            else { 'Required source, history or journal option is unavailable.' }
        }
        MISSING { $state = 'UNAVAILABLE'; 'Systemd reports that the requested service was not found.' }
    }
    if ($state -eq 'UNAVAILABLE') { $recommendations += "Check source availability and history for $name." }
    if ($state -eq 'PARTIAL') { $recommendations += "Review coverage for $name." }
    if ($errorText -and $issue -eq 'None') { $recommendations += "Check the inspection failure for $name." }
    [pscustomobject]@{
        HostAlias = $HostAlias; CheckName = $name; Category = $Category; Status = $state
        Success = $state -in @('PASS','WARN'); TimeRange = $TimeRange
        Count = $count; CountIsExact = $exact; Entries = $entries; IsTruncated = [bool]$truncated
        InspectedCount = $inspected; SampleLimit = $Sample
        PermissionStatus = $permission; Issue = $issue; Message = $message
        Recommendations = $recommendations; Error = $errorText
    }
}
