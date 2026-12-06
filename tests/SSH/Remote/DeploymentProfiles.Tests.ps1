$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Deployment profile storage and management' {
    BeforeEach {
        $script:storePath = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
        Mock Get-DeploymentProfileStorePath { $script:storePath }
        $script:compose = Join-Path $TestDrive 'compose.yaml'
        [IO.File]::WriteAllText($script:compose, "services:`n  web:`n    image: fixture/demo:v2`n    ports: ['8080:80']")
        $script:plan = @{
            ComposeFile = './compose.yaml'; TargetDirectory = '/srv/demo'; Project = 'demo'; Service = 'web'
            Image = 'fixture/demo:v1'; HealthPath = '/health'; Password = 'private'; StagingPath = 'runtime'
        }
        Push-Location -LiteralPath $TestDrive
        try {
            $script:record = New-DeploymentProfileRecord ('1' * 32) 'Demo' 'old-alias' $script:plan
        }
        finally { Pop-Location }
    }

    It 'uses an empty absent store, writes an absolute path, and persists only allowlisted inputs' {
        $store = Read-DeploymentProfileStore
        $store.Profiles.Count | Should Be 0
        Write-DeploymentProfileStore $store $script:record
        (Read-DeploymentProfileStore).Profiles[0].Plan.ComposeFile | Should Be $script:compose
        $raw = [IO.File]::ReadAllText($script:storePath)
        $raw | Should Not Match 'Password|private|StagingPath|runtime|VersionPath|ExpectedVersion'
        (ConvertFrom-Json $raw).Version | Should Be 1
    }

    It 'rejects duplicate display names case-insensitively and refuses stale mutations' {
        $empty = Read-DeploymentProfileStore
        Write-DeploymentProfileStore $empty $script:record
        $snapshot = Read-DeploymentProfileStore
        $duplicate = New-DeploymentProfileRecord ('2' * 32) 'demo' 'other' $script:record.Plan
        { Write-DeploymentProfileStore $snapshot $duplicate } | Should Throw 'already exists'
        { Write-DeploymentProfileStore $empty $duplicate } | Should Throw 'changed in another session'
        $rename = New-DeploymentProfileRecord $script:record.Id 'renamed' 'other' $script:record.Plan
        Write-DeploymentProfileStore $snapshot $rename
        { Write-DeploymentProfileStore $snapshot -DeleteId $script:record.Id } | Should Throw 'changed in another session'
        (Read-DeploymentProfileStore).Profiles[0].Name | Should Be 'renamed'
    }

    It 'canonicalizes build settings and rejects credential-bearing arguments before saving' {
        $plan = @{} + $script:record.Plan
        $context = Split-Path -Parent $script:compose
        $plan.BuildContext = $context
        $plan.Dockerfile = 'docker\app.Dockerfile'
        $plan.BuildArgs = 'APP_VERSION=v2  RELEASE=stable'
        $record = New-DeploymentProfileRecord $script:record.Id 'Demo' 'old-alias' $plan
        Write-DeploymentProfileStore (Read-DeploymentProfileStore) $record
        $saved = (Read-DeploymentProfileStore).Profiles[0].Plan
        $saved.BuildContext | Should Be $context
        $saved.Dockerfile | Should Be 'docker/app.Dockerfile'
        $saved.BuildArgs | Should Be 'APP_VERSION=v2 RELEASE=stable'
        $plan.BuildArgs = 'API_TOKEN=private'
        { New-DeploymentProfileRecord $script:record.Id 'Demo' 'old-alias' $plan } | Should Throw 'non-secret'
        $plan.BuildArgs = 'APP_VERSION=v2'
        $plan.Dockerfile = '../Dockerfile'
        { New-DeploymentProfileRecord $script:record.Id 'Demo' 'old-alias' $plan } | Should Throw 'within the context'
        (Read-DeploymentProfileStore).Raw | Should Not Match 'API_TOKEN|private'
    }

    It 'preserves malformed and unsupported files and reports their paths' {
        foreach ($fixture in @(
            @{ Raw = ''; Error = 'integer Version' }
            @{ Raw = '{bad-json'; Error = 'Cannot load deployment profiles' }
            @{ Raw = '{"Version":2,"Profiles":[]}'; Error = 'Schema version 2 is unsupported' }
            @{ Raw = '{"Version":1,"Profiles":[null]}'; Error = 'invalid fields' }
        )) {
            [IO.File]::WriteAllText($script:storePath, $fixture.Raw)
            { Read-DeploymentProfileStore } | Should Throw $fixture.Error
            [IO.File]::ReadAllText($script:storePath) | Should Be $fixture.Raw
        }
    }

    It 'preserves the last valid store if final replacement fails' {
        Write-DeploymentProfileStore (Read-DeploymentProfileStore) $script:record
        $store = Read-DeploymentProfileStore
        $handle = [IO.File]::Open($script:storePath, 'Open', 'Read', 'Read')
        try { { Write-DeploymentProfileStore $store -DeleteId $script:record.Id } | Should Throw }
        finally { $handle.Dispose() }
        (Read-DeploymentProfileStore).Raw | Should Be $store.Raw
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should Be 0
        Write-DeploymentProfileStore $store -DeleteId $script:record.Id
        (Read-DeploymentProfileStore).Profiles.Count | Should Be 0
    }

    It 'lists, views, edits, and cancels or confirms local deletion through Deployment Management' {
        $script:record.Plan.VersionPath = '/version'
        $script:record.Plan.ExpectedVersion = 'v1'
        Write-DeploymentProfileStore (Read-DeploymentProfileStore) $script:record
        $script:menus = [Collections.Generic.Queue[int]]::new()
        @(16,4,1,2,1,3,1,1,4,1,4,1,0,0,0) | ForEach-Object { $script:menus.Enqueue($_) }
        $script:deletions = 0
        $script:messages = [Collections.Generic.List[string]]::new()
        Mock Show-Menu {
            if ($Title -eq 'SELECT DEPLOYMENT PROFILE' -and $Items[0] -notmatch 'Demo.*(?:old-alias|selected).*demo') {
                throw 'Profile selection lacks target context'
            }
            $script:menus.Dequeue()
        }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Mock Clear-Host {}
        Mock Out-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-Host { $script:messages.Add([string]$Object) }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Choose a different SSH host alias*' { 'y' }
                'Profile name*' { '' }
                'Docker image*' { 'fixture/demo:v2' }
                'HTTP version path*' { '-' }
                'Local Windows build context*' { Split-Path -Parent $script:compose }
                'Non-secret NAME=value build arguments*' { 'APP_VERSION=v2' }
                'Save changes*' { 'y' }
                'Delete local profile*' {
                    $script:deletions++
                    $saved = (Read-DeploymentProfileStore).Profiles[0]
                    if ($saved.Id -ne $script:record.Id -or $saved.HostAlias -ne 'selected' -or
                        $saved.Plan.Image -ne 'fixture/demo:v2' -or $saved.Plan.Contains('VersionPath') -or
                        $saved.Plan.Contains('ExpectedVersion') -or $saved.Plan.BuildContext -ne (Split-Path -Parent $script:compose) -or
                        $saved.Plan.Dockerfile -cne 'Dockerfile' -or $saved.Plan.BuildArgs -cne 'APP_VERSION=v2') {
                        throw 'Edited inputs were not persisted under the original ID.'
                    }
                    if ($script:deletions -eq 1) { 'n' } else { 'y' }
                }
                default { '' }
            }
        }
        Start-DevOpsCLI
        $script:deletions | Should Be 2
        ($script:messages -join ' ') | Should Match 'fixture/demo:v1'
        ($script:messages -join ' ') | Should Match 'old-alias.*unavailable'
        (Read-DeploymentProfileStore).Profiles.Count | Should Be 0
        [IO.File]::Exists($script:compose) | Should Be $true
    }

    It 'reports an empty profile list and returns to the Quick Deploy choices' {
        $script:menus = [Collections.Generic.Queue[int]]::new()
        @(16,3,1,0,0,0) | ForEach-Object { $script:menus.Enqueue($_) }
        Mock Show-Menu { $script:menus.Dequeue() }
        Mock Clear-Host {}
        Mock Write-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-DevOpsMessage {}
        Mock Invoke-QuickDeploy { throw 'Unexpected deployment' }
        Start-DevOpsCLI
        Assert-MockCalled Write-DevOpsMessage -Scope It -Exactly -Times 1 -ParameterFilter {
            $Message -match 'No saved deployment profiles.*Enter Deployment Details'
        }
        Assert-MockCalled Invoke-QuickDeploy -Scope It -Exactly -Times 0
        Assert-MockCalled Show-Menu -Scope It -Exactly -Times 2 -ParameterFilter { $Title -eq 'QUICK DEPLOY' }
    }
}
