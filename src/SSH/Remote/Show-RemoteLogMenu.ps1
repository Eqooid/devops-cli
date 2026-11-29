function Show-RemoteLogMenu {
    $items = @('Quick Error Log Scan','View System Logs','View Service Logs','View Boot Logs',
        'View Kernel Logs','View Authentication Logs','View Recent Errors','Search Logs')
    $categories = @('','System','Service','Boot','Kernel','Authentication','Errors','Search')
    while ($true) {
        $choice = Show-Menu -Title 'REMOTE LOG MANAGEMENT' -Items $items
        if ($choice -eq 0) { return }
        Invoke-DevOpsAction {
            $target = (Read-Host 'SSH alias (Enter to cancel)').Trim()
            if (-not $target) { return }
            $options = @{ HostAlias = $target; PrepareAuthentication = $true }
            if ($choice -eq 1) {
                $operation = 'Get-RemoteLogScan'
            }
            else {
                $operation = 'Get-RemoteLog'
                $options.Category = $categories[$choice - 1]
                switch ($options.Category) {
                    Service {
                        $options.ServiceName = (Read-Host 'Systemd service name, e.g. ssh or worker@blue.service (Enter to cancel)').Trim()
                        if (-not $options.ServiceName) { return }
                    }
                    Boot {
                        $boot = Read-Host 'Boot (Enter = current, P = previous, /cancel = back)'
                        if ($boot -eq '/cancel') { return }
                        if ($boot -eq 'P') { $options.Boot = 'Previous' }
                        elseif ($boot) { throw 'Enter P for previous boot or press Enter for current boot.' }
                    }
                    Search {
                        $keyword = Read-Host 'Literal keyword (Enter to cancel)'
                        if ([string]::IsNullOrWhiteSpace($keyword)) { return }
                        $options.Keyword = $keyword
                    }
                }
                $defaultRange = if ($options.Category -eq 'Boot') { 'whole boot' } else { '24h' }
                $range = Read-Host "Time range (Enter = $defaultRange, 1h, 6h, 24h, 7d, CurrentBoot, Custom or /cancel)"
                if ($range -eq '/cancel') { return }
                if ($range) { $options.TimeRange = $range }
                if ($range -eq 'Custom') {
                    $options.SinceUtc = Read-Host 'Start UTC (yyyy-MM-ddTHH:mm:ssZ, Enter to cancel)'
                    if (-not $options.SinceUtc) { return }
                    $options.UntilUtc = Read-Host 'End UTC (yyyy-MM-ddTHH:mm:ssZ, Enter to cancel)'
                    if (-not $options.UntilUtc) { return }
                }
                if ($options.Category -in @('Errors','Kernel')) {
                    $defaultPriority = if ($options.Category -eq 'Errors') { 'Error' } else { 'all' }
                    $priority = Read-Host "Priority (Enter = $defaultPriority, Emergency, Alert, Critical, Error, Warning or /cancel). Includes more severe levels"
                    if ($priority -eq '/cancel') { return }
                    if ($priority) { $options.Priority = $priority }
                }
                $limitText = Read-Host 'Entry limit (Enter = 50, or enter 1-500, /cancel to go back)'
                if ($limitText -eq '/cancel') { return }
                if ($limitText) {
                    $limit = 0
                    if (-not [int]::TryParse($limitText, [ref]$limit) -or $limit -lt 1 -or $limit -gt 500) { throw 'Entry limit must be 1-500.' }
                    $options.Limit = $limit
                }
            }

            Write-DevOpsMessage 'Inspecting remote logs...'
            $result = & $operation @options
            Show-RemoteLogResult $result
            $checks = if ($choice -eq 1) { $result.Checks } else { @($result) }
            if (@($checks | Where-Object { $_.PermissionStatus -in @('Restricted','Partial') }).Count) {
                if ((Read-Host 'Retry journal inspection with sudo? Native Ubuntu authentication may be required [y/N]') -match '\A(?:y|yes)\z') {
                    $options.Sudo = $true
                    Write-DevOpsMessage 'Inspecting with sudo...'
                    Show-RemoteLogResult (& $operation @options)
                }
            }
        }
    }
}

function ConvertTo-RemoteLogDisplayText {
    param([string]$Text, [int]$Limit = 300)
    # Strip controls, including ESC, C1, bidi formatting and Unicode line separators.
    $text = $Text -replace '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', ' '
    if ($text.Length -gt $Limit) { return $text.Substring(0, $Limit) + '...' }
    return $text
}

function Show-RemoteLogResult {
    param($Result)
    Write-Host ("Host {0} | {1}" -f $Result.HostAlias, $Result.TimeRange)
    $scan = $null -ne $Result.Checks
    $checks = if ($scan) { $Result.Checks } else { @($Result) }
    foreach ($check in $checks) {
        $count = if ($check.CountIsExact) { [string]$check.Count } elseif ($check.InspectedCount) {
            "at least $($check.Count) in the inspected sample"
        } else { 'count unavailable' }
        $color = switch ($check.Status) { PASS { 'Green' } FAIL { 'Red' } default { 'Yellow' } }
        Write-Host ("[{0}] {1} | {2}" -f $check.Status, $check.CheckName, $count) -ForegroundColor $color
        Write-Host $check.Message
        if ($check.IsTruncated) { Write-Host 'The inspection or display limit was reached.' }
        if ($check.IsTruncated -or $check.Category -eq 'Search') {
            Write-Host ("Inspected {0} rows (up to {1}). Showing {2} entries." -f $check.InspectedCount, $check.SampleLimit, $check.Entries.Count)
        }
        if (-not $scan) {
            foreach ($entry in $check.Entries) {
                $source = if ($entry.Service) { $entry.Service } else { $entry.Identifier }
                $tag = if ($entry.AuthenticationFailure) { ' [authentication failure evidence]' } else { '' }
                $priority = (ConvertTo-RemoteLogDisplayText $entry.Priority 16)
                $sourceText = (ConvertTo-RemoteLogDisplayText $source 80)
                Write-Host ("{0:u} [{1}] {2} {3}{4}" -f $entry.TimestampUtc, $priority, $sourceText,
                    (ConvertTo-RemoteLogDisplayText $entry.Message), $tag)
            }
        }
    }
    if ($scan) {
        $totals = foreach ($state in @('PASS','WARN','FAIL','RESTRICTED','PARTIAL','UNAVAILABLE')) {
            "$state $($Result.Summary[$state])"
        }
        Write-Host ("Overall {0} | {1}" -f $Result.Status, ($totals -join ', '))
        Write-Host 'Categories can overlap. Counts are per check.'
        if ($Result.Error) { Write-Host $Result.Error -ForegroundColor Red }
        foreach ($recommendation in $Result.Recommendations) { Write-Host "- $recommendation" }
    }
}
