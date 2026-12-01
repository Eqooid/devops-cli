function Get-RemoteDockerHealthLabel {
    param([string]$Health)
    switch ($Health) {
        'not-configured' { 'No health check configured' }
        { $_ -in @('healthy','unhealthy','starting') } { $_ }
        default { 'Unavailable' }
    }
}

function Show-RemoteDockerReport {
    param($Report, [switch]$Summary, [switch]$Privileged)

    if (-not $Privileged) { Write-Host "Host $($Report.HostAlias)" }
    $labels = @{
        DockerCli = 'Docker CLI'; Compose = 'Docker Compose'; Daemon = 'Docker daemon'
        Containers = 'Containers'; ContainerInspection = 'Container inspection'
    }
    foreach ($check in $Report.Checks) {
        Write-Host ("[{0}] {1}" -f $check.Status, $labels[$check.Check])
        if ($check.Message) { Write-Host $check.Message }
        $data = $check.Observations
        if ($data.Version) { Write-Host (ConvertTo-RemoteLogDisplayText $data.Version 128) }
        if (-not $Privileged -and $check.Check -eq 'Daemon' -and $check.Status -eq 'OK') {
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
            $options = @{
                HostAlias = $profile.Alias; Operation = @('Quick','Check','List','List')[$choice - 1]
                PrepareAuthentication = $true
            }
            $retryOffered = $false
            $approvedSocket = $null
            while ($true) {
                $report = Get-RemoteDocker @options
                $denied = $report.Checks | Where-Object {
                    $_.Check -in @('Daemon','Containers','ContainerInspection') -and
                    $_.Status -eq 'RESTRICTED' -and $_.Reason -eq 'PermissionDenied'
                } | Select-Object -First 1
                # For ordinary inspection, show the selected container's report after the picker.
                if ($choice -ne 4 -or $options.Operation -eq 'Inspect' -or $report.Checks[0].Status -notin @('OK','PARTIAL')) {
                    Show-RemoteDockerReport $report -Summary:($choice -eq 1)
                }
                $list = $report.Checks[0]
                if ($denied) {
                    Write-Host 'SSH user access: RESTRICTED'
                    if (-not $denied.SudoSocket -or ($approvedSocket -and $denied.SudoSocket -cne $approvedSocket)) {
                        Write-Host 'Privileged diagnostic: the original Docker context or local socket could not be matched.'
                    }
                    else {
                        if (-not $retryOffered) {
                            $retryOffered = $true
                            Write-Host 'This is a read-only diagnostic. Ubuntu may ask for your sudo password in the terminal.'
                            if ((Read-Host 'Retry the Docker check with sudo? [y/N]') -match '\A(?:y|yes)\z') {
                                $approvedSocket = $denied.SudoSocket
                            }
                        }
                        if ($approvedSocket) {
                            $retry = $options.Clone()
                            $retry.PrepareAuthentication = $false
                            $retry.SudoSocket = $approvedSocket
                            if ($denied.Check -eq 'Containers') { $retry.Operation = 'List' }
                            $privileged = Get-RemoteDocker @retry
                            $list = $privileged.Checks[0]
                            $outcome = if ('DaemonIdentityUnverified' -in $privileged.Checks.Reason) { 'original daemon unverified' }
                                elseif ($list.Status -in @('OK','EMPTY','PARTIAL')) { 'daemon reachable' }
                                else { 'read did not complete' }
                            Write-Host "Privileged diagnostic: $outcome"
                            Show-RemoteDockerReport $privileged -Privileged -Summary:($choice -eq 1)
                        }
                    }
                }
                if ($choice -ne 4 -or $options.Operation -ne 'List' -or $list.Status -notin @('OK','PARTIAL')) { return }
                $rows = @($list.Observations.Rows)
                $selection = Show-Menu -Title "SELECT CONTAINER ON $($profile.Alias)" -Items @($rows | ForEach-Object {
                    ConvertTo-RemoteLogDisplayText (Get-RemoteDockerContainerLabel $_) 100
                })
                if ($selection -isnot [int] -or $selection -lt 0 -or $selection -gt $rows.Count) {
                    throw 'Select a listed container.'
                }
                if ($selection -eq 0) {
                    if (-not $denied) { Write-Host "Host $($profile.Alias)" }
                    return
                }
                $options.Operation = 'Inspect'
                $options.ContainerId = $rows[$selection - 1].Id
            }
        }
    }
}
