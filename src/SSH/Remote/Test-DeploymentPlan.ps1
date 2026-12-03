function Test-DeploymentRemotePath {
    param($Path)
    if ($Path -isnot [string] -or $Path -cnotmatch '\A/.+(?<!/)\z' -or
        $Path -match '//|/\.\.?(?:/|$)|[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { return $false }
    try { return [Text.UTF8Encoding]::new($false, $true).GetByteCount($Path) -le 4095 }
    catch { return $false }
}

function Test-DeploymentPort {
    param($Port)
    return ($Port -is [int] -or $Port -is [long] -or $Port -is [string]) -and
        [string]$Port -cmatch '\A[0-9]{1,5}\z' -and [int]$Port -ge 1 -and [int]$Port -le 65535
}

function Test-DeploymentPlan {
    <#
    .SYNOPSIS
        Validates an explicit deployment plan on the client without connecting.
    #>
    [CmdletBinding()]
    param([System.Collections.IDictionary]$Plan)

    if ($null -eq $Plan) { $Plan = @{} }
    $issues = [ordered]@{}
    $normalized = @{
        RequiredSecurityChecks = @(); ApplicationPorts = @(); BackupFiles = @()
        MinimumFreeBytes = [long]1; MinimumFreeInodes = [long]1
    }
    $supported = @('Mode','Deployment','TargetDirectory','AllowCreateTarget','ArtifactPath','ImageReference',
        'Runtime','RequireCompose','RequiredPorts','ApplicationPorts','RequiredEndpoints','EnvironmentFiles',
        'BackupFiles','RequiredSecurityChecks','MinimumFreeBytes','MinimumFreeInodes')
    if (@($Plan.Keys | Where-Object { $_ -notin $supported }).Count) {
        $issues.Plan = 'The plan contains an unsupported field. Use the documented field names.'
    }
    if ($Plan.Mode -isnot [string] -or $Plan.Mode -notin @('Artifact','Docker')) {
        $issues.Mode = 'Choose Artifact or Docker.'
    } else { $normalized.Mode = $Plan.Mode }
    if ($Plan.Deployment -isnot [string] -or $Plan.Deployment -notin @('First','Update')) {
        $issues.Deployment = 'Choose First or Update.'
    } else { $normalized.Deployment = $Plan.Deployment }
    if (-not (Test-DeploymentRemotePath $Plan.TargetDirectory)) {
        $issues.TargetDirectory = 'Supply a canonical absolute Ubuntu directory other than /.'
    } else { $normalized.TargetDirectory = $Plan.TargetDirectory }
    if ($Plan.AllowCreateTarget -isnot [bool] -or ($Plan.AllowCreateTarget -and $Plan.Deployment -eq 'Update')) {
        $issues.AllowCreateTarget = 'Supply true or false. Updates require an existing target.'
    } else { $normalized.AllowCreateTarget = $Plan.AllowCreateTarget }

    switch ($Plan.Mode) {
        Artifact {
            if ($Plan.Contains('ImageReference')) { $issues.ImageReference = 'ImageReference is only for Docker.' }
            if ($Plan.Contains('RequireCompose')) { $issues.RequireCompose = 'RequireCompose is only for Docker.' }
            if (-not $Plan.Contains('Runtime') -or ($null -ne $Plan.Runtime -and
                ($Plan.Runtime -isnot [string] -or $Plan.Runtime -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._+-]{0,127}\z'))) {
                $issues.Runtime = 'Supply a required executable name from the deploy account PATH, or explicitly set Runtime to null.'
            } else { $normalized.Runtime = $Plan.Runtime }
            try {
                if ($Plan.ArtifactPath -isnot [string] -or $Plan.ArtifactPath -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') {
                    throw 'Invalid artifact path.'
                }
                $path = Get-TransferLocalPath $Plan.ArtifactPath
                if ((Get-TransferLocalFileKind $path) -ne 'Regular') { throw 'Invalid artifact file.' }
                $stream = [IO.File]::Open($path, 'Open', 'Read', 'Read')
                try { $normalized.ArtifactBytes = $stream.Length }
                finally { $stream.Dispose() }
            }
            catch { $issues.ArtifactPath = 'Supply a readable regular local Windows file supported by File Transfer.' }
        }
        Docker {
            if ($Plan.Contains('ArtifactPath')) { $issues.ArtifactPath = 'ArtifactPath is only for Artifact mode.' }
            if ($Plan.Contains('Runtime')) { $issues.Runtime = 'Runtime is implicit for Docker mode.' }
            if ($Plan.RequireCompose -isnot [bool]) { $issues.RequireCompose = 'Specify whether this Docker plan requires Compose.' }
            else { $normalized.RequireCompose = $Plan.RequireCompose }
            # Distribution-style repository components, with an optional registry, tag and sha256 digest.
            $component = '[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*'
            $registry = '(?:(?=[^/]*(?:[.:]|localhost/))(?:[A-Za-z0-9]+(?:-+[A-Za-z0-9]+)*(?:\.[A-Za-z0-9]+(?:-+[A-Za-z0-9]+)*)*|\[[A-Fa-f0-9:]+\])(?::[0-9]{1,5})?/)'
            $reference = $Plan.ImageReference
            $imagePattern = '\A{0}?{1}(?:/{1})*(?::[A-Za-z0-9_][A-Za-z0-9_.-]{{0,127}})?(?:@sha256:[a-f0-9]{{64}})?\z' -f $registry, $component
            $registryAddress = $null
            if ($reference -isnot [string] -or $reference -cnotmatch $imagePattern -or
                ((($reference -split '@')[0]) -replace ':[^/:]+\z', '').Length -gt 255 -or
                ($reference -match '\A\[([^\]]+)\]' -and
                    (-not [Net.IPAddress]::TryParse($Matches[1], [ref]$registryAddress) -or
                        $registryAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetworkV6)) -or
                ($reference -match '\A[^/]+:([0-9]+)/' -and -not (Test-DeploymentPort $Matches[1]))) {
                $issues.ImageReference = 'Supply a Docker repository reference with an optional tag or sha256 digest, without credentials.'
            } else { $normalized.ImageReference = $reference }
        }
    }

    foreach ($field in @('RequiredPorts','RequiredEndpoints','EnvironmentFiles','ApplicationPorts','BackupFiles','RequiredSecurityChecks')) {
        $mandatory = $field -in @('RequiredPorts','RequiredEndpoints','EnvironmentFiles') -or
            ($field -eq 'BackupFiles' -and $Plan.Deployment -eq 'Update')
        if (-not $Plan.Contains($field) -and -not $mandatory) { continue }
        if ($Plan[$field] -isnot [array] -or $Plan[$field].Count -gt 20) {
            $issues[$field] = 'Supply an explicit array with at most 20 entries. Use an empty array if none apply.'
            continue
        }
        $entries = $Plan[$field]
        $distinct = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $items = @(for ($index = 0; $index -lt $entries.Count; $index++) {
            $entry = $entries[$index]
            $label = "$field[$($index + 1)]"
            $value = switch ($field) {
                { $_ -in 'RequiredPorts','ApplicationPorts' } {
                    if (Test-DeploymentPort $entry) { [int]$entry }
                    else { $issues[$label] = 'Use a whole TCP port from 1 to 65535.' }
                }
                RequiredEndpoints {
                    try {
                        if ($entry -isnot [string] -or $entry -cnotmatch '\A(?:\[([^\[\]]+)\]|([^:\[\]]+)):([0-9]{1,5})\z' -or
                            -not (Test-DeploymentPort $Matches[3])) { throw 'Invalid endpoint.' }
                        $number = [int]$Matches[3]
                        $destination = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
                        if ($entry.StartsWith('[') -and -not $destination.Contains(':')) { throw 'Brackets require IPv6.' }
                        $address = ConvertTo-RemoteNetworkDestination $destination
                        [pscustomobject]@{ Destination = $address.Value; Port = $number }
                    }
                    catch { $issues[$label] = 'Use hostname:port, IPv4:port, or [IPv6]:port without credentials.' }
                }
                RequiredSecurityChecks {
                    if ($entry -is [string] -and $entry -in @('Firewall','SSHConfiguration','SSHAuthentication','Listeners','Identity','DeploymentDirectory')) {
                        $entry.ToLowerInvariant()
                    } else { $issues[$label] = 'Use a documented Security Check All finding name.' }
                }
                default {
                    if (Test-DeploymentRemotePath $entry) { $entry }
                    else { $issues[$label] = 'Supply a canonical absolute Ubuntu file path.' }
                }
            }
            if (-not $issues.Contains($label)) {
                $key = if ($field -eq 'RequiredEndpoints') { "$($value.Destination.ToLowerInvariant()):$($value.Port)" } else { [string]$value }
                if (-not $distinct.Add($key)) { $issues[$label] = 'Remove the duplicate entry.' }
                else { $value }
            }
        })
        $normalized[$field] = $items
    }
    if ($Plan.Deployment -eq 'Update' -and -not $normalized.BackupFiles.Count -and -not $issues.Contains('BackupFiles')) {
        $issues.BackupFiles = 'Updates require at least one explicit file to back up.'
    }
    if ($Plan.Deployment -eq 'First') {
        if ($normalized.BackupFiles.Count) { $issues.BackupFiles = 'A first deployment cannot declare prior files to back up. Use Update.' }
        if ($normalized.ApplicationPorts.Count) { $issues.ApplicationPorts = 'Only updates can expect an existing application listener.' }
    }
    if (@($normalized.ApplicationPorts | Where-Object { $_ -in $normalized.RequiredPorts }).Count) {
        $issues.ApplicationPorts = 'A port cannot be required free and assigned to an existing application.'
    }
    foreach ($limitSpec in @(
        @{ Field = 'EnvironmentFiles'; Paths = @($normalized.TargetDirectory) + $normalized.EnvironmentFiles; Limit = 15000 }
        @{ Field = 'BackupFiles'; Paths = $normalized.BackupFiles; Limit = 4400 }
    )) {
        $literals = @($limitSpec.Paths | ForEach-Object { ConvertTo-RemoteShellLiteral ([string]$_) })
        if ([Text.Encoding]::UTF8.GetByteCount(($literals -join ' ')) -gt $limitSpec.Limit) {
            $issues[$limitSpec.Field] = 'The combined literal paths exceed the SSH command size limit.'
        }
    }
    foreach ($field in @('MinimumFreeBytes','MinimumFreeInodes')) {
        if (-not $Plan.Contains($field)) { continue }
        [long]$limit = 0
        if (($Plan[$field] -isnot [int] -and $Plan[$field] -isnot [long] -and $Plan[$field] -isnot [string]) -or
            [string]$Plan[$field] -cnotmatch '\A[0-9]+\z' -or -not [long]::TryParse([string]$Plan[$field], [ref]$limit) -or $limit -lt 1) {
            $issues[$field] = 'Supply a positive whole number within the signed 64-bit range.'
        } else { $normalized[$field] = $limit }
    }
    $normalized.MinimumFreeBytes = [Math]::Max($normalized.MinimumFreeBytes, [long]$normalized.ArtifactBytes)
    $result = [pscustomobject]@{
        Valid = $issues.Count -eq 0
        Issues = @(foreach ($field in $issues.Keys) { [pscustomobject]@{ Field = $field; Reason = $issues[$field] } })
        Summary = [pscustomobject]@{
            Mode = $normalized.Mode; Deployment = $normalized.Deployment; RequireCompose = $normalized.RequireCompose
            AllowCreateTarget = $normalized.AllowCreateTarget; MinimumFreeBytes = $normalized.MinimumFreeBytes
            MinimumFreeInodes = $normalized.MinimumFreeInodes; ArtifactBytes = $normalized.ArtifactBytes
            RequiredPorts = $normalized.RequiredPorts.Count; ApplicationPorts = $normalized.ApplicationPorts.Count
            RequiredEndpoints = $normalized.RequiredEndpoints.Count; EnvironmentFiles = $normalized.EnvironmentFiles.Count
            BackupFiles = $normalized.BackupFiles.Count; RequiredSecurityChecks = @($normalized.RequiredSecurityChecks)
        }
        Inputs = $null
    }
    if ($result.Valid) { $result.Inputs = $normalized }
    $result
}
