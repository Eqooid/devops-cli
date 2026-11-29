function Show-RemoteProcessTable {
    param([object[]]$Rows, [int]$Limit = 50)
    if (-not $Rows.Count) { Write-Host 'No matching processes.'; return }
    $Rows | Select-Object -First $Limit | ForEach-Object {
        [pscustomobject]@{
            PID = $_.PID; User = ConvertTo-RemoteLogDisplayText $_.Owner 64
            'CPU %' = $_.CPU; 'Memory %' = $_.Memory; State = ConvertTo-RemoteLogDisplayText $_.State 16
            Name = ConvertTo-RemoteLogDisplayText $_.Name 80
        }
    } | Format-Table -AutoSize | Out-Host
    if ($Rows.Count -gt $Limit) { Write-Host ("Showing {0} of {1}; {2} rows omitted." -f $Limit, $Rows.Count, ($Rows.Count - $Limit)) }
}

function Show-RemoteProcessInspection {
    param($Result)
    $row = $Result.Rows[0]
    Write-Host ("Host {0} | PID {1} | Parent PID {2}" -f $Result.HostAlias, $row.PID, $row.ParentPID)
    Write-Host ("Owner {0} | Process {1} | State {2}" -f (ConvertTo-RemoteLogDisplayText $row.Owner 64),
        (ConvertTo-RemoteLogDisplayText $row.Name 80), (ConvertTo-RemoteLogDisplayText $row.State 16))
    Write-Host ("Start time (host local): {0} | Elapsed seconds: {1}" -f (ConvertTo-RemoteLogDisplayText $row.StartTime 80), $row.ElapsedSeconds)
    Write-Host ("CPU {0}% | Memory {1}% (as reported by ps)" -f $row.CPU, $row.Memory)
}

function Stop-RemoteProcess {
    param([string]$HostAlias, [string]$ProcessId, [switch]$PrepareAuthentication)
    $number = ConvertTo-RemoteProcessId $ProcessId -ForStop
    $target = Invoke-RemoteProcess -HostAlias $HostAlias -Operation Inspect -ProcessId $number -PrepareAuthentication:$PrepareAuthentication
    if ($target.Status -ne 'OK') { Write-Host "[$($target.Status)] $($target.Message)"; return }
    Show-RemoteProcessInspection $target
    $answer = Read-Host 'Send SIGTERM to this process? (yes/no, default no)'
    if ($answer -ine 'yes') { Write-Host 'Stop cancelled. No signal sent.'; return }
    $result = Invoke-RemoteProcess -HostAlias $HostAlias -Operation Stop -ProcessId $number -Identity $target.Identity -PrepareAuthentication:$PrepareAuthentication
    Write-Host ("Host {0} | PID {1} | [{2}] {3}" -f $HostAlias, $number, $result.Status, $result.Message)
}

function Show-RemoteProcessMenu {
    $items = @('Quick Process Check','List Processes','Search Processes','Inspect Process','Stop Process')
    while ($true) {
        $choice = Show-Menu -Title 'PROCESS MANAGEMENT' -Items $items
        if ($choice -eq 0) { return }
        if ($choice -lt 1 -or $choice -gt 5) { continue }
        Invoke-DevOpsAction {
            $profiles = @(Get-SSHConfig)
            if (-not $profiles.Count) { Write-DevOpsMessage 'No saved SSH profiles. Create one in SSH Configuration first.' -Level WARN; return }
            $selection = Show-Menu -Title 'SELECT SSH PROFILE' -Items @($profiles | ForEach-Object { $_.Alias })
            if ($selection -eq 0) { return }
            if ($selection -lt 1 -or $selection -gt $profiles.Count) { throw 'Select a listed SSH profile.' }
            $alias = $profiles[$selection - 1].Alias
            Write-Host "Host $alias"
            if ($choice -in @(4,5)) {
                $text = Read-Host 'PID (Enter to cancel)'
                if (-not $text) { return }
                $number = ConvertTo-RemoteProcessId $text -ForStop:($choice -eq 5)
                if ($choice -eq 5) { Stop-RemoteProcess $alias $number -PrepareAuthentication; return }
                $result = Invoke-RemoteProcess $alias -Operation Inspect -ProcessId $number -PrepareAuthentication
                if ($result.Status -eq 'OK') { Show-RemoteProcessInspection $result }
                else { Write-Host "[$($result.Status)] $($result.Message)" }
                return
            }
            $term = $null
            if ($choice -eq 3) {
                $term = Read-Host 'Literal process name search (Enter to cancel)'
                if ([string]::IsNullOrWhiteSpace($term)) { return }
            }
            $result = Invoke-RemoteProcess $alias -PrepareAuthentication
            if ($result.Status -ne 'OK') { Write-Host "[$($result.Status)] $($result.Message)"; return }
            $rows = @($result.Rows)
            Write-Host 'CPU and memory percentages are values reported by ps, not live sampling.'
            switch ($choice) {
                1 {
                    Write-Host "Total processes: $($rows.Count)"
                    Write-Host 'Top 5 by CPU'
                    Show-RemoteProcessTable @($rows | Sort-Object CPU -Descending | Select-Object -First 5)
                    Write-Host 'Top 5 by memory'
                    Show-RemoteProcessTable @($rows | Sort-Object Memory -Descending | Select-Object -First 5)
                }
                2 { Show-RemoteProcessTable $rows }
                3 { Show-RemoteProcessTable @(Find-RemoteProcess $rows $term) }
            }
        }
    }
}
