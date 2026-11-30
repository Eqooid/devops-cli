function Show-RemoteNetworkSnapshot {
    param($Observations, [switch]$Quick)

    $interfaces = $Observations.Interfaces
    if ($interfaces.Status -eq 'OK') {
        $rows = @($interfaces.Observations.Rows | Where-Object { -not $Quick -or $_.Up })
        if (-not $rows.Count) { Write-Host 'No interfaces in this view.' }
        foreach ($row in $rows) {
            $addresses = @(foreach ($address in $row.Addresses) {
                if ($null -ne $address.PrefixLength) { "$($address.Address)/$($address.PrefixLength)" }
                else { $address.Address }
            })
            $assigned = if ($addresses.Count) { $addresses -join ', ' } else { 'No assigned addresses' }
            $state = if ($row.State) { $row.State } else { 'Not reported' }
            Write-Host (ConvertTo-RemoteLogDisplayText ("{0} [{1}]  {2}" -f $row.Name, $state, $assigned))
        }
    }
    elseif ($interfaces) { Write-Host (ConvertTo-RemoteLogDisplayText ("Interfaces [$($interfaces.Status)]  $($interfaces.Reason)")) }

    foreach ($family in 4, 6) {
        $routes = $Observations."IPv$($family)Routes"
        if (-not $routes) { continue }
        if ($routes.Status -ne 'OK') {
            Write-Host (ConvertTo-RemoteLogDisplayText ("IPv$family routes [$($routes.Status)]  $($routes.Reason)"))
            continue
        }
        if (-not @($routes.Observations.Rows | Where-Object Default).Count) { Write-Host "No IPv$family default route observed." }
        foreach ($row in ($routes.Observations.Rows | Where-Object { -not $Quick -or $_.Default })) {
            $hops = @(foreach ($hop in $row.NextHops) {
                if ($hop.Gateway -and $hop.Interface) { "via $($hop.Gateway) dev $($hop.Interface)" }
                elseif ($hop.Gateway) { "via $($hop.Gateway)" }
                elseif ($hop.Interface) { "dev $($hop.Interface)" }
            })
            $metric = if ($null -ne $row.Metric) { " metric $($row.Metric)" } else { '' }
            Write-Host (ConvertTo-RemoteLogDisplayText ("IPv{0} {1} {2}  [{3}, table {4}{5}]" -f
                $family, $row.Destination, ($hops -join ', '), $row.Type, $row.Table, $metric))
        }
    }
}

function Show-RemoteNetworkDiagnosticsResult {
    param($Result)

    Write-Host ("Host {0} | [{1}]" -f $Result.HostAlias, $Result.Status)
    if ($Result.Reason -and ($Result.Check -eq 'Quick' -or -not $Result.Sections.Count -or $Result.Reason -ne $Result.Sections[0].Reason)) {
        Write-Host (ConvertTo-RemoteLogDisplayText $Result.Reason)
    }
    $titles = @{ Interfaces = 'Remote network configuration snapshot'; DNS = 'System hostname resolution'
        TCP = 'TCP connectivity from Ubuntu'; Listeners = 'Remote TCP listener snapshot' }
    foreach ($section in $Result.Sections) {
        Write-Host ''
        Write-Host ("{0} [{1}]" -f $titles[$section.Check], $section.Status) -ForegroundColor Cyan
        if ($section.Destination) { Write-Host (ConvertTo-RemoteLogDisplayText ("Destination: " + $section.Destination)) }
        if ($null -ne $section.Port) { Write-Host "TCP port: $($section.Port)" }
        $data = $section.Observations
        if ($section.Reason) { Write-Host (ConvertTo-RemoteLogDisplayText $section.Reason) }
        if (-not $data) { continue }
        switch ($section.Check) {
            Interfaces { Show-RemoteNetworkSnapshot $data -Quick:($Result.Check -eq 'Quick') }
            DNS {
                foreach ($address in $data.Addresses) {
                    $scope = if ($address.ScopeId) { "%$($address.ScopeId)" } else { '' }
                    Write-Host (ConvertTo-RemoteLogDisplayText ("IPv{0} {1}{2}" -f $address.Family, $address.Address, $scope))
                }
            }
            TCP {
                if ($data.Tested) {
                    $scope = if ($data.Tested.ScopeId) { "%$($data.Tested.ScopeId)" } else { '' }
                    Write-Host (ConvertTo-RemoteLogDisplayText ("Tested IPv{0} {1}{2}, port {3}" -f
                        $data.Tested.Family, $data.Tested.Address, $scope, $data.Tested.Port))
                }
            }
            Listeners {
                foreach ($family in 4, 6) {
                    $reading = $data."IPv$family"
                    if ($reading.Status -ne 'OK') {
                        Write-Host (ConvertTo-RemoteLogDisplayText ("IPv$family [$($reading.Status)]  $($reading.Reason)"))
                        continue
                    }
                    foreach ($row in $reading.Observations.Rows) {
                        Write-Host (ConvertTo-RemoteLogDisplayText ("IPv{0} {1}, port {2} ({3})" -f
                            $row.Family, $row.Address, $row.Port, $row.Bind))
                    }
                }
            }
        }
    }
}

function Show-RemoteNetworkDiagnosticsMenu {
    $items = @('Quick Network Check', 'Interfaces & Routes', 'DNS Lookup', 'Check TCP Connectivity', 'Check Listening Ports')
    $checks = @('Quick', 'Interfaces', 'DNS', 'TCP', 'Listeners')
    while ($true) {
        $choice = Show-Menu -Title 'NETWORK DIAGNOSTICS' -Items $items
        if ($choice -eq 0) { return }
        if ($choice -lt 1 -or $choice -gt $items.Count) { continue }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            $check = $checks[$choice - 1]
            $options = @{ HostAlias = $profile.Alias; Check = $check; PrepareAuthentication = $true }
            if ($check -in @('Quick', 'DNS', 'TCP')) {
                $prompt = switch ($check) {
                    Quick { 'Destination hostname or IP (Enter to skip, /cancel to go back)' }
                    DNS { 'Hostname (Enter to cancel)' }
                    TCP { 'Destination hostname or IP (Enter to cancel)' }
                }
                $destination = ([string](Read-Host $prompt)).Trim()
                if ($destination -eq '/cancel' -or (-not $destination -and $check -ne 'Quick')) { return }
                if ($destination) { $options.Destination = $destination }
            }
            if ($check -in @('TCP', 'Listeners') -or ($check -eq 'Quick' -and $destination)) {
                $prompt = if ($check -eq 'Quick') { 'TCP port (Enter to skip, /cancel to go back)' }
                    else { 'TCP port (Enter to cancel)' }
                $port = ([string](Read-Host $prompt)).Trim()
                if ($port -eq '/cancel' -or (-not $port -and $check -ne 'Quick')) { return }
                if ($port) { $options.Port = $port }
            }
            Show-RemoteNetworkDiagnosticsResult (Get-RemoteNetworkDiagnostics @options)
        }
    }
}
