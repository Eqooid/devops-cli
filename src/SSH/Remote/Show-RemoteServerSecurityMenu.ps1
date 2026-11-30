function Show-RemoteServerSecurityMenu {
    $items = @('Security Check All', 'Check Firewall Rules', 'Check SSH Security',
        'Review Listening Services', 'Check Deployment Permissions')
    $checks = @('All', 'Firewall', 'SSH', 'Listeners', 'Permissions')
    while ($true) {
        $choice = Show-Menu -Title 'SERVER SECURITY AUDIT' -Items $items
        if ($choice -eq 0) { return }
        Invoke-DevOpsAction {
            $profile = Select-SSHProfile
            if (-not $profile) { return }
            $options = @{ HostAlias = $profile.Alias; Check = $checks[$choice - 1]; PrepareAuthentication = $true }
            if ($options.Check -in @('All', 'Permissions')) {
                $options.DeploymentDirectory = Read-Host 'Deployment directory (optional, Enter to skip)'
            }
            $result = Get-RemoteServerSecurity @options
            Show-RemoteServerSecurityResult $result
            $restricted = @($result.Checks | Where-Object CanRetryWithSudo | ForEach-Object Check)
            if ($restricted.Count) {
                $labels = @{
                    Firewall = 'UFW firewall'; SSHConfiguration = 'SSH configuration'; SSHAuthentication = 'SSH journal'
                }
                $reads = ($restricted | ForEach-Object { $labels[$_] }) -join ', '
                $answer = Read-Host "Retry with sudo for $reads on $($profile.Alias)? Ubuntu may ask for your sudo password [y/N]"
                if ($answer -match '\A(?:y|yes)\z') {
                    $options.PrivilegedChecks = $restricted
                    $options.PrepareAuthentication = $false
                    Write-DevOpsMessage 'Retrying the selected reads with sudo...'
                    Show-RemoteServerSecurityResult (Get-RemoteServerSecurity @options)
                }
            }
        }
    }
}

function Show-RemoteServerSecurityResult {
    param($Result)

    $counts = foreach ($property in $Result.Summary.PSObject.Properties) {
        if ($property.Value) { "$($property.Name) $($property.Value)" }
    }
    Write-Host ("Host {0} | {1} | {2}" -f $Result.HostAlias, $Result.Status, ($counts -join ', '))
    if ($Result.Error) { Write-DevOpsMessage $Result.Error -Level WARN }
    $labels = @{
        Firewall = 'Firewall rules'; SSHConfiguration = 'Current SSH configuration'
        SSHAuthentication = 'Historical SSH authentication'; Listeners = 'Listening services'
        Identity = 'Deployment user and groups'; DeploymentDirectory = 'Deployment directory'
    }
    foreach ($record in $Result.Checks) {
        $status = if ($record.Skipped) { 'SKIPPED' } else { $record.Status }
        Write-Host ''
        Write-Host ("[{0}] {1}" -f $status, $labels[$record.Check]) -ForegroundColor Cyan
        Write-Host (ConvertTo-RemoteLogDisplayText $record.Reason)
        foreach ($property in $record.Observations.PSObject.Properties) {
            $value = $property.Value
            if ($property.Name -eq 'InboundRules') {
                Write-Host ("  Inbound rules observed: {0}" -f $value.Count)
                foreach ($rule in $value) { Write-Host ("    " + (ConvertTo-RemoteLogDisplayText $rule)) }
            }
            else {
                $text = if ($null -eq $value) { '(unverified)' }
                    elseif ($value -is [array]) { if ($value.Count) { $value -join ', ' } else { '(none)' } }
                    elseif ($value -is [pscustomobject]) {
                        @($value.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '
                    }
                    else { [string]$value }
                Write-Host ("  {0}: {1}" -f $property.Name, (ConvertTo-RemoteLogDisplayText $text))
            }
        }
    }
}
