function Get-DeploymentProfileStorePath {
    Join-Path $HOME '.devops-cli/deployment-profiles.json'
}

function Read-DeploymentProfileStoreText {
    param([string]$Path)

    try { [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false, $true)) }
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -isnot [IO.FileNotFoundException] -and $cause -isnot [IO.DirectoryNotFoundException]) {
            throw "Cannot read deployment profiles at '$Path'. Check that the file is readable UTF-8. $($cause.Message)"
        }
    }
}

function New-DeploymentProfileRecord {
    param([string]$Id, [string]$Name, [string]$HostAlias, [System.Collections.IDictionary]$Plan)

    if ($Name.Length -gt 80 -or [string]::IsNullOrWhiteSpace($Name) -or
        $Name -match '[\p{Cc}\p{Cf}]' -or $Name -cne $Name.Trim()) {
        throw 'Enter a profile name of 1 to 80 characters with no surrounding spaces or control characters.'
    }
    $inputs = [ordered]@{
        ComposeFile = Resolve-QuickDeployComposePath $Plan.ComposeFile
        TargetDirectory = $Plan.TargetDirectory
        Project = $Plan.Project
        Service = $Plan.Service
        Image = $Plan.Image
        HealthPath = $Plan.HealthPath
    }
    if ($Plan.ProbePort) { $inputs.ProbePort = $Plan.ProbePort }
    if ($Plan.ServiceProbes) { $inputs.ServiceProbes = $Plan.ServiceProbes }
    if ($Plan.VersionPath -or $Plan.ExpectedVersion) {
        $inputs.VersionPath = $Plan.VersionPath
        $inputs.ExpectedVersion = $Plan.ExpectedVersion
    }
    $build = Resolve-QuickDeployBuildSettings $Plan
    if ($build) {
        foreach ($key in $build.Keys) { $inputs[$key] = $build[$key] }
    }
    $issue = Get-QuickDeployInputError $HostAlias $inputs
    if ($issue) { throw $issue }
    [pscustomobject]@{ Id = $Id; Name = $Name; HostAlias = $HostAlias; Plan = $inputs }
}

function Read-DeploymentProfileStore {
    $path = Get-DeploymentProfileStorePath
    $raw = Read-DeploymentProfileStoreText $path
    if ($null -eq $raw) { return [pscustomobject]@{ Path = $path; Raw = $null; Profiles = @() } }

    try {
        $data = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ($data -isnot [pscustomobject] -or
            ($data.Version -isnot [int] -and $data.Version -isnot [long])) { throw 'Expected an object with an integer Version.' }
        if ($data.Version -ne 1) { throw "Schema version $($data.Version) is unsupported. Use a CLI version that supports it." }
        if (@($data.PSObject.Properties).Count -ne 2 -or $data.Profiles -isnot [array]) { throw 'Expected a Profiles array.' }
        $names = @{}
        $ids = @{}
        $profiles = @(foreach ($record in $data.Profiles) {
            if ($record -isnot [pscustomobject] -or @($record.PSObject.Properties).Count -ne 4 -or
                $record.Id -isnot [string] -or $record.Id -cnotmatch '\A[0-9a-f]{32}\z' -or
                $record.Name -isnot [string] -or $record.HostAlias -isnot [string] -or
                $record.Plan -isnot [pscustomobject]) { throw 'A profile record has invalid fields.' }
            if ($ids.ContainsKey($record.Id) -or $names.ContainsKey($record.Name)) { throw 'The store contains a duplicate profile ID or name.' }

            $plan = @{}
            foreach ($property in $record.Plan.PSObject.Properties) {
                if ($property.Value -isnot [string]) { throw 'Profile inputs must be strings.' }
                $plan[$property.Name] = $property.Value
            }
            if ($plan.ComposeFile -notmatch '^[a-z]:\\') { throw 'A profile ComposeFile must be an absolute Windows path.' }
            $profile = New-DeploymentProfileRecord $record.Id $record.Name $record.HostAlias $plan
            if ($profile.Plan.Count -ne $plan.Count -or
                @($plan.Keys | Where-Object { $profile.Plan[$_] -cne $plan[$_] }).Count) {
                throw 'A profile has noncanonical inputs or incomplete optional fields.'
            }
            $ids[$record.Id] = $true
            $names[$record.Name] = $true
            $profile
        })
    }
    catch {
        throw "Cannot load deployment profiles at '$path'. $($_.Exception.Message) Back up the file before repairing it or moving it aside."
    }
    [pscustomobject]@{ Path = $path; Raw = $raw; Profiles = $profiles }
}

function Write-DeploymentProfileStore {
    param($Store, $Profile, [string]$DeleteId)

    $path = $Store.Path
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    try { $lock = [IO.File]::Open("$path.lock", 'OpenOrCreate', 'Write', 'None') }
    catch { throw "Cannot lock deployment profiles at '$path'. Check permissions or retry after the other CLI finishes saving." }

    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $current = Read-DeploymentProfileStoreText $path
        if (($null -eq $current) -ne ($null -eq $Store.Raw) -or
            ($null -ne $current -and -not [string]::Equals($current, $Store.Raw, [StringComparison]::Ordinal))) {
            throw 'Deployment profiles changed in another session. Reopen the profile menu and apply the change again.'
        }

        $profiles = @($Store.Profiles | Where-Object { $_.Id -ne $DeleteId -and $_.Id -ne $Profile.Id })
        if ($Profile) {
            if ($profiles.Name -contains $Profile.Name) { throw "A deployment profile named '$($Profile.Name)' already exists. Choose a different name." }
            $profiles += $Profile
        }
        $json = [ordered]@{ Version = 1; Profiles = $profiles } | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false, $true))
        if ($null -eq $current) { [IO.File]::Move($temp, $path) }
        else { [IO.File]::Replace($temp, $path, [NullString]::Value) }
    }
    finally {
        try { [IO.File]::Delete($temp) }
        finally { $lock.Dispose() }
    }
}
