function Format-ServerHealthBytes {
    param($Bytes)
    if ($null -eq $Bytes) { return 'Unavailable' }
    return ('{0:N2} GiB' -f ($Bytes / 1GB))
}

function Format-ServerHealthNumber {
    param($Value, [string]$Format = '{0}')
    if ($null -eq $Value) { return 'Unavailable' }
    return ($Format -f $Value)
}

function Show-RemoteServerHealthResult {
    param($Result)
    $titles = @{ Identity = 'Server Identity'; CPU = 'CPU & Load'; Memory = 'Memory & Swap'; Storage = 'Storage & Inodes' }
    Write-Host ("Host {0} | [{1}]" -f $Result.HostAlias, $Result.Status)
    if ($Result.Message) { Write-Host $Result.Message }
    foreach ($section in $Result.Sections) {
        $m = $section.Measurements
        Write-Host ''
        Write-Host ("{0} [{1}]" -f $titles[$section.Check], $section.Status) -ForegroundColor Cyan
        switch ($section.Check) {
            Identity {
                if ($m.Hostname) { Write-Host ("Hostname: " + (ConvertTo-RemoteLogDisplayText $m.Hostname)) }
                if ($m.OS) { Write-Host ("OS: " + (ConvertTo-RemoteLogDisplayText $m.OS)) }
                if ($m.Uptime) { Write-Host ("Uptime: " + (ConvertTo-RemoteLogDisplayText $m.Uptime)) }
            }
            CPU {
                Write-Host ("Logical CPUs: {0}" -f (Format-ServerHealthNumber $m.LogicalCPUs))
                $utilization = Format-ServerHealthNumber $m.UtilizationPercent '{0:N1}%'
                if ($null -ne $m.SampleSeconds) { $utilization += ' ({0:N2} s sample)' -f $m.SampleSeconds }
                Write-Host ("CPU utilization: $utilization")
                Write-Host ("Load averages (1 / 5 / 15 min): {0} / {1} / {2}" -f
                    (Format-ServerHealthNumber $m.Load1Minute '{0:N2}'),
                    (Format-ServerHealthNumber $m.Load5Minutes '{0:N2}'),
                    (Format-ServerHealthNumber $m.Load15Minutes '{0:N2}'))
            }
            Memory {
                Write-Host ("RAM: {0} available / {1} total" -f
                    (Format-ServerHealthBytes $m.MemoryAvailableBytes), (Format-ServerHealthBytes $m.MemoryTotalBytes))
                if ($m.SwapStatus -eq 'NoSwap') { Write-Host 'No swap configured' }
                else {
                    Write-Host ("Swap: {0} used / {1} total" -f
                        (Format-ServerHealthBytes $m.SwapUsedBytes), (Format-ServerHealthBytes $m.SwapTotalBytes))
                }
            }
            Storage {
                foreach ($row in $m.Filesystems) {
                    $mount = ConvertTo-RemoteLogDisplayText $row.MountPoint
                    if ($row.FilesystemType) { $mount += ' ({0})' -f (ConvertTo-RemoteLogDisplayText $row.FilesystemType 32) }
                    Write-Host $mount
                    Write-Host ("  Space: {0} total | {1} used | {2} available | {3}" -f
                        (Format-ServerHealthBytes $row.TotalBytes), (Format-ServerHealthBytes $row.UsedBytes),
                        (Format-ServerHealthBytes $row.AvailableBytes), (Format-ServerHealthNumber $row.UsagePercent '{0}%'))
                    if ($row.InodeStatus -eq 'OK') {
                        Write-Host ("  Inodes: {0:N0} total | {1:N0} used | {2:N0} available" -f
                            $row.TotalInodes, $row.UsedInodes, $row.AvailableInodes)
                    }
                    elseif ($row.InodeStatus -eq 'Unsupported') { Write-Host '  Inodes: unsupported by filesystem' }
                    else { Write-Host '  Inodes: unavailable' }
                }
            }
        }
        foreach ($issue in $section.Issues) {
            Write-DevOpsMessage (ConvertTo-RemoteLogDisplayText $issue) -Level WARN
        }
    }
}

function Show-RemoteServerHealthMenu {
    $items = @('Quick Health Check', 'CPU & Load', 'Memory & Swap', 'Storage & Inodes')
    $checks = @('Quick', 'CPU', 'Memory', 'Storage')
    while ($true) {
        $choice = Show-Menu -Title 'SERVER HEALTH' -Items $items
        if ($choice -eq 0) { return }
        if ($choice -lt 1 -or $choice -gt $items.Count) { continue }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            $result = Get-RemoteServerHealth -HostAlias $profile.Alias -Check $checks[$choice - 1] -PrepareAuthentication
            Show-RemoteServerHealthResult $result
        }
    }
}
