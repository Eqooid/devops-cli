# Windows OpenSSH convenience only. No service or identity changes at import time.
$script:SSHAgentSetupOffered = $false
$script:SSHIdentityOffers = @{}

function Invoke-SSHAgentQuery {
    # Noninteractive native boundary; stderr must not preempt exit-code inspection on PS 5.1.
    param([string]$Executable, [string[]]$Arguments)
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = $null
        $lines = @(& $Executable @Arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
        [pscustomobject]@{ ExitCode = $code; Lines = $lines }
    }
    finally { $ErrorActionPreference = $savedPreference }
}

function Get-SSHAgentStatus {
    <# .SYNOPSIS
        Reads Windows service state and probes the current user's agent without changing it.
    #>
    [CmdletBinding()]
    param()
    $windows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    $ssh = Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $add = Get-Command ssh-add -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $service = $null
    if ($windows) { $service = Get-Service -Name ssh-agent -ErrorAction SilentlyContinue }
    $startup = $null
    if ($service) {
        # StartType is not exposed by every PS 5.1 ServiceController implementation.
        try { $startup = (Get-CimInstance Win32_Service -Filter "Name='ssh-agent'" -ErrorAction Stop).StartMode }
        catch { $startup = [string]$service.StartType }
    }
    $accessible = $false
    $identities = @()
    $code = $null
    if ($windows -and $add) {
        try { $query = Invoke-SSHAgentQuery $add.Source @('-l', '-E', 'sha256') }
        catch { $query = [pscustomobject]@{ ExitCode = $null; Lines = @() } }
        $code = $query.ExitCode
        # ssh-add: 0 = identities; 1 = no identities for -l; 2 = cannot contact agent.
        # Do not treat arbitrary exit-1 failures as an empty usable agent.
        $accessible = $code -eq 0 -or ($code -eq 1 -and ($query.Lines -join "`n") -match '(?i)agent has no identities')
        if ($code -eq 0) {
            $identities = @($query.Lines | ForEach-Object {
                if ($_ -match '^\d+\s+(SHA256:\S+)\s+(.*)$') {
                    [pscustomobject]@{ Fingerprint = $Matches[1]; Description = $Matches[2] }
                }
            })
        }
    }
    $state = 'Unavailable'
    if (-not $windows) { $state = 'UnsupportedPlatform' }
    elseif (-not $ssh) { $state = 'SSHMissing' }
    elseif (-not $add) { $state = 'SSHAddMissing' }
    elseif ($accessible) { if ($identities.Count) { $state = 'Ready' } else { $state = 'Empty' } }
    elseif (-not $service) { $state = 'ServiceMissing' }
    elseif ($startup -eq 'Disabled') { $state = 'Disabled' }
    elseif ($service.Status -ne 'Running') { $state = 'Stopped' }
    else { $state = 'Inaccessible' }
    [pscustomobject]@{
        State = $state; Supported = $windows; SSHAvailable = [bool]$ssh; SSHAddAvailable = [bool]$add
        ServiceAvailable = [bool]$service; StartupType = $startup; ServiceStatus = [string]$service.Status
        Accessible = $accessible; Identities = $identities; IdentityCount = $identities.Count; QueryExitCode = $code
    }
}

function Test-SSHAgentAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { return (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
}

function Invoke-SSHAgentServiceChange {
    # Only fixed, local service commands cross UAC. No caller data or keys are interpolated.
    param([ValidateSet('Start', 'Stop')][string]$Action)
    $command = "Start-Service -Name ssh-agent -ErrorAction Stop"
    if ($Action -eq 'Stop') { $command = 'Stop-Service -Name ssh-agent -ErrorAction Stop' }
    else {
        $command = "if ((Get-CimInstance Win32_Service -Filter `"Name='ssh-agent'`" -ErrorAction Stop).StartMode -eq 'Disabled') { Set-Service -Name ssh-agent -StartupType Manual -ErrorAction Stop }; " + $command
    }
    $command = "try { $command; exit 0 } catch { exit 1 }"
    if (Test-SSHAgentAdministrator) {
        if ($Action -eq 'Stop') { Stop-Service ssh-agent -ErrorAction Stop }
        else {
            if ((Get-CimInstance Win32_Service -Filter "Name='ssh-agent'" -ErrorAction Stop).StartMode -eq 'Disabled') {
                Set-Service ssh-agent -StartupType Manual -ErrorAction Stop
            }
            Start-Service ssh-agent -ErrorAction Stop
        }
        return $true
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $process = Start-Process -FilePath "$env:SystemRoot/System32/WindowsPowerShell/v1.0/powershell.exe" `
        -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
    try { return $process.ExitCode -eq 0 }
    finally { $process.Dispose() }
}

function Start-SSHAgentSetup {
    <# .SYNOPSIS
        Offers approved service setup; explicit calls may retry after an automatic offer.
    #>
    [CmdletBinding()]
    param([switch]$Automatic)
    $status = Get-SSHAgentStatus
    if ($status.Accessible) { return $status }
    if (-not $status.Supported -or -not $status.SSHAvailable -or -not $status.SSHAddAvailable -or -not $status.ServiceAvailable) {
        Write-Host "[WARN] SSH Agent: $($status.State). Standard SSH authentication remains available."
        return $status
    }
    if ($Automatic -and $script:SSHAgentSetupOffered) { return $status }
    $script:SSHAgentSetupOffered = $true
    Write-Host "[INFO] SSH Agent: $($status.State)."
    Write-Host 'SSH Agent can reduce repeated private key passphrase prompts by making loaded identities available to SSH clients.'
    Write-Host 'Administrator permission may be required through Windows UAC. A disabled service will use Manual startup; automatic startup is not enabled.'
    if ((Read-Host 'Enable/start SSH Agent? [Y/N]') -notmatch '\A(?i:y|yes)\z') {
        Write-Host '[INFO] Agent setup declined. Continuing with standard SSH authentication.'
        return $status
    }
    try {
        if (-not (Invoke-SSHAgentServiceChange Start)) { Write-Host '[WARN] Agent startup failed. Standard SSH authentication will be used.' }
    }
    catch { Write-Host '[WARN] Agent setup failed or elevation was cancelled. Standard SSH authentication will be used.' }
    $status = Get-SSHAgentStatus
    if (-not $status.Accessible) { Write-Host "[WARN] Agent remains unavailable ($($status.State)). Continuing with standard SSH authentication." }
    return $status
}

function Stop-SSHAgent {
    [CmdletBinding()]
    param()
    $status = Get-SSHAgentStatus
    if (-not $status.Supported -or -not $status.ServiceAvailable) { return $status }
    Write-Host 'Stopping SSH Agent may affect other applications using the same agent. Administrator permission may be required.'
    if ((Read-Host 'Stop SSH Agent? [Y/N]') -match '\A(?i:y|yes)\z') {
        try { $null = Invoke-SSHAgentServiceChange Stop }
        catch { Write-Host '[WARN] Agent stop failed or elevation was cancelled.' }
    }
    Get-SSHAgentStatus
}

function Resolve-SSHAgentTarget {
    <# .SYNOPSIS
        Resolves effective alias identities with ssh -G, preserving explicit agent overrides.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z')][string]$HostAlias)
    $ssh = Get-Command ssh -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $query = Invoke-SSHAgentQuery $ssh.Source @('-G', $HostAlias)
    if ($query.ExitCode -ne 0) { throw 'Unable to resolve effective SSH configuration.' }
    $settings = @{}
    foreach ($line in $query.Lines) {
        if ($line -match '^(\S+)\s+(.*)$') {
            $name = $Matches[1].ToLowerInvariant()
            $settings[$name] = @($settings[$name]) + @($Matches[2]) | Where-Object { $null -ne $_ }
        }
    }
    $agent = [string]($settings['identityagent'] | Select-Object -First 1)
    # Never load the default agent when SSH explicitly selects a different one.
    $canUseAgent = [string]::IsNullOrEmpty($agent) -or $agent -eq 'SSH_AUTH_SOCK'
    if ($env:SSH_AUTH_SOCK) { $canUseAgent = $false }
    $publicKey = ($settings['pubkeyauthentication'] -join '') -notin @('no', 'false')
    $paths = @()
    $missing = @()
    foreach ($configured in @($settings['identityfile'])) {
        $path = ([string]$configured).Trim('"')
        if ($path -eq 'none' -or -not $path) { continue }
        # Expand common identity tokens only; unknown tokens fall back to native SSH.
        $path = $path.Replace('%%', [string][char]1).Replace('%d', $HOME).Replace('%h', ($settings['hostname'] -join '')).Replace('%r', ($settings['user'] -join '')).Replace('%n', $HostAlias)
        if ($path -match '[%$]') { continue }
        $path = $path.Replace([string][char]1, '%')
        if ($path -match '^~[/\\]') { $path = Join-Path $HOME $path.Substring(2) }
        try {
            $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                # A public-only IdentityFile cannot be loaded as a private identity.
                if ([IO.Path]::GetExtension($path) -ine '.pub') { $paths += $path }
            }
            else { $missing += $path }
        }
        catch { continue }
    }
    [pscustomobject]@{
        HostAlias = $HostAlias; IdentityFiles = @($paths | Select-Object -Unique); MissingIdentityFiles = $missing
        CanUseAgent = ($canUseAgent -and $publicKey); IdentityAgent = $agent
        IdentitiesOnly = ($settings['identitiesonly'] -join '') -eq 'yes'; PublicKeyAuthentication = $publicKey
    }
}

function Get-SSHIdentityFingerprint {
    param([Parameter(Mandatory = $true)][string]$Path)
    $keygen = Get-Command ssh-keygen -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $keygen -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    # -l reads public metadata; it does not decrypt or capture a passphrase.
    $query = Invoke-SSHAgentQuery $keygen.Source @('-l', '-E', 'sha256', '-f', $Path)
    if ($query.ExitCode -eq 0 -and ($query.Lines -join "`n") -match '^\d+\s+(SHA256:\S+)') { return $Matches[1] }
    return $null
}

function Get-SSHAgentIdentity {
    [CmdletBinding()]
    param()
    (Get-SSHAgentStatus).Identities
}

function Test-SSHAgentIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $fingerprint = Get-SSHIdentityFingerprint $Path
    if (-not $fingerprint) { return $false }
    return @((Get-SSHAgentIdentity) | Where-Object { $_.Fingerprint -ceq $fingerprint }).Count -gt 0
}

function Add-SSHAgentIdentity {
    <# .SYNOPSIS
        Loads one explicitly selected private identity; OpenSSH handles the passphrase on the terminal.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf) -or [IO.Path]::GetExtension($resolved) -ieq '.pub') { throw 'Select a private key file.' }
    if (Test-SSHAgentIdentity $resolved) { return $true }
    $add = Get-Command ssh-add -CommandType Application -ErrorAction Stop | Select-Object -First 1
    # Inherit the console even when the Boolean return value is captured by a caller.
    $process = Start-Process -FilePath $add.Source -ArgumentList @('"' + $resolved + '"') -NoNewWindow -Wait -PassThru -ErrorAction Stop
    try { $success = $process.ExitCode -eq 0 }
    finally { $process.Dispose() }
    return ($success -and (Test-SSHAgentIdentity $resolved))
}

function Remove-SSHAgentIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $fingerprint = Get-SSHIdentityFingerprint $resolved
    if (-not $fingerprint) { throw 'Cannot identify this key reliably. Select its public key file.' }
    if ((Read-Host "Remove only identity $fingerprint from SSH Agent? [Y/N]") -notmatch '\A(?i:y|yes)\z') { return $false }
    $add = Get-Command ssh-add -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $query = Invoke-SSHAgentQuery $add.Source @('-d', $resolved)
    return ($query.ExitCode -eq 0 -and -not (Test-SSHAgentIdentity $resolved))
}

function Initialize-SSHAuthentication {
    <# .SYNOPSIS
        Opt-in interactive preparation for SSH callers. Always permits standard SSH fallback.
    .DESCRIPTION
        Call only at an interactive boundary. Emits messages on the host stream, no success output.
        Caches offers, never availability or passphrases. Explicit management operations may retry.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$HostAlias, [switch]$Explicit)
    try {
        $target = Resolve-SSHAgentTarget $HostAlias
        if (-not $target.CanUseAgent -or $target.IdentityFiles.Count -eq 0) { return }
        $status = Get-SSHAgentStatus
        if (-not $status.Accessible) { $status = Start-SSHAgentSetup -Automatic:(-not $Explicit) }
        if (-not $status.Accessible) { return }
        # An already loaded configured identity is sufficient; do not offer extra keys.
        foreach ($path in $target.IdentityFiles) { if (Test-SSHAgentIdentity $path) { return } }
        $candidates = @($target.IdentityFiles | Where-Object { $Explicit -or -not $script:SSHIdentityOffers.ContainsKey($_) })
        if (-not $candidates.Count) { return }
        $selected = $null
        if ($candidates.Count -eq 1) { $selected = $candidates[0] }
        else {
            for ($i = 0; $i -lt $candidates.Count; $i++) { Write-Host "$($i + 1). $($candidates[$i])" }
            $number = 0
            $answer = Read-Host 'Select an identity number, or Enter for standard SSH authentication'
            if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $candidates.Count) { $selected = $candidates[$number - 1] }
            if (-not $selected) { foreach ($path in $candidates) { $script:SSHIdentityOffers[$path] = $true }; return }
        }
        $script:SSHIdentityOffers[$selected] = $true
        Write-Host 'Loaded identities can be used by authorized local processes and may remain available after this CLI exits. Manage them appropriately.'
        if ((Read-Host "Load SSH identity '$selected'? [Y/N]") -match '\A(?i:y|yes)\z') {
            if (Add-SSHAgentIdentity $selected) { Write-Host '[OK] SSH identity is loaded.' }
            else { Write-Host '[WARN] Identity loading failed. Continuing with standard SSH authentication.' }
        }
        else { Write-Host '[INFO] Identity loading declined. Continuing with standard SSH authentication.' }
    }
    catch { Write-Host '[WARN] SSH authentication preparation unavailable. Continuing with standard SSH authentication.' }
}
