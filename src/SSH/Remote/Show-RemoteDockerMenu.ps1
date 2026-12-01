function Get-RemoteDockerHealthLabel {
    param([string]$Health)
    switch ($Health) {
        'not-configured' { 'No health check configured' }
        { $_ -in @('healthy','unhealthy','starting') } { $_ }
        default { 'Unavailable' }
    }
}

function Show-RemoteDockerReport {
    param($Report, [switch]$Summary)

    Write-Host "Host $($Report.HostAlias)"
    $labels = @{
        DockerCli = 'Docker CLI'; Compose = 'Docker Compose'; Daemon = 'Docker daemon'
        Containers = 'Containers'; ContainerInspection = 'Container inspection'
    }
    foreach ($check in $Report.Checks) {
        Write-Host ("[{0}] {1}" -f $check.Status, $labels[$check.Check])
        if ($check.Message) { Write-Host $check.Message }
        $data = $check.Observations
        if ($data.Version) { Write-Host (ConvertTo-RemoteLogDisplayText $data.Version 128) }
        if ($check.Check -eq 'Daemon' -and $check.Status -eq 'OK') {
            Write-Host 'The selected SSH user can access the Docker daemon.'
        }
        if ($check.Status -notin @('OK','PARTIAL')) { continue }
        if ($check.Check -eq 'Containers') {
            $rows = @($data.Rows)
            if ($Summary) {
                $running = @($rows | Where-Object { $_.State -eq 'running' }).Count
                $unhealthy = @($rows | Where-Object { $_.Health -eq 'unhealthy' }).Count
                Write-Host ("{0} total, {1} running, {2} in other states, {3} unhealthy" -f
                    $rows.Count, $running, ($rows.Count - $running), $unhealthy)
            }
            else {
                $rows | ForEach-Object {
                    [pscustomobject]@{
                        Container = ConvertTo-RemoteLogDisplayText (Get-RemoteDockerContainerLabel $_) 80
                        Image = ConvertTo-RemoteLogDisplayText $_.Image 90
                        State = ConvertTo-RemoteLogDisplayText $_.State 24
                        Health = Get-RemoteDockerHealthLabel $_.Health
                    }
                } | Format-Table -Wrap | Out-Host
            }
        }
        if ($check.Check -eq 'ContainerInspection') {
            Write-Host ("Image {0} | State {1} | Health {2}" -f (ConvertTo-RemoteLogDisplayText $data.Image 128),
                (ConvertTo-RemoteLogDisplayText $data.State 24), (Get-RemoteDockerHealthLabel $data.Health))
            if (-not $data.PublishedPorts.Count) { Write-Host 'No published ports reported.' }
            else { Write-Host 'Published ports' }
            foreach ($port in $data.PublishedPorts) {
                $address = $port.HostIp
                if ($address -like '*:*') { $address = "[$address]" }
                $mapping = '{0}:{1} -> {2}' -f $address, $port.HostPort, $port.ContainerPort
                Write-Host (ConvertTo-RemoteLogDisplayText $mapping 128)
            }
        }
    }
}

function Get-RemoteDockerContainerLabel {
    param($Container)
    if ($Container.Name) { return $Container.Name }
    return $Container.Id
}

function Show-RemoteDockerMenu {
    $items = @('Quick Docker Health Check','Check Docker & Compose','List Containers','Inspect Container')
    while ($true) {
        $choice = Show-Menu -Title 'DOCKER MANAGEMENT' -Items $items
        if ($choice -eq 0) { return }
        if ($choice -lt 1 -or $choice -gt $items.Count) { continue }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            $operation = @('Quick','Check','List','List')[$choice - 1]
            $report = Get-RemoteDocker -HostAlias $profile.Alias -Operation $operation -PrepareAuthentication
            if ($choice -eq 4 -and $report.Checks[0].Status -in @('OK','PARTIAL')) {
                $rows = @($report.Checks[0].Observations.Rows)
                $selection = Show-Menu -Title "SELECT CONTAINER ON $($profile.Alias)" -Items @($rows | ForEach-Object {
                    ConvertTo-RemoteLogDisplayText (Get-RemoteDockerContainerLabel $_) 100
                })
                if ($selection -isnot [int] -or $selection -lt 0 -or $selection -gt $rows.Count) {
                    throw 'Select a listed container.'
                }
                if ($selection -eq 0) { Write-Host "Host $($profile.Alias)"; return }
                $report = Get-RemoteDocker -HostAlias $profile.Alias -Operation Inspect `
                    -ContainerId $rows[$selection - 1].Id -PrepareAuthentication
            }
            Show-RemoteDockerReport $report -Summary:($choice -eq 1)
        }
    }
}
