function Show-SSHAgentMenu {
    while ($true) {
        $choice = Show-Menu -Title 'SSH AGENT MANAGEMENT' -Items @(
            'Quick SSH Agent Setup', 'Check Agent Status', 'Start SSH Agent', 'Stop SSH Agent',
            'List Loaded Identities', 'Add SSH Identity', 'Remove SSH Identity'
        )
        if ($choice -eq '0') { return }
        Invoke-DevOpsAction {
            switch ($choice) {
                '1' {
                    $status = Start-SSHAgentSetup
                    if ($status.Accessible) {
                        $aliasName = Read-Host 'SSH alias (Enter to select a private key path instead)'
                        if ($aliasName) { Initialize-SSHAuthentication -HostAlias $aliasName -Explicit }
                        else {
                            $path = Read-Host 'Private key path (Enter to skip)'
                            if ($path) {
                                Write-Host 'Loaded identities may persist beyond this CLI and can be used by authorized local processes.'
                                if ((Read-Host 'Load this identity? [Y/N]') -match '\A(?i:y|yes)\z') {
                                    if (Add-SSHAgentIdentity $path) { Write-Host '[OK] Identity loaded.' }
                                    else { Write-Host '[WARN] Identity loading failed; standard SSH remains available.' }
                                }
                            }
                        }
                    }
                    Get-SSHAgentStatus | Format-List | Out-Host
                }
                '2' { Get-SSHAgentStatus | Format-List | Out-Host }
                '3' { Start-SSHAgentSetup | Format-List | Out-Host }
                '4' { Stop-SSHAgent | Format-List | Out-Host }
                '5' {
                    $status = Get-SSHAgentStatus
                    if (-not $status.Accessible) { Write-Host "[WARN] SSH Agent: $($status.State)" }
                    elseif (-not $status.IdentityCount) { Write-Host '[INFO] Agent has no loaded identities.' }
                    else { $status.Identities | Format-Table -AutoSize | Out-Host }
                }
                '6' {
                    $path = Read-Host 'Private key path (Enter to cancel)'
                    if ($path) {
                        Write-Host 'Loaded identities may persist beyond this CLI and can be used by authorized local processes.'
                        if ((Read-Host 'Load this identity? [Y/N]') -match '\A(?i:y|yes)\z') {
                            if (Add-SSHAgentIdentity $path) { Write-Host '[OK] Identity loaded.' }
                            else { Write-Host '[WARN] Identity loading failed; standard SSH remains available.' }
                        }
                    }
                }
                '7' {
                    $path = Read-Host 'Public key path for the identity to remove (Enter to cancel)'
                    if ($path) {
                        if (Remove-SSHAgentIdentity $path) { Write-Host '[OK] Selected identity removed.' }
                        else { Write-Host '[INFO] Identity was not removed, or removal could not be verified.' }
                    }
                }
                default { Write-Host 'Invalid option.' }
            }
        }
    }
}
