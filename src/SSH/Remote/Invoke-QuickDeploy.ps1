function New-QuickDeployCommand {
    param([string]$Worker, [hashtable]$Request, [switch]$Terminal, [ref]$StreamHeader)

    $payload = ConvertTo-QuickDeployCompressedData ([Text.Encoding]::UTF8.GetBytes(($Request | ConvertTo-Json -Depth 10 -Compress)))
    $python = 'import base64,gzip,json,lzma,sys,types; raw=base64.b64decode(sys.argv[1][1:]); docker,quick=(lzma if sys.argv[1][0]=="x" else gzip).decompress(raw).split(bytes(1),1); docker_diagnostics=types.ModuleType("devops_docker"); exec(docker,docker_diagnostics.__dict__); exec(quick); result=main(json.loads(gzip.decompress(base64.b64decode(sys.argv[2]))))'
    if ($Terminal) {
        # The attached terminal receives only a launcher. The batch relay streams the worker through the session socket.
        $bootstrap = @'
import base64, gzip, json, lzma, os, re, socket, struct, sys, types
baseline = json.loads(gzip.decompress(base64.b64decode(sys.argv[1])))
token = baseline["Session"]
if not re.fullmatch("[a-f0-9]{32}", token):
    sys.exit(1)
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
    listener.bind("\0devops-quick-session-" + token)
    listener.listen(1)
    listener.settimeout(90)
    channel, _ = listener.accept()
    with channel, channel.makefile("rb") as source:
        channel.settimeout(10)
        _, uid, _ = struct.unpack("3i", channel.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
        if uid != os.geteuid():
            sys.exit(1)
        frame = source.readline(131072)
        if not re.fullmatch(rb"[xg][A-Za-z0-9+/=]+\n", frame):
            sys.exit(1)
        archive = base64.b64decode(frame[1:])
        docker, worker = (lzma if frame[0] == 120 else gzip).decompress(archive).split(bytes(1), 1)
        docker_diagnostics = types.ModuleType("devops_docker")
        exec(docker, docker_diagnostics.__dict__)
        exec(worker)
        os.umask(0o077)
        channel.sendall(b"OK\n")
    listener.settimeout(None)
    serve_session(baseline, listener)
'@
        $encodedBootstrap = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($bootstrap))
        $script = "stty -echo opost onlcr -ocrnl </dev/tty || exit 70`nexec python3 -I -c 'import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))' $encodedBootstrap `"`$2`""
        $encoded = ConvertTo-QuickDeployCompressedData ([Text.Encoding]::UTF8.GetBytes($script))
        $sessionLimit = if ($Request.ProjectServices) { 7200 } else { 900 }
        return "timeout --foreground --kill-after=3s ${sessionLimit}s bash -c 'source <(printf %s $encoded | base64 -d | gzip -dc)' devops-quick bootstrap $payload"
    }
    $limit = switch ($Request.Action) { build_image { 630 }; pull_image { 360 }; build_inputs { 285 }; apply { 155 }; inspect { 140 }; close { 8 }; default { 100 } }
    if ($Request.ProjectServices -and $Request.Action -in 'inspect','apply','verify','backup_binds') {
        $limit += 60 * $Request.ProjectServices.Count
    }
    if ($Request.Recovery -and $Request.Action -ceq 'apply') {
        $limit = 300 + 180 * [Math]::Max(1, @($Request.ProjectServices).Count)
    }
    if ($Request.Action -in 'pending_inspect','pending_apply') { $limit = 600 }
    if ($Request.Action -in 'history_inspect','history_apply') { $limit = 900 }
    $python += '; print(json.dumps(result,sort_keys=True))'
    $prefix = "timeout --kill-after=2s ${limit}s python3 -I -c"
    $encodedPython = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($python))
    $command = "$prefix 'import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))' $encodedPython $Worker $payload"
    if ($command.Length -le 28000 -or -not $StreamHeader) { return $command }
    $StreamHeader.Value = [Text.Encoding]::ASCII.GetBytes("$Worker $payload`n")
    "$prefix 'import base64,sys; sys.argv.extend(sys.stdin.buffer.readline(131072).decode().split()); exec(base64.b64decode(sys.argv.pop(1)))' $encodedPython"
}

function Get-QuickDeployWorkerSource {
    $docker = Join-Path $PSScriptRoot 'Docker/RemoteDocker.py'
    $worker = Join-Path $PSScriptRoot 'Deployment/RemoteQuickDeploy.py'
    $python = Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($python) {
        $encode = 'import base64,lzma,pathlib,sys; data=bytes(1).join(pathlib.Path(path).read_bytes() for path in sys.argv[1:]); print(base64.b64encode(lzma.compress(data)).decode())'
        $encoded = & $python.Source -I -c $encode $docker $worker
        if ($LASTEXITCODE -eq 0 -and $encoded -cmatch '\A[A-Za-z0-9+/=]+\z') { return "x$encoded" }
    }
    'g' + (ConvertTo-QuickDeployCompressedData ([IO.File]::ReadAllBytes($docker) + [byte]0 + [IO.File]::ReadAllBytes($worker)))
}

function ConvertTo-QuickDeployCompressedData {
    param([byte[]]$scriptBytes)
    $buffer = [IO.MemoryStream]::new()
    try {
        $gzip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionMode]::Compress, $true)
        try { $gzip.Write($scriptBytes, 0, $scriptBytes.Length) }
        finally { $gzip.Dispose() }
        [Convert]::ToBase64String($buffer.ToArray())
    } finally { $buffer.Dispose() }
}

function Get-QuickDeployConsoleState {
    $consoleState = @(Get-DevOpsConsoleState)
    if ($consoleState.Count -ne 2 -or [Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
        throw 'Quick Deploy sudo needs an interactive Windows console with terminal input and output. Run Quick Deploy there and retry.'
    }
    $consoleState
}

function Start-QuickDeploySudoSession {
    param([string]$HostAlias, [hashtable]$Request)

    $consoleState = @(Get-QuickDeployConsoleState)
    # The attached OpenSSH process owns keyboard input until it exits.
    $relay = Invoke-SSHCommand -HostAlias $HostAlias -Command 'true' -NoRemoteTerminal -BatchMode
    if (-not $relay.Success) {
        throw 'Quick Deploy could not open its non-interactive SSH channel. Make sure the saved host supports batch authentication, for example through the optional SSH agent.'
    }
    $sessionRequest = $Request.Clone()
    $sessionRequest.Action = 'session'
    $sessionRequest.Session = [guid]::NewGuid().ToString('N')
    $sessionRequest.Remove('BindInputs')
    $command = New-QuickDeployCommand -Request $sessionRequest -Terminal
    if ($command.Length -gt 31000) { throw 'Quick Deploy terminal request is too large.' }
    $terminal = Invoke-SSHCommand -HostAlias $HostAlias -Command $command -QuickDeployTerminal
    [pscustomobject]@{ Id = $sessionRequest.Session; Terminal = $terminal; ConsoleState = $consoleState; Starting = $true }
}

function Stop-QuickDeploySudoSession {
    param([string]$HostAlias, [hashtable]$Request, $Session)

    try {
        if (-not $Session.Terminal.HasExited) {
            $close = $Request.Clone()
            $close.Action = 'close'
            $null = Invoke-QuickDeployWorker -HostAlias $HostAlias -Request $close -SudoSession $Session
            $null = $Session.Terminal.WaitForExit(5000)
        }
    } catch { Write-Verbose 'The Quick Deploy SSH terminal could not be closed.' }
    finally {
        try {
            if (-not $Session.Terminal.HasExited) {
                $Session.Terminal.Kill()
                $null = $Session.Terminal.WaitForExit(5000)
            }
        } finally {
            # OpenSSH restores the console when it exits normally. Cover forced termination too.
            Restore-DevOpsConsoleState $Session.ConsoleState
            $Session.Terminal.Dispose()
        }
    }
}

function Invoke-QuickDeployWorker {
    param([string]$HostAlias, [hashtable]$Request, [byte[]]$Source, [switch]$InteractiveAuthentication, $SudoSession)

    $failure = [pscustomobject]@{ Status = 'TransportUnverified'; Published = $null; ExitCode = $null }
    try {
        $commandRequest = $Request.Clone()
        if ($Request.SudoSocket -and $Request.Action -notin 'cleanup','cleanup_build') {
            $failure.Status = 'SudoSessionLost'
            if (-not $SudoSession) { return $failure }
            if ($SudoSession.Terminal.HasExited) {
                $failure.ExitCode = $SudoSession.Terminal.ExitCode
                if ($failure.ExitCode -eq 70) { $failure.Status = 'SudoTerminalUnavailable' }
                if ($failure.ExitCode -eq 255) { $failure.Status = 'SshFailed' }
                return $failure
            }
            $commandRequest.Session = $SudoSession.Id
            $commandRequest.StartingSession = $SudoSession.Starting
            $SudoSession.Starting = $false
        } else { $commandRequest.Remove('SudoSocket') }
        $header = $null
        $command = New-QuickDeployCommand (Get-QuickDeployWorkerSource) $commandRequest -StreamHeader ([ref]$header)
        if ($header.Length -ge 131072) { return [pscustomobject]@{ Status = 'RequestTooLarge'; Published = $false } }
        $options = @{ HostAlias = $HostAlias; Command = $command; NoRemoteTerminal = $true; BatchMode = ($SudoSession -or -not $InteractiveAuthentication) }
        # Interactive progress uses SSH stderr; the JSON reply stays on stdout.
        $streamProgress = $Request.ShowProgress -and -not $SudoSession -and $Request.Action -in 'apply','verify','history_apply','pending_apply'
        if ($Request.Action -eq 'inspect' -or $header -or $streamProgress) {
            $response = @{ Text = $null }
            $native = Invoke-SSHCommand @options -StreamAction {
                param($inputStream, $outputStream)
                if ($header) { $inputStream.Write($header, 0, $header.Length) }
                if ($Source) { $inputStream.Write($Source, 0, $Source.Length) }
                $inputStream.Flush()
                $reader = [IO.StreamReader]::new($outputStream)
                $response.Text = $reader.ReadToEnd()
            }
            $output = $response.Text
        } else {
            $native = Invoke-SSHCommand @options
            $output = $native.Output
        }
        $failure.ExitCode = $native.ExitCode
        if ($null -eq $native.ExitCode) { return $failure }
        if ($native.ExitCode -eq 255) {
            $failure.Status = 'SshFailed'
            return $failure
        }
        if ($native.ExitCode -ne 0) {
            if ($commandRequest.Session) {
                if ($SudoSession.Terminal.HasExited -and $SudoSession.Terminal.ExitCode -eq 70) {
                    $failure.Status = 'SudoTerminalUnavailable'
                }
                return $failure
            }
            $status = switch ($native.ExitCode) {
                127 { 'RemoteToolsMissing' }
                default { 'TransportUnverified' }
            }
            return [pscustomobject]@{ Status = $status; Published = $null; ExitCode = $native.ExitCode }
        }
        if ($native.StreamFailed) { return $failure }
        $failure.Status = 'InvalidRemoteOutput'
        $frame = ConvertFrom-Json -InputObject $output -ErrorAction Stop
        if ($commandRequest.Session -and $frame.Status -ceq 'SudoSessionLost') {
            $failure.Status = 'SudoSessionLost'
            if ($SudoSession.Terminal.HasExited -and $SudoSession.Terminal.ExitCode -eq 70) {
                $failure.Status = 'SudoTerminalUnavailable'
            }
            return $failure
        }
        if ($frame -is [pscustomobject] -and $frame.Status -cmatch '\A[A-Za-z]+\z' -and $frame.Published -is [bool]) {
            $frame | Add-Member -NotePropertyName ExitCode -NotePropertyValue $native.ExitCode -PassThru
            return
        }
    } catch { Write-Verbose 'Quick Deploy did not receive a valid worker result.' }
    $failure
}

function New-QuickDeployReadinessPlan {
    param([System.Collections.IDictionary]$Plan)

    @{
        Mode = 'Docker'; Deployment = 'First'; AllowCreateTarget = $true; TargetDirectory = $Plan.TargetDirectory
        ImageReference = $Plan.Image; RequireCompose = $true; RequiredPorts = @(); RequiredEndpoints = @(); EnvironmentFiles = @()
    }
}

function Get-QuickDeployInputError {
    param([string]$HostAlias, [System.Collections.IDictionary]$Plan, $Report)

    if (@($Plan.Keys | Where-Object { $_ -notin 'ComposeFile','TargetDirectory','Project','Service','Image','HealthPath','VersionPath','ExpectedVersion','BuildContext','Dockerfile','BuildArgs','ProbePort','ServiceProbes','ManualRecovery' }).Count -or
        ($Plan.Contains('ManualRecovery') -and $Plan.ManualRecovery -isnot [bool]) -or
        ($Plan.Contains('ProbePort') -and ($Plan.ProbePort -cnotmatch '\A[1-9][0-9]{0,4}\z' -or [int]$Plan.ProbePort -gt 65535)) -or
        $HostAlias -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*\z' -or
        $Plan.Project -isnot [string] -or $Plan.Service -isnot [string] -or
        $Plan.Project -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,62}\z' -or
        $Plan.Service -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}\z' -or
        -not (Test-DeploymentRemotePath $Plan.TargetDirectory) -or $Plan.TargetDirectory.Contains(',') -or
        [Text.Encoding]::UTF8.GetByteCount($Plan.TargetDirectory) -gt 4000) {
        return 'Supply a valid saved alias, project, service, and canonical Ubuntu directory without commas and within 4000 UTF-8 bytes.'
    }
    if ($Report) {
        $Report.HostAlias = $HostAlias
        $Report.Project = $Plan.Project
        $Report.Service = $Plan.Service
        $Report.Destination = "$($Plan.TargetDirectory)/compose.yaml"
    }
    $validation = Test-DeploymentPlan (New-QuickDeployReadinessPlan $Plan)
    if (-not $validation.Valid -or ($Plan.Image -cnotmatch '@sha256:[0-9a-f]{64}\z' -and
        ($Plan.Image -cnotmatch ':[A-Za-z0-9_][A-Za-z0-9_.-]*\z' -or $Plan.Image -match ':latest\z'))) {
        return 'Supply a Docker repository reference with an explicit non-latest tag or SHA-256 digest.'
    }
    if ($Report) { $Report.RequestedVersion = $Plan.Image }
    if ($Plan.Contains('ServiceProbes')) {
        try {
            $items = (ConvertFrom-Json $Plan.ServiceProbes -ErrorAction Stop)
            $seen = @{}
            foreach ($item in $items) {
                $part = @{ Project = $Plan.Project; TargetDirectory = $Plan.TargetDirectory; HealthPath = '/' }
                foreach ($prop in $item.PSObject.Properties) {
                    if ($prop.Name -cnotin 'Service','Image','HealthPath','VersionPath','ExpectedVersion','ProbePort' -or
                        $prop.Value -isnot [string]) { throw 'Invalid service probe field.' }
                    $part[$prop.Name] = $prop.Value
                }
                $errorText = Get-QuickDeployInputError $HostAlias $part
                if ($errorText) { return "$($part.Service) - $errorText" }
                if ($seen.ContainsKey($part.Service)) { throw 'Duplicate service.' }
                $seen[$part.Service] = $part.Image
            }
            if ($items.Count -lt 2 -or $seen[$Plan.Service] -cne $Plan.Image) { throw 'Invalid services.' }
        } catch { return 'Supply distinct service probe records with valid image references and HTTP settings.' }
    }
    $endpoint = '\A/(?!/)[A-Za-z0-9._~/\-]{0,255}\z'
    $healthPath = $Plan.HealthPath
    $versionPath = $Plan.VersionPath
    if ($healthPath -isnot [string] -or ($healthPath -cne '-' -and $healthPath -cnotmatch $endpoint) -or
        ($healthPath -ceq '-' -and $versionPath) -or
        ($versionPath -and ($versionPath -isnot [string] -or $versionPath -cnotmatch $endpoint -or
        $Plan.ExpectedVersion -isnot [string] -or -not $Plan.ExpectedVersion -or $Plan.ExpectedVersion.Length -gt 4096)) -or
        (-not $Plan.VersionPath -and $Plan.ExpectedVersion)) {
        return 'Supply a relative HTTP health path and optionally a version path with its expected UTF-8 response. Use paths without queries or credentials.'
    }
}

function Resolve-QuickDeployComposePath {
    param($ComposeFile)

    if ($ComposeFile -isnot [string] -or $ComposeFile -match '[\p{Cc}\p{Cf}]') {
        throw 'Enter a valid local Compose file path.'
    }
    Get-TransferLocalPath $ComposeFile
}

function Resolve-QuickDeployBuildSettings {
    param([System.Collections.IDictionary]$Plan)

    if (-not ($Plan.Contains('BuildContext') -or $Plan.Contains('Dockerfile') -or $Plan.Contains('BuildArgs'))) { return }
    $context = $Plan.BuildContext
    if ($context -isnot [string] -or -not $context.Trim() -or $context -match '[\p{Cc}\p{Cf}]|^[a-z]:(?:[^\\/]|$)') {
        throw 'Supply an explicit local Windows build-context directory.'
    }
    $dockerfile = $Plan.Dockerfile
    if ($dockerfile -isnot [string] -or $dockerfile -eq '-' -or $dockerfile -cnotmatch '\A[A-Za-z0-9_. -]+(?:[\\/][A-Za-z0-9_. -]+)*\z' -or
        $dockerfile -match '(?:^|[\\/])(?:\.{1,2}|[^\\/]*[. ])(?:[\\/]|$)') {
        throw 'Use a relative Dockerfile path within the context, with no dot segments or components ending in a dot or space.'
    }
    $null = Get-TransferLocalPath $dockerfile
    $contextPath = [IO.Path]::GetDirectoryName((Get-TransferLocalPath (Join-Path $context '__devops_context__')))
    $settings = [ordered]@{ BuildContext = $contextPath; Dockerfile = $dockerfile.Replace('\','/') }
    if ($Plan.Contains('BuildArgs')) {
        if ($Plan.BuildArgs -isnot [string] -or $Plan.BuildArgs.Length -gt 1024) {
            throw 'Enter up to 1024 characters of non-secret NAME=value build arguments.'
        }
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $arguments = @($Plan.BuildArgs -split ' +' | Where-Object { $_ })
        foreach ($argument in $arguments) {
            if ($argument -cnotmatch '\A(?<name>[A-Za-z_][A-Za-z0-9_]*)=[A-Za-z0-9_./+,\-]*\z' -or
                $Matches.name -match 'secret|token|passw|passwd|credential|auth|api_?key|private_?key|access_?key|proxy' -or
                -not $names.Add($Matches.name)) {
                throw 'Use unique non-secret NAME=value arguments separated by spaces. Use simple values such as APP_VERSION=v2.'
            }
        }
        if ($arguments.Count) { $settings.BuildArgs = $arguments -join ' ' }
    }
    $settings
}

function New-QuickDeployContextArchive {
    param($Settings, [string]$Path)

    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $python) { throw 'Install Python 3.11 or later on Windows to package a Quick Deploy build context.' }
    $output = & $python.Source -I (Join-Path $PSScriptRoot 'Deployment/PackQuickDeployContext.py') $Settings.BuildContext $Settings.Dockerfile $Path 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'The context packer could not run. Check that Python 3.11 or later is available.' }
    $result = ConvertFrom-Json -InputObject $output -ErrorAction Stop
    if ($result.ArchiveHash -cmatch '\A[a-f0-9]{64}\z' -and $result.IgnoreHash -cmatch '\A[a-f0-9]{64}\z') { return $result }
    throw (Get-QuickDeployReason $result.Error)
}

function Test-QuickDeployComposeSnapshot {
    param([string]$Path, [byte[]]$Source, [string]$EnvironmentHash)

    try {
        if ($EnvironmentHash -and (Get-QuickDeployLocalModel @('--env-snapshot', $Path)).EnvironmentHash -cne $EnvironmentHash) {
            return $false
        }
        if ((Get-TransferLocalFileKind $Path) -ne 'Regular') { return $false }
        $stream = [IO.File]::Open($Path, 'Open', 'Read', 'Read')
        try {
            if ($stream.Length -ne $Source.Length) { return $false }
            $memory = [IO.MemoryStream]::new()
            try {
                Copy-TransferBytes $stream $memory $stream.Length
                [Convert]::ToBase64String($memory.ToArray()) -ceq [Convert]::ToBase64String($Source)
            } finally { $memory.Dispose() }
        } finally { $stream.Dispose() }
    } catch { $false }
}

function Assert-QuickDeployBindInputs {
    param([string]$Path, $Inputs, [string]$Archive)

    $names = @($Inputs.PSObject.Properties.Name)
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $names -Compress)))
    $arguments = @('--binds', $Path, $encoded)
    if ($Archive) { $arguments += $Archive }
    $current = Get-QuickDeployLocalModel $arguments
    if (($current.BindInputs | ConvertTo-Json -Compress) -cne ($Inputs | ConvertTo-Json -Compress)) {
        throw 'The local bind inputs changed after review. Review a fresh plan.'
    }
}

function Invoke-QuickDeployImagePreparation {
    param(
        [hashtable]$Ssh, [hashtable]$Request, $SudoSession, $Build, [string]$Archive, [string]$ArchiveHash,
        [string]$ComposePath, [byte[]]$ComposeBytes, $Report, [switch]$ShowProgress
    )

    $call = $Request.Clone()
    $call.ArchiveHash = $ArchiveHash
    $call.Dockerfile = $Build.Dockerfile
    if ($Build.BuildArgs) { $call.BuildArgs = @($Build.BuildArgs.Split(' ')) }
    $base = if ($Request.Directory -ceq '/tmp') { '/var/tmp' } else { '/tmp' }
    $stage = "$base/.devops-quick-build-$($Request.Token)"
    $Report.Status = 'FAILED'
    $Report.Stage = 'ImageUpload'
    Write-DevOpsMessage 'Uploading the Docker build context' -Progress:$ShowProgress
    $call.Action = 'prepare_build'
    $prepared = Invoke-QuickDeployWorker @Ssh -Request $call -SudoSession $SudoSession
    if ($prepared.Status -cne 'OK') {
        $Report.Reason = Get-QuickDeployReason $prepared.Status
        if ($null -eq $prepared.Published -or $prepared.Status -in 'StateUnverified','OperatorCancelled') {
            $Report.BuildStagingPath = $stage
            $Report.BuildCleanupStatus = 'UNCONFIRMED'
        }
        return $false
    }
    $Report.BuildStagingPath = $stage
    try {
        $transfer = Invoke-RemoteFileTransfer -HostAlias $Ssh.HostAlias -Direction Upload -Source $Archive `
            -Destination "$stage/context.tar.gz" -OverwritePolicy FailIfExists -PrepareAuthentication:$Ssh.InteractiveAuthentication
        if (-not $transfer.Success) {
            $Report.Reason = "Build context upload failed ($($transfer.Status), $($transfer.Code))."
            return $false
        }
        $Report.Stage = 'ImageBuild'
        if (-not (Test-QuickDeployComposeSnapshot $ComposePath $ComposeBytes)) {
            $Report.Reason = 'The local Compose bytes changed after review. Review a fresh plan.'
            return $false
        }
        $reference = if ($Request.BuildImage) { $Request.BuildImage } else { $Request.Image }
        Write-DevOpsMessage "Building $reference" -Progress:$ShowProgress
        $call.Action = 'build_image'
        $built = Invoke-QuickDeployWorker @Ssh -Request $call -SudoSession $SudoSession
        if ($built.Status -cne 'OK') {
            $Report.Reason = Get-QuickDeployReason $built.Status
            return $false
        }
        $digests = @($built.BuildDigests)
        if ($digests.Count -notin 1,2 -or @($digests | Where-Object { $_ -cnotmatch '\Asha256:[a-f0-9]{64}\z' }).Count) {
            $Report.Reason = Get-QuickDeployReason InvalidBuildOutput
            return $false
        }
        $Report.Stage = 'ImageVerification'
        Write-DevOpsMessage "Verifying the image ID for $reference" -Progress:$ShowProgress
        $call.Action = 'verify_image'
        $call.BuildDigests = $digests
        $verified = Invoke-QuickDeployWorker @Ssh -Request $call -SudoSession $SudoSession
        if ($verified.Status -cne 'OK') {
            $Report.Reason = Get-QuickDeployReason $verified.Status
            return $false
        }
        if ($verified.ImageId -cnotmatch '\Asha256:[a-f0-9]{64}\z' -or $verified.ImageId -cnotin $digests) {
            $Report.Reason = Get-QuickDeployReason BuiltImageMismatch
            return $false
        }
        $Report.ApprovedImageId = $verified.ImageId
        $Report.LastVerified = 'Built image ID and requested tag verified on the approved Docker daemon'
        return $true
    } finally {
        $call.Action = 'cleanup_build'
        $removed = Invoke-QuickDeployWorker @Ssh -Request $call
        if ($removed.Status -ceq 'OK') {
            $Report.BuildStagingPath = $null
            $Report.BuildCleanupStatus = 'VERIFIED'
        } else {
            $Report.BuildCleanupStatus = 'UNCONFIRMED'
            $Report.Uncertainty = "Build staging cleanup is unconfirmed ($(Get-QuickDeployReason $removed.Status))."
        }
    }
}

function Get-QuickDeployApprovalPrompt {
    param([string]$Operation, [string]$HostAlias, [string]$Project, [string]$ReleaseId)

    $target = "$HostAlias / $Project"
    switch ($Operation) {
        Deploy { "Apply Quick Deploy to ${target}?" }
        Rollback { "Apply rollback to release $ReleaseId on ${target}?" }
        Restore { "Restore the previous release on ${target}?" }
        ClearPending { "Record the verified running release and clear the pending marker on ${target}?" }
        RecordRelease { "Record the verified running release as the rollback baseline on ${target}?" }
    }
}

function Invoke-QuickDeploy {
    <#
    .SYNOPSIS
        Prepares the reviewed images and deploys the Compose project on a selected Ubuntu host.
    .DESCRIPTION
        ConfirmDeployment receives the preview and an optional reader for the active SSH terminal.
        It must return a single Boolean true to approve writes.
        Defaults to SSH batch mode. PresentPreflight can display the T24 findings before confirmation.
        The interactive menu supplies ApproveDockerSudo to obtain separate, per-run sudo consent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$HostAlias,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$Plan,
        [Parameter(Mandatory=$true)][scriptblock]$ConfirmDeployment,
        [scriptblock]$PresentPreflight,
        [scriptblock]$ApproveDockerSudo,
        [scriptblock]$ReadBuildSettings,
        $ResolvedCompose,
        [switch]$InteractiveAuthentication,
        [switch]$VerifyPendingRelease,
        [switch]$ShowProgress
    )

    $report = [pscustomobject][ordered]@{
        HostAlias = $null; Project = $null; Service = $null; Destination = $null; DeploymentType = $null
        PreviousVersion = $null; PreviousImageId = $null; RequestedVersion = $null; ApprovedImageId = $null
        PublishedBinding = $null; ProbeOrigin = $null; PreflightStatus = 'NOT RUN'; Preflight = $null
        BackupId = $null; BackupLocation = $null; BackupStatus = 'NOT RUN'; BackupVerified = $false
        Stage = 'Inputs'; Status = 'BLOCKED'; Reason = $null; Success = $false; DeploymentOutcome = 'NOT STARTED'
        ComposeOutcome = 'NOT RUN'; ComposePublished = $false; OutcomeCode = $null; ChangedFields = $null
        DockerMode = 'Ordinary'; OrdinaryDockerAccess = 'UNVERIFIED'; SudoDockerAccess = 'NOT REQUESTED'
        InspectionCode = $null; InspectionExitCode = $null
        LastVerified = 'None'; Health = $null; Version = $null; DockerHealth = $null; ObservedImageId = $null
        Observation = $null; StagingPath = $null; BuildStagingPath = $null; BuildCleanupStatus = 'NOT RUN'; BuildSettings = $null
        ImageAction = $null; Uncertainty = $null; Services = $null; Storage = $null
        RollbackStatus = 'SKIPPED'; RollbackReason = $null; RollbackServices = $null; RollbackRuntime = $null
        FailedServices = $null; RecoveryAction = $null
        ReleaseId = $null; AttemptedReleaseId = $null; PendingMarkerCleared = $false; StageCleanup = $null
    }
    $report.Reason = Get-QuickDeployInputError $HostAlias $Plan $report
    if ($report.Reason) { return $report }
    $planSnapshot = $Plan | ConvertTo-Json -Depth 5 -Compress
    $readinessPlan = New-QuickDeployReadinessPlan $Plan
    $healthPath = $Plan.HealthPath
    $versionPath = $Plan.VersionPath
    try {
        $path = Resolve-QuickDeployComposePath $Plan.ComposeFile
        if ((Get-TransferLocalFileKind $path) -ne 'Regular') { throw 'Invalid file' }
        $stream = [IO.File]::Open($path, 'Open', 'Read', 'Read')
        try {
            if ($stream.Length -lt 1 -or $stream.Length -gt 65536) { throw 'Invalid file size' }
            $memory = [IO.MemoryStream]::new()
            try { Copy-TransferBytes $stream $memory $stream.Length; $original = $memory.ToArray() }
            finally { $memory.Dispose() }
        } finally { $stream.Dispose() }
        $source = $original
        $envPath = Join-Path ([IO.Path]::GetDirectoryName($path)) '.env'
        if (-not $ResolvedCompose -and ($Plan.ServiceProbes -or $Plan.HealthPath -ceq '-' -or (Test-Path -LiteralPath $envPath) -or
            [Text.Encoding]::UTF8.GetString($original) -cmatch '\bvolumes\b')) {
            try {
                $discovery = @($path, $Plan.Project)
                if (-not $Plan.ServiceProbes) { $discovery += $Plan.Image }
                $ResolvedCompose = Get-QuickDeployLocalModel $discovery
            }
            catch { $report.Reason = $_.Exception.Message; return $report }
        }
        if ($ResolvedCompose) {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $hash = [BitConverter]::ToString($sha.ComputeHash($original)).Replace('-', '').ToLowerInvariant() }
            finally { $sha.Dispose() }
            if ($ResolvedCompose.Blockers) { $report.Reason = $ResolvedCompose.Blockers -join ' '; return $report }
            if ($hash -cne $ResolvedCompose.SourceHash -or
                ($ResolvedCompose.EnvironmentHash -and (Get-QuickDeployLocalModel @('--env-snapshot', $path)).EnvironmentHash -cne $ResolvedCompose.EnvironmentHash) -or
                (-not $Plan.ServiceProbes -and ($Plan.Service -cne $ResolvedCompose.Service -or $Plan.Image -cne $ResolvedCompose.Image))) {
                $report.Reason = 'Selected Compose inputs changed during discovery. Review the file again.'
                return $report
            }
            $source = [Convert]::FromBase64String($ResolvedCompose.Runtime)
        }
        $versionHash = $null
        if ($versionPath) {
            $expected = [Text.UTF8Encoding]::new($false, $true).GetBytes($Plan.ExpectedVersion.TrimEnd([char[]]"`r`n"))
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $versionHash = [BitConverter]::ToString($sha.ComputeHash($expected)).Replace('-', '').ToLowerInvariant() }
            finally { $sha.Dispose() }
        }
    } catch {
        $report.Reason = 'Use a readable regular local Windows Compose file from 1 to 65536 bytes and a valid UTF-8 version expectation.'
        return $report
    }

    $token = [guid]::NewGuid().ToString('N')
    $request = @{
        Action = 'inspect'; Directory = $Plan.TargetDirectory; Project = $Plan.Project; Service = $Plan.Service
        Image = $Plan.Image; Token = $token; Length = $source.Length; Recovery = $true
        ManualRecovery = ($Plan.ManualRecovery -eq $true)
        HealthPath = $healthPath; VersionPath = $versionPath; VersionHash = $versionHash
    }
    if ($VerifyPendingRelease) { $request.VerifyPendingRelease = $true }
    $ssh = @{ HostAlias = $HostAlias; InteractiveAuthentication = $InteractiveAuthentication }
    $jobs = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if ($Plan.ServiceProbes -or $ResolvedCompose.Storage -or $Plan.HealthPath -ceq '-') {
        $probes = if ($Plan.ServiceProbes) { ConvertFrom-Json $Plan.ServiceProbes } else { [pscustomobject]$Plan }
        if (@($probes).Count -ne $ResolvedCompose.Services.Count) { $report.Reason = 'Service selection changed.'; return $report }
        $request.ProjectServices = @(foreach ($item in $ResolvedCompose.Services) {
            $probe = $probes | Where-Object Service -ceq $item.Service
            if ($probe.Image -cne $item.Image -or ($item.Ports.Count -and -not $probe.HealthPath) -or
                ($probe.HealthPath -ceq '-' -and -not $item.DockerHealth) -or
                (-not $item.Ports.Count -and ($probe.HealthPath -or $probe.VersionPath -or $probe.ProbePort))) {
                $report.Reason = "Review the image and HTTP checks for $($item.Service)."
                break
            }
            $settings = @{}
            if (-not $Plan.ServiceProbes -and $Plan.BuildContext) {
                foreach ($key in 'BuildContext','Dockerfile','BuildArgs') {
                    if ($Plan.Contains($key)) { $settings[$key] = $Plan[$key] }
                }
            } else {
                foreach ($prop in $item.Build.PSObject.Properties) { $settings[$prop.Name] = $prop.Value }
            }
            $definition = $item.Build | ConvertTo-Json -Compress
            if ($jobs.ContainsKey($item.Image)) {
                $job = $jobs[$item.Image]
                if ($settings.Count -and $job.Settings.Count -and $job.Definition -cne $definition) {
                    $report.Reason = "$($job.Services -join ', ') and $($item.Service) have conflicting builds for $($item.Image)."
                    break
                }
                if ($settings.Count) { $job.Settings = $settings; $job.Definition = $definition }
                $job.Services += $item.Service
            } else {
                $jobs.Add($item.Image, @{ Image = $item.Image; Settings = $settings; Definition = $definition; Services = @($item.Service) })
            }
            $check = @{ Service = $item.Service; Image = $item.Image; HealthPath = $probe.HealthPath; ProbePort = $probe.ProbePort }
            if ($probe.HealthPath -ceq '-') { $check.DockerHealthOnly = $true; $check.Remove('HealthPath') }
            if ($probe.VersionPath) {
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $check.VersionHash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($probe.ExpectedVersion.TrimEnd([char[]]"`r`n")))).Replace('-','').ToLowerInvariant() }
                finally { $sha.Dispose() }
                $check.VersionPath = $probe.VersionPath
            }
            $check
        })
        if ($report.Reason) { return $report }
    } else { $jobs.Add($Plan.Image, @{ Image = $Plan.Image; Settings = $Plan }) }
    $bindInputs = $ResolvedCompose.BindInputs
    $hasBinds = $bindInputs -and $bindInputs.PSObject.Properties.Name
    if ($hasBinds) { $request.BindInputs = $bindInputs }
    if ($Plan.ProbePort) { $request.ProbePort = $Plan.ProbePort }
    $sudoSession = $null
    $archive = $null
    $repacked = $null
    $effectiveFile = $null
    $bindArchive = $null
    try {
        $report.Stage = 'Inspect'
        if ($ShowProgress) {
            Show-DevOpsHeader 'Progress' -Section
            Write-DevOpsMessage 'Inspecting Docker and the selected project' -Progress
        }
        if ($InteractiveAuthentication) { Initialize-SSHAuthentication -HostAlias $HostAlias }
        $approved = Invoke-QuickDeployWorker @ssh -Request $request -Source $source
        $report.InspectionCode = $approved.Status
        $report.InspectionExitCode = $approved.ExitCode
        if ($approved.OrdinaryAccess) { $report.OrdinaryDockerAccess = $approved.OrdinaryAccess }
        if ($approved.Status -ceq 'PermissionDenied' -and $approved.SudoSocket -cmatch '\A[a-f0-9]{64}\z' -and
            $null -ne $approved.Uid) {
            $report.OrdinaryDockerAccess = 'RESTRICTED'
            $report.SudoDockerAccess = 'AVAILABLE WITH CONSENT'
            if (-not ($InteractiveAuthentication -and $ApproveDockerSudo)) {
                $report.Reason = 'The SSH account was denied access to the verified local Docker socket. Use the interactive Quick Deploy menu to authorize sudo.'
                return $report
            }
            $consent = & $ApproveDockerSudo $HostAlias
            if ($consent -isnot [bool] -or -not $consent) {
                $report.SudoDockerAccess = if ($consent -is [bool]) { 'DECLINED' } else { 'CANCELLED' }
                $report.Reason = 'Ordinary Docker access is restricted and sudo permission was not granted.'
                return $report
            }
            $report.DockerMode = 'Sudo'
            $request.SudoSocket = $approved.SudoSocket
            $request.ExpectedUid = $approved.Uid
            try { $sudoSession = Start-QuickDeploySudoSession $HostAlias $request }
            catch {
                $report.SudoDockerAccess = 'UNVERIFIED'
                $report.InspectionCode = 'SudoTerminalUnavailable'
                $report.InspectionExitCode = $null
                $report.Reason = "Quick Deploy could not start sudo in this terminal. $($_.Exception.Message)"
                return $report
            }
            $ssh.InteractiveAuthentication = $false
            $approved = Invoke-QuickDeployWorker @ssh -Request $request -Source $source -SudoSession $sudoSession
            $report.SudoDockerAccess = if ($approved.Status -ceq 'OK' -or $approved.SudoAccess -ceq 'VERIFIED') { 'VERIFIED' } else { 'UNVERIFIED' }
            $report.InspectionCode = $approved.Status
            $report.InspectionExitCode = $approved.ExitCode
        }
        if ($approved.Status -cne 'OK') {
            if ($approved.Status -ceq 'OperatorCancelled') { $report.Status = 'CANCELLED' }
            $report.Reason = Get-QuickDeployReason $approved.Status
            if ($approved.Changed) { $report.Reason += " ($($approved.Changed -join ', '))" }
            return $report
        }
        if ($VerifyPendingRelease) {
            if ($approved.PendingReview -cnotmatch '\A[a-f0-9]{64}\z') {
                $report.Reason = Get-QuickDeployReason 'InvalidRemoteOutput'
                return $report
            }
            $report.Stage = 'Confirmation'
            $report.Services = $approved.Services
            $operation = if ($approved.HadPendingMarker) { 'ClearPending' } else { 'RecordRelease' }
            $preview = [pscustomobject]@{
                Target = $HostAlias; Project = $Plan.Project; Directory = $Plan.TargetDirectory; ComposeFile = $path
                ActiveComposeSHA256 = $approved.ComposeSHA256; Services = $approved.Services
                ApprovalPrompt = Get-QuickDeployApprovalPrompt $operation $HostAlias $Plan.Project
                Action = if ($approved.HadPendingMarker) { 'Record the verified running release and clear the pending marker.' }
                    else { 'Record the verified running release as the rollback baseline.' }
            }
            $terminalApproval = @{}
            $readApproval = $null
            if ($sudoSession) {
                $readApproval = {
                    if (-not $terminalApproval.ContainsKey('Approved')) {
                        $terminalRequest = $request.Clone()
                        $terminalRequest.Action = 'confirm'
                        $terminalRequest.ConfirmPrompt = $preview.ApprovalPrompt
                        $reply = Invoke-QuickDeployWorker @ssh -Request $terminalRequest -SudoSession $sudoSession
                        $terminalApproval.Approved = $reply.Status -ceq 'OK' -and $reply.Approved -is [bool] -and $reply.Approved
                    }
                    $terminalApproval.Approved
                }
            }
            $confirmation = & $ConfirmDeployment $preview $readApproval
            if ($confirmation -isnot [bool] -or -not $confirmation -or ($sudoSession -and -not (& $readApproval))) {
                $report.Status = 'CANCELLED'
                $report.Reason = 'Release verification confirmation was declined or cancelled.'
                return $report
            }
            $report.Stage = 'Recheck'
            if (($Plan | ConvertTo-Json -Depth 5 -Compress) -cne $planSnapshot -or
                -not (Test-QuickDeployComposeSnapshot $path $original $ResolvedCompose.EnvironmentHash)) {
                $report.Reason = 'The known-good Compose inputs changed after review.'
                return $report
            }
            if ($hasBinds) {
                try { Assert-QuickDeployBindInputs $path $bindInputs }
                catch { $report.Reason = $_.Exception.Message; return $report }
            }
            $request.PendingReview = $approved.PendingReview
            if ($ShowProgress) {
                Show-DevOpsHeader 'Progress' -Section
                Write-DevOpsMessage 'Revalidating the running release before recording it' -Progress
            }
            $cleared = Invoke-QuickDeployWorker @ssh -Request $request -Source $source -SudoSession $sudoSession
            if ($cleared.Status -cne 'OK' -or $cleared.Published -ne $true -or $cleared.PendingReview -cne $approved.PendingReview) {
                $code = if ($cleared.Status -ceq 'OK') { 'InvalidRemoteOutput' } else { $cleared.Status }
                $report.Reason = Get-QuickDeployReason $code
                if ($null -eq $cleared.Published -or $cleared.Published) { $report.Status = 'UNVERIFIED' }
                return $report
            }
            $report.Stage = 'Complete'; $report.Status = 'SUCCESS'; $report.Success = $true
            $report.PendingMarkerCleared = $cleared.HadPendingMarker -eq $true
            $report.ReleaseId = $cleared.ReleaseId
            $report.LastVerified = if ($cleared.HadPendingMarker) { 'Running release verified and pending marker cleared' }
                else { 'Running release verified and recorded as the rollback baseline' }
            $report.Services = $cleared.Services
            return $report
        }
        if ($report.DockerMode -eq 'Ordinary') { $report.OrdinaryDockerAccess = 'VERIFIED' }
        $report.DeploymentType = $approved.Previous.Type
        $report.ApprovedImageId = $approved.Model.ImageId
        $report.InspectionCode = $approved.ImageStatus
        if ($approved.ImageStatus -ceq 'OK' -and $report.ApprovedImageId -cnotmatch '\Asha256:[a-f0-9]{64}\z') {
            $report.InspectionCode = 'InvalidImageOutput'
            $report.Reason = Get-QuickDeployReason $report.InspectionCode
            return $report
        }
        $report.PublishedBinding = "$($approved.Model.HostIP):$($approved.Model.Port) -> $($approved.Model.ContainerPort)/tcp"
        $report.ProbeOrigin = "Ubuntu target loopback http://127.0.0.1:$($approved.Model.Port)"
        $report.LastVerified = 'Intended Compose model and previous project state observed'
        $readinessPlan.Deployment = $report.DeploymentType
        $readinessPlan.AllowCreateTarget = $report.DeploymentType -eq 'First'
        $readinessPlan.MinimumFreeBytes = [long]$source.Length
        $readinessPlan.MinimumFreeInodes = 3
        if ($hasBinds) {
            foreach ($item in $bindInputs.PSObject.Properties.Value) {
                $readinessPlan.MinimumFreeBytes += 3 * [long]$item.Bytes + 4096 * [long]$item.Entries
                $readinessPlan.MinimumFreeInodes += 3 * [long]$item.Entries
            }
            $readinessPlan.MinimumFreeBytes += 10240
        }
        $bindings = if ($approved.Model.Bindings) { $approved.Model.Bindings } else { $approved.Model }
        $oldBindings = if ($approved.Previous.Model.Bindings) { $approved.Previous.Model.Bindings } else { $approved.Previous.Model }
        $stoppedPorts = @()
        if ($request.ProjectServices) {
            $bindings = $approved.Model.Bindings
            $oldBindings = $approved.Previous.Model.Bindings
            $stoppedPorts = @($approved.Previous.Model.Services | Where-Object {
                $approved.Previous.Runtime.($_.Service).State
            } | ForEach-Object { $_.Bindings.Port })
            $report.PublishedBinding = @($bindings | ForEach-Object { "$($_.HostIP):$($_.Port) -> $($_.ContainerPort)/tcp" }) -join ', '
            $report.ProbeOrigin = 'Ubuntu target loopback for each configured HTTP probe'
        }
        elseif ($approved.Previous.Runtime.State) { $stoppedPorts = @($oldBindings.Port) }
        $readinessPlan.RequiredPorts = @($bindings | Where-Object {
            $_.Port -notin $oldBindings.Port -or $_.Port -in $stoppedPorts
        } | ForEach-Object { [int]$_.Port })
        if ($report.DeploymentType -eq 'Update') {
            # For a reused port, only Docker can attribute the existing binding to this Compose project.
            $readinessPlan.BackupFiles = @($report.Destination)
            $report.PreviousVersion = $approved.Previous.Model.Image
            $report.PreviousImageId = $approved.Previous.Runtime.ImageId
            if ($request.ProjectServices) { $report.PreviousVersion = $approved.Previous.Model.FileHash }
        }
        if ($request.ProjectServices) {
            $rows = @($approved.Model.Services)
            if ($rows.Count -ne $request.ProjectServices.Count) { $report.Reason = 'Incomplete project inspection.'; return $report }
            foreach ($spec in $request.ProjectServices) {
                $row = @($rows | Where-Object Service -ceq $spec.Service)
                if ($row.Count -ne 1 -or $row[0].Image -cne $spec.Image -or
                    $row[0].ImageStatus -cnotin 'OK','ImageUnavailable' -or
                    ($row[0].ImageStatus -ceq 'OK' -and $row[0].ImageId -cnotmatch '^sha256:[a-f0-9]{64}$')) {
                    $report.Reason = "Unverified image inspection for $($spec.Service)."
                    return $report
                }
            }
        }
        $report.Stage = 'Preflight'
        $missingImage = $approved.ImageStatus -ceq 'ImageUnavailable'
        $dockerOptions = @{}
        if ($approved.ImageStatus -cin 'OK','ImageUnavailable') {
            $dockerOptions.QuickDeployImageState = if ($missingImage) { 'Missing' } else { 'Cached' }
        }
        $dockerCheck = @{ Status = $null; ImageFailure = $null }
        if ($sudoSession) {
            $dockerOptions.DockerSudoSocket = $request.SudoSocket
            $dockerOptions.QuickDeployDockerCheck = {
                $probe = $request.Clone()
                $probe.Action = 'preflight'
                $probe.ExpectedDaemon = $approved.Identity.Daemon
                $probe.Approved = @{ Model = $approved.Model }
                $result = Invoke-QuickDeployWorker @ssh -Request $probe -SudoSession $sudoSession
                $dockerCheck.Status = $result.Status
                $cache = $result.Checks | Where-Object Check -eq ImageCache
                if ($cache.Reason) {
                    $dockerCheck.ImageFailure = $cache.Reason
                    $cache | Add-Member -NotePropertyName Message -NotePropertyValue (Get-QuickDeployReason $cache.Reason)
                }
                [pscustomobject]@{ Checks = $result.Checks; FailureMessage = if ($result.Status -cne 'OK') { Get-QuickDeployReason $result.Status } }
            }
        }
        if ($ShowProgress) { Write-DevOpsMessage 'Checking deployment readiness' -Progress }
        $preflight = Invoke-DeploymentPreflight @ssh @dockerOptions -Plan $readinessPlan
        $report.Preflight = $preflight
        $report.PreflightStatus = $preflight.Status
        if ($PresentPreflight) { $null = & $PresentPreflight $preflight }
        if ($dockerCheck.Status -and $dockerCheck.Status -cne 'OK') {
            if ($dockerCheck.Status -ceq 'OperatorCancelled') { $report.Status = 'CANCELLED' }
            $report.Reason = Get-QuickDeployReason $dockerCheck.Status
            return $report
        }
        if ($approved.ImageStatus -cnotin 'OK','ImageUnavailable' -or
            ($dockerCheck.ImageFailure -and -not ($missingImage -and $dockerCheck.ImageFailure -ceq 'ImageUnavailable')) -or
            ($missingImage -and $sudoSession -and $dockerCheck.ImageFailure -cne 'ImageUnavailable')) {
            $report.Stage = 'Image'
            $imageFailure = if ($approved.ImageStatus -cnotin 'OK','ImageUnavailable') { $approved.ImageStatus }
                elseif ($dockerCheck.ImageFailure) { $dockerCheck.ImageFailure } else { 'ImageStateChanged' }
            $report.InspectionCode = $imageFailure
            $report.Reason = Get-QuickDeployReason $imageFailure
            if ($imageFailure -ceq 'ImageUnavailable') {
                $report.Reason += " Review a fresh plan for '$($request.Image)'."
            }
            return $report
        }
        if ($preflight.Status -notin @('READY','READY WITH WARNINGS') -or $preflight.Blockers.Count) {
            $report.Reason = "Deployment blocked on $HostAlias. Resolve the required checks listed above, then rerun Quick Deploy."
            return $report
        }
        $sshFinding = $preflight.Checks | Where-Object Check -eq 'SSH'
        if ($null -eq $sshFinding.Evidence.EffectiveUid -or $sshFinding.Evidence.EffectiveUid -ne $approved.Identity.Uid) {
            $report.Reason = 'Readiness and Docker checks reported different SSH accounts. Check the saved SSH profile and rerun Quick Deploy.'
            return $report
        }
        $report.LastVerified = 'T24 readiness, target project state and intended local image'
        $report.ImageAction = if ($missingImage) { 'Build settings required' } else { 'Reuse verified cached image' }
        $build = $null
        foreach ($job in $jobs.Values) {
            $cacheMiss = $missingImage
            if ($request.ProjectServices) {
                $row = $approved.Model.Services | Where-Object Image -ceq $job.Image | Select-Object -First 1
                $cacheMiss = $row.ImageStatus -ceq 'ImageUnavailable'
            }
            if (-not $cacheMiss) { continue }
            $report.Stage = 'Image'
            $report.LastVerified = 'T24 readiness, target project state and confirmed image cache miss'
            if (-not $request.ProjectServices) { $report.ApprovedImageId = $null }
            try {
                $canBuild = -not $job.Image.Contains('@')
                $build = if ($canBuild) { Resolve-QuickDeployBuildSettings $job.Settings }
                if ($canBuild -and -not $build) {
                    $folder = [IO.Path]::GetDirectoryName($path)
                    if ((Get-TransferLocalFileKind (Join-Path $folder 'Dockerfile')) -eq 'Regular') {
                        $build = Resolve-QuickDeployBuildSettings @{ BuildContext = $folder; Dockerfile = 'Dockerfile' }
                    }
                }
                if ($canBuild -and -not $build -and $ReadBuildSettings) {
                    $terminalInput = $null
                    if ($sudoSession) {
                        $terminalInput = {
                            $inputRequest = $request.Clone()
                            $inputRequest.Action = 'build_inputs'
                            Invoke-QuickDeployWorker @ssh -Request $inputRequest -SudoSession $sudoSession
                        }
                    }
                    $inputs = & $ReadBuildSettings $job.Image $terminalInput
                    if ($inputs) { $build = Resolve-QuickDeployBuildSettings $inputs }
                    else {
                        $report.Status = 'CANCELLED'
                        $report.Reason = 'The requested image is absent and build setup was cancelled.'
                        return $report
                    }
                }
                if (-not $build) {
                    $job.Pull = $true
                    $report.ImageAction = 'Pull on Ubuntu'
                    continue
                }
                $archive = [IO.Path]::GetTempFileName()
                $snapshot = New-QuickDeployContextArchive $build $archive
                $job.Archive = $archive
                $job.Build = $build
                $job.Snapshot = $snapshot
                if (-not $Plan.ServiceProbes) { $report.BuildSettings = $build }
                $report.ImageAction = 'Upload context and build on Ubuntu'
            } catch {
                $report.Reason = $_.Exception.Message
                return $report
            }
        }

        $staging = "$($request.Directory)/.devops-quick-$token/compose.yaml"
        $bindStaging = "$($staging.Substring(0, $staging.LastIndexOf('/')))/binds.tar"
        $replacedBinds = @($approved.Model.BindPlan.PSObject.Properties | Where-Object { $_.Value.Action -ceq 'Replace' })
        $backupId = $null
        if ($report.DeploymentType -eq 'First') { $report.BackupStatus = 'NOT APPLICABLE' }
        else { $backupId = [guid]::NewGuid().ToString('N') }
        $preview = [pscustomobject][ordered]@{
            Target = $HostAlias; Project = $report.Project; Service = $report.Service; Type = $report.DeploymentType
            ReleaseId = $token
            ComposeFile = $path; EffectiveModelHash = $approved.Model.ModelHash
            EnvironmentFile = $(if ($ResolvedCompose.EnvironmentHash -and $ResolvedCompose.EnvironmentHash -cne 'absent') { $envPath })
            EffectiveService = $(if ($ResolvedCompose) { $ResolvedCompose.Summary | ConvertTo-Json -Depth 8 -Compress })
            PublishedPorts = @($bindings | ForEach-Object { "$($_.HostIP):$($_.Port) -> $($_.ContainerPort)/tcp" }) -join ', '
            PreviousVersion = $report.PreviousVersion; PreviousImageId = $report.PreviousImageId
            IntendedVersion = $report.RequestedVersion; ImageAction = $report.ImageAction
            IntendedImageId = if ($build) { 'PENDING BUILD' } elseif ($jobs[$request.Image].Pull) { 'PENDING PULL' } else { $report.ApprovedImageId }
            BuildContext = $build.BuildContext; Dockerfile = $build.Dockerfile; BuildArgs = $build.BuildArgs
            Destination = $report.Destination; PublishedBinding = $report.PublishedBinding
            Staging = $staging; ProbeOrigin = $report.ProbeOrigin
            HealthPath = $healthPath; VersionPath = $versionPath
            DockerMode = $report.DockerMode; OrdinaryDockerAccess = $report.OrdinaryDockerAccess; SudoDockerAccess = $report.SudoDockerAccess
            Backup = if ($backupId) { "Create and verify $backupId for $($report.Destination)" } else { 'NOT APPLICABLE' }
        }
        if ($request.ProjectServices) {
            $report.Services = @(foreach ($row in $approved.Model.Services) {
                $name = $row.Service
                $prior = $approved.Previous.Model.Services | Where-Object Service -ceq $name
                $runtime = $approved.Previous.Runtime.$name
                $job = $jobs[$row.Image]
                $spec = $request.ProjectServices | Where-Object { $_.Service -ceq $name }
                [pscustomobject]@{
                    Service = $name; CurrentImage = $prior.Image; CurrentImageId = $runtime.ImageId; CurrentContainer = $runtime.Container
                    ContainerName = $row.ContainerName; SharedMemoryBytes = $row.ShmSize
                    Image = $row.Image; IntendedImageId = $(if ($job.Build) { 'PENDING BUILD' } elseif ($job.Pull) { 'PENDING PULL' } else { $row.ImageId })
                    Action = $(if ($job.Build) { 'Build' } elseif ($job.Pull) { 'Pull on Ubuntu' } else { 'Reuse cached image' })
                    BuildContext = $job.Build.BuildContext; Dockerfile = $job.Build.Dockerfile; BuildArgs = $job.Build.BuildArgs
                    BuildArchiveSHA256 = $job.Snapshot.ArchiveHash
                    Change = $(if (-not $prior) { 'Create' } elseif ($prior.ConfigDigest -cne $row.ConfigDigest -or $runtime.ImageId -cne $row.ImageId -or
                        @($row.Mounts | Where-Object { $_.Type -ceq 'bind' -and $approved.Model.BindPlan.($_.Source).Action -ceq 'Replace' }).Count) { 'Update' } else { 'Unchanged' })
                    Bindings = @($row.Bindings | ForEach-Object { "$($_.HostIP):$($_.Port) -> $($_.ContainerPort)/tcp" }) -join ', '
                    ProbePort = $row.Port; Health = $(if ($spec.DockerHealthOnly) { 'Docker health check' } elseif ($spec.HealthPath) { $spec.HealthPath } else { 'No HTTP probe' }); Version = $spec.VersionPath; VersionResponseSHA256 = $spec.VersionHash
                }
            })
            $preview = $preview | Select-Object Target,Project,Type,ReleaseId,ComposeFile,EnvironmentFile,EffectiveModelHash,Destination,Staging,DockerMode,Backup
            $preview | Add-Member -NotePropertyName Services -NotePropertyValue $report.Services
        }
        if ($ResolvedCompose.Storage) {
            $storage = @(foreach ($row in $approved.Model.Services) {
                foreach ($mount in $row.Mounts) {
                    [pscustomobject]@{
                        Service = $row.Service; Type = $mount.Type; Source = $mount.Source; Target = $mount.Target; ReadOnly = $mount.ReadOnly
                        Destination = if ($mount.Type -ceq 'bind') { "$($request.Directory)/$($mount.Source)" } else { $mount.Source }
                        Action = if ($mount.Type -ceq 'bind') { $approved.Model.BindPlan.($mount.Source).Action }
                            elseif ($approved.Previous.VolumeState.($mount.Source)) { 'Reuse existing Docker volume' } else { 'Create with Compose' }
                    }
                }
            })
            $report.Storage = $storage
            $preview | Add-Member -NotePropertyName Storage -NotePropertyValue $storage
            if ($replacedBinds.Count) { $preview.Backup += " and prior bind inputs: $($replacedBinds.Name -join ', ')" }
        }
        if ($approved.Rollback) {
            $preview | Add-Member -NotePropertyName RollbackReadiness -NotePropertyValue $approved.Rollback.Status
            $preview | Add-Member -NotePropertyName RollbackServices -NotePropertyValue ($approved.Rollback.Services -join ', ')
            if ($approved.Previous.Model.FileHash) {
                $preview | Add-Member -NotePropertyName PreviousComposeSHA256 -NotePropertyValue $approved.Previous.Model.FileHash
            }
            $preview | Add-Member -NotePropertyName RollbackPolicy -NotePropertyValue $(if ($approved.Rollback.Status -ceq 'READY') {
                'Approval permits one attempt after confirmed changes fail. Restore the verified Compose and bind backup, recreate affected services with their exact previous images, and verify previous probes. Backup and previous health are rechecked before active changes.'
            } else {
                $reason = Get-QuickDeployReason $approved.Rollback.Blocker
                if ($approved.Rollback.BlockedServices) { "$reason Services: $($approved.Rollback.BlockedServices -join ', ')." }
                else { $reason }
            })
        }
        if ($report.DeploymentType -ceq 'Update' -and $approved.Rollback -and
            $approved.Rollback.Status -cnotin 'READY','FIX ONLY' -and -not $request.ManualRecovery) {
            $preview | Add-Member -NotePropertyName ApprovalBlocked -NotePropertyValue (Get-QuickDeployReason 'RollbackNotReady')
            $null = & $ConfirmDeployment $preview $null
            $report.Stage = 'Plan'
            $report.InspectionCode = 'RollbackNotReady'
            $report.RollbackReason = $approved.Rollback.Blocker
            $report.Reason = "$($preview.ApprovalBlocked) $($preview.RollbackPolicy)"
            return $report
        }
        $report.Stage = 'Confirmation'
        $terminalConfirmation = @{}
        $readTerminalConfirmation = $null
        if ($sudoSession) {
            $readTerminalConfirmation = {
                if (-not $terminalConfirmation.ContainsKey('Result')) {
                    $approval = $request.Clone()
                    $approval.Action = 'confirm'
                    $approval.ConfirmPrompt = Get-QuickDeployApprovalPrompt Deploy $HostAlias $Plan.Project
                    $terminalConfirmation.Result = Invoke-QuickDeployWorker @ssh -Request $approval -SudoSession $sudoSession
                }
                $terminalConfirmation.Result.Status -ceq 'OK' -and
                    $terminalConfirmation.Result.Approved -is [bool] -and $terminalConfirmation.Result.Approved
            }
        }
        $confirmation = & $ConfirmDeployment $preview $readTerminalConfirmation
        if ($terminalConfirmation.ContainsKey('Result')) {
            $response = $terminalConfirmation.Result
            if ($response.Status -cne 'OK' -or $response.Approved -isnot [bool]) {
                $code = if ($response.Status -and $response.Status -cne 'OK') { $response.Status } else { 'InvalidRemoteOutput' }
                if ($code -ceq 'OperatorCancelled') { $report.Status = 'CANCELLED' }
                $report.Reason = Get-QuickDeployReason $code
                if ($code -cnotin 'ConfirmationTimedOut','OperatorCancelled','SudoTerminalUnavailable','RequestTooLarge') {
                    $report.Status = 'UNVERIFIED'
                    $report.DeploymentOutcome = 'UNVERIFIED'
                    $report.Uncertainty = 'The terminal approval was not acknowledged. Check the target state before retrying.'
                }
                return $report
            }
            if (-not $response.Approved) { $confirmation = $false }
        }
        if ($confirmation -isnot [bool] -or -not $confirmation) {
            $report.Status = 'CANCELLED'
            $report.Reason = 'Deployment confirmation was declined or cancelled.'
            return $report
        }
        if ($ShowProgress) { Show-DevOpsHeader 'Progress' -Section }
        Write-DevOpsMessage 'Validating the approved plan' -Progress:$ShowProgress

        $report.Stage = 'Recheck'
        if (($Plan | ConvertTo-Json -Depth 5 -Compress) -cne $planSnapshot -or
            -not (Test-QuickDeployComposeSnapshot $path $original $ResolvedCompose.EnvironmentHash)) {
            $report.Reason = 'Deployment inputs, local Compose bytes, or the project .env changed after review. Review a fresh plan.'
            return $report
        }
        if ($hasBinds) {
            try {
                $bindArchive = [IO.Path]::GetTempFileName()
                Assert-QuickDeployBindInputs $path $bindInputs $bindArchive
            } catch { $report.Reason = $_.Exception.Message; return $report }
        }
        foreach ($job in $jobs.Values) {
            if (-not $job.Build) { continue }
            $build = $job.Build
            $snapshot = $job.Snapshot
            try {
                $repacked = [IO.Path]::GetTempFileName()
                $latest = New-QuickDeployContextArchive $build $repacked
                if ($latest.ArchiveHash -cne $snapshot.ArchiveHash -or $latest.IgnoreHash -cne $snapshot.IgnoreHash) {
                    throw 'The build context or Docker ignore rules changed after review. Review a fresh plan.'
                }
                [IO.File]::Delete($repacked)
                $repacked = $null
            } catch {
                $report.Reason = $_.Exception.Message
                return $report
            }
        }
        $current = Invoke-QuickDeployWorker @ssh -Request $request -Source $source -SudoSession $sudoSession
        if ($current.Status -cne 'OK' -or $current.ImageStatus -cne $approved.ImageStatus) {
            $code = if ($current.Status -cne 'OK') { $current.Status }
                elseif ($current.ImageStatus -ceq 'OK') { 'ImageStateChanged' } else { $current.ImageStatus }
            if ($code -ceq 'OperatorCancelled') { $report.Status = 'CANCELLED' }
            $report.Reason = Get-QuickDeployReason $code
            if ($current.Changed) { $report.Reason += " ($($current.Changed -join ', '))" }
            return $report
        }
        foreach ($field in @('Identity','Previous','Model','Rollback')) {
            if (($current.$field | ConvertTo-Json -Depth 10 -Compress) -cne ($approved.$field | ConvertTo-Json -Depth 10 -Compress)) {
                $report.Reason = "Approved $field changed after confirmation."
                if ($field -eq 'Model') {
                    $report.ChangedFields = @($approved.Model.PSObject.Properties.Name | Where-Object { $approved.Model.$_ -cne $current.Model.$_ })
                    $report.Reason += " Changed fields: $($report.ChangedFields -join ', ')."
                }
                return $report
            }
        }
        $request.Remove('Length')
        $request.Approved = @{ Identity = $approved.Identity; Model = $approved.Model; Previous = $approved.Previous; Rollback = $approved.Rollback }
        foreach ($job in $jobs.Values) {
            if ($job.Pull) {
                $report.Stage = 'ImagePull'
                Write-DevOpsMessage "Pulling $($job.Image) on Ubuntu" -Progress:$ShowProgress
                $pullRequest = $request.Clone()
                $pullRequest.Action = 'pull_image'
                $pullRequest.PullImage = $job.Image
                $pulled = Invoke-QuickDeployWorker @ssh -Request $pullRequest -SudoSession $sudoSession
                if ($pulled.Status -cne 'OK' -or $pulled.ImageId -cnotmatch '\Asha256:[a-f0-9]{64}\z') {
                    $report.Status = 'FAILED'
                    $code = if ($pulled.Status -ceq 'OK') { 'PulledImageMismatch' } else { $pulled.Status }
                    $report.Reason = "$(Get-QuickDeployReason $code) Image $($job.Image)."
                    return $report
                }
                $report.ApprovedImageId = $pulled.ImageId
                $report.LastVerified = 'Pulled image identity verified on Ubuntu'
            } elseif ($job.Build) {
                $buildRequest = $request.Clone()
                if ($request.ProjectServices) { $buildRequest.BuildImage = $job.Image }
                if (-not (Invoke-QuickDeployImagePreparation $ssh $buildRequest $sudoSession $job.Build $job.Archive $job.Snapshot.ArchiveHash $path $original $report -ShowProgress:$ShowProgress)) {
                    if ($request.ProjectServices) { $report.Reason += " Image $($job.Image) for $($job.Services -join ', ')." }
                    return $report
                }
            } else {
                continue
            }
            foreach ($row in $request.Approved.Model.Services | Where-Object Image -ceq $job.Image) {
                $row.ImageId = $report.ApprovedImageId
                $row.ImageStatus = 'OK'
            }
            if ($job.Image -ceq $request.Image) { $request.Approved.Model | Add-Member -NotePropertyName ImageId -NotePropertyValue $report.ApprovedImageId -Force }
            if (($Plan | ConvertTo-Json -Depth 5 -Compress) -cne $planSnapshot -or
                -not (Test-QuickDeployComposeSnapshot $path $original $ResolvedCompose.EnvironmentHash)) {
                $report.Status = 'BLOCKED'
                $report.Stage = 'Recheck'
                $report.Reason = 'Deployment inputs or local Compose bytes changed after review. Review a fresh plan.'
                return $report
            }
        }
        if ($request.ProjectServices) { $report.ApprovedImageId = $request.Approved.Model.ImageId }
        if ($backupId) {
            $report.Stage = 'Backup'
            if ($sudoSession -and $sudoSession.Terminal.HasExited) {
                $report.Reason = Get-QuickDeployReason SudoSessionLost
                return $report
            }
            $report.BackupId = $backupId
            Write-DevOpsMessage 'Creating and verifying the backup' -Progress:$ShowProgress
            $backup = Invoke-RemoteBackup @ssh -Operation Create -SourcePath $readinessPlan.BackupFiles -BackupId $backupId -ApplicationVersion $report.PreviousVersion
            $report.BackupStatus = $backup.Status
            $report.BackupLocation = $backup.Location
            if (-not $backup.Success -or -not $backup.IntegrityVerified) {
                $report.Status = if ($backup.Status -in 'Unverified','SshFailure') { 'UNVERIFIED' } else { 'FAILED' }
                $report.Reason = 'T23b did not confirm creation and integrity of the required backup.'
                if ($report.Status -eq 'UNVERIFIED') {
                    $report.DeploymentOutcome = 'UNVERIFIED'
                    $report.Uncertainty = 'Check the backup ID on the target to determine whether creation finished before retrying.'
                }
                return $report
            }
            $verified = Invoke-RemoteBackup @ssh -Operation Verify -BackupId $backupId
            $report.BackupStatus = $verified.Status
            if (-not $verified.Success -or -not $verified.IntegrityVerified) {
                $report.Status = if ($verified.Status -in 'Unverified','SshFailure') { 'UNVERIFIED' } else { 'FAILED' }
                $report.Reason = 'Independent T23b verification of the published backup failed.'
                if ($report.Status -eq 'UNVERIFIED') { $report.Uncertainty = 'The backup was created. Independent integrity verification is unconfirmed.' }
                return $report
            }
            $request.BackupId = $backupId
            if ($replacedBinds.Count) {
                $request.Action = 'backup_binds'
                $bindBackup = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession
                if ($bindBackup.Status -cne 'OK') {
                    $report.BackupStatus = $bindBackup.Status
                    $report.Status = if ($null -eq $bindBackup.Published) { 'UNVERIFIED' } else { 'FAILED' }
                    $report.Reason = 'Backup of the active Ubuntu bind inputs could not be confirmed.'
                    return $report
                }
            } else {
                $report.BackupVerified = $true
                $report.LastVerified = 'Required update backup created and independently verified'
                if ($ShowProgress) { Write-DevOpsMessage 'Backup verified' -Progress }
            }
        }

        $report.Stage = 'PrepareStaging'
        $request.Action = 'prepare'
        $prepared = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession
        if ($prepared.Status -cne 'OK') {
            if ($prepared.Status -ceq 'BackupContentMismatch') { $report.BackupStatus = $prepared.Status }
            $report.Status = if ($null -eq $prepared.Published -or $prepared.Status -in 'TransportUnverified','StateUnverified','SshFailed','SudoSessionLost','InvalidRemoteOutput','OperatorCancelled') { 'UNVERIFIED' } else { 'FAILED' }
            $report.Reason = Get-QuickDeployReason $prepared.Status
            if ($report.Status -eq 'UNVERIFIED') {
                $report.DeploymentOutcome = 'UNVERIFIED'
                $report.StagingPath = $staging
                $report.Uncertainty = 'Staging directory creation is unconfirmed. Check the target before retrying.'
            }
            return $report
        }
        if ($replacedBinds.Count) {
            $report.BackupVerified = $true
            $report.LastVerified = 'Previous Compose configuration and bind backup verified'
            if ($ShowProgress) { Write-DevOpsMessage 'Compose and bind backup verified' -Progress }
        }
        $report.StagingPath = $staging
        $cleanup = $true
        try {
            $report.Stage = 'Transfer'
            if ($sudoSession -and $sudoSession.Terminal.HasExited) {
                $report.Status = 'FAILED'
                $report.Reason = Get-QuickDeployReason SudoSessionLost
                return $report
            }
            if (-not (Test-QuickDeployComposeSnapshot $path $original $ResolvedCompose.EnvironmentHash)) {
                $report.Reason = 'The selected Compose file or project .env changed. Review a fresh plan.'
                return $report
            }
            $upload = $path
            if ($ResolvedCompose) {
                $effectiveFile = [IO.Path]::GetTempFileName()
                [IO.File]::WriteAllBytes($effectiveFile, $source)
                $upload = $effectiveFile
            }
            if ($ShowProgress) { Write-DevOpsMessage 'Uploading the reviewed Compose file' -Progress }
            $transfer = Invoke-RemoteFileTransfer -HostAlias $HostAlias -Direction Upload -Source $upload -Destination $staging `
                -OverwritePolicy FailIfExists -PrepareAuthentication:$ssh.InteractiveAuthentication
            if (-not $transfer.Success) {
                $cleanup = -not ($transfer.PublicationUnconfirmed -or $transfer.CleanupStatus -in 'Failed','Unconfirmed')
                $report.Status = if ($cleanup) { 'FAILED' } else { 'UNVERIFIED' }
                $report.Reason = "The Compose upload to staging failed ($($transfer.Status), $($transfer.Code))."
                if (-not $cleanup) {
                    $report.DeploymentOutcome = 'UNVERIFIED'
                    $report.Uncertainty = 'Check the staging location on the server for a partial upload before retrying.'
                }
                return $report
            }
            $report.LastVerified = 'T22 published the private staged copy'
            if ($hasBinds) {
                $transfer = Invoke-RemoteFileTransfer -HostAlias $HostAlias -Direction Upload -Source $bindArchive -Destination $bindStaging `
                    -OverwritePolicy FailIfExists -PrepareAuthentication:$ssh.InteractiveAuthentication
                if (-not $transfer.Success) {
                    $cleanup = -not ($transfer.PublicationUnconfirmed -or $transfer.CleanupStatus -in 'Failed','Unconfirmed')
                    $report.Status = if ($cleanup) { 'FAILED' } else { 'UNVERIFIED' }
                    $report.Reason = "The bind input upload to staging failed ($($transfer.Status), $($transfer.Code))."
                    if (-not $cleanup) { $report.Uncertainty = 'Bind staging is unconfirmed. Inspect the target before retrying.' }
                    return $report
                }
            }
            $report.Stage = 'Apply'
            if (($Plan | ConvertTo-Json -Depth 5 -Compress) -cne $planSnapshot -or
                -not (Test-QuickDeployComposeSnapshot $path $original $ResolvedCompose.EnvironmentHash)) {
                $report.Reason = 'Deployment inputs changed before Compose apply. Review a fresh plan.'
                return $report
            }
            if ($hasBinds) {
                try { Assert-QuickDeployBindInputs $path $bindInputs }
                catch { $report.Reason = $_.Exception.Message; return $report }
            }
            $request.Action = 'apply'
            if ($ShowProgress) {
                Write-DevOpsMessage 'Checking the staged deployment' -Progress
                $request.ShowProgress = $true
            }
            $report.AttemptedReleaseId = $token
            $applied = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession
            if ($approved.Rollback -and $applied.Status -ceq 'OK' -and -not $applied.Rollback) {
                $applied = [pscustomobject]@{ Status = 'InvalidRemoteOutput'; Published = $null }
            }
            $report.OutcomeCode = if ($applied.Failure) { $applied.Failure } elseif ($applied.Status -cne 'OK') { $applied.Status }
            $report.ComposePublished = if ($applied.ComposePublished -is [bool]) { $applied.ComposePublished }
                elseif ($applied.Status -ceq 'OK' -and -not $applied.Failure) { $true }
                elseif ($applied.Published -eq $false) { $false }
                elseif ($applied.Published -eq $true -and $report.OutcomeCode -in 'ComposeUpFailed','ComposeUnconfirmed') { $true }
            $report.ReleaseId = $applied.ReleaseId
            if ($approved.Rollback) {
                $report.RollbackStatus = if ($applied.Rollback) { $applied.Rollback.Status }
                    elseif ($backupId -and ($applied.Published -or $null -eq $applied.Published)) { 'MANUAL REQUIRED' }
                    else { 'SKIPPED' }
                $report.RollbackServices = if ($applied.Rollback) { $applied.Rollback.Services -join ', ' } else { $approved.Rollback.Services -join ', ' }
                $report.RollbackRuntime = $applied.Rollback.Runtime
                if ($applied.Rollback.Reason) { $report.RollbackReason = Get-QuickDeployReason $applied.Rollback.Reason }
                if (($applied.Published -or $null -eq $applied.Published) -and $report.RollbackStatus -cne 'VERIFIED' -and
                    ($applied.Failure -or $applied.Status -cne 'OK')) {
                    $cleanup = $false
                    $backupAction = if ($backupId) { " Verify backup $backupId in Backup Management and review recovery.json under that backup ID." }
                    $report.RecoveryAction = "Inspect the active Compose file, bind sources, service IDs and volume attachments on $HostAlias before changing anything.$backupAction Confirm data compatibility and service health before clearing the pending marker."
                }
            }
            if ($applied.Failure) {
                $report.Stage = $applied.FailureStage
                $report.Reason = Get-QuickDeployReason $applied.Failure
                $report.FailedServices = $applied.FailureServices -join ', '
                $report.Status = if ($applied.Failure -in 'ComposeUnconfirmed','StateUnverified','TimedOut','DaemonConnectionFailed','SudoFailed','SudoAuthenticationRequired','SudoCommandFailed','DaemonIdentityUnverified' -or
                    ($applied.Published -and $applied.Failure -ceq 'OperatorCancelled')) { 'UNVERIFIED' }
                    elseif ($applied.Failure -ceq 'OperatorCancelled') { 'CANCELLED' } else { 'FAILED' }
                if ($applied.Failure -ceq 'BackupContentMismatch') {
                    $report.BackupStatus = $applied.Failure; $report.BackupVerified = $false
                }
                if ($applied.Published) {
                    $report.DeploymentOutcome = $report.Status
                    $report.ComposeOutcome = if ($report.Stage -cne 'Apply') { 'COMPLETED' }
                        elseif ($applied.Failure -ceq 'ComposeUpFailed') { 'FAILED' }
                        elseif ($report.ComposePublished -ne $false) { 'UNVERIFIED' }
                        else { 'NOT RUN' }
                    $report.LastVerified = if ($report.RollbackStatus -ceq 'VERIFIED') { 'Previous configuration, runtime, mounts and required probes verified' }
                        elseif ($report.Stage -cne 'Apply') { 'Approved Compose file published and Compose up returned successfully' }
                        else { 'Active deployment changes started' }
                }
                $report.Observation = $applied.Observation
                if ($applied.Verification.Services) { $report.Services = $applied.Verification.Services }
                $report.Health = $applied.Verification.Health
                $report.Version = $applied.Verification.Version
                return $report
            }
            if ($applied.Status -cne 'OK') {
                if ($applied.Status -ceq 'BackupContentMismatch') {
                    $report.BackupStatus = $applied.Status
                    $report.BackupVerified = $false
                }
                $unverified = $null -eq $applied.Published -or $applied.Status -in 'TransportUnverified','ComposeUnconfirmed','StateUnverified','SshFailed','SudoSessionLost','InvalidRemoteOutput' -or
                    ($applied.Published -and $applied.Status -in 'SudoFailed','SudoAuthenticationRequired','SudoCommandFailed','SudoSessionLost','DaemonIdentityUnverified','OperatorCancelled')
                $report.Status = if ($unverified) { 'UNVERIFIED' } elseif ($applied.Status -ceq 'OperatorCancelled') { 'CANCELLED' } else { 'FAILED' }
                $report.Reason = Get-QuickDeployReason $applied.Status
                $report.ChangedFields = $applied.Changed
                if ($request.ProjectServices) { $report.Reason += " Project services: $($request.ProjectServices.Service -join ', ')." }
                if ($applied.Published -or $unverified) {
                    $cleanup = -not ($unverified -or $ResolvedCompose.Storage -or $report.RecoveryAction)
                    $report.DeploymentOutcome = 'UNVERIFIED'
                    $report.ComposeOutcome = if ($applied.Status -eq 'ComposeUpFailed') { 'FAILED' }
                        elseif ($report.ComposePublished -ne $false) { 'UNVERIFIED' }
                        else { 'NOT RUN' }
                    if ($applied.Published) { $report.LastVerified = 'Active deployment changes started' }
                    if ($applied.Status -notin 'SudoFailed','SudoAuthenticationRequired','SudoCommandFailed','SudoSessionLost','DaemonIdentityUnverified','OperatorCancelled') {
                        $request.Action = 'observe'
                        $report.Observation = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession
                        if ($request.ProjectServices -and $report.Observation.Status -ceq 'OK' -and $report.Observation.Services) {
                            $report.Services = $report.Observation.Services
                        }
                    }
                    $report.Uncertainty = 'Active Compose, workload and storage changes may be unconfirmed. Inspect the current target and backup before retrying.'
                }
                return $report
            }

            $report.Stage = 'Verify'
            $report.ComposeOutcome = 'COMPLETED'
            $report.LastVerified = 'Approved Compose file published and Compose up returned successfully'
            $report.DeploymentOutcome = 'UNVERIFIED'
            $request.Action = 'verify'
            $request.HealthPath = $healthPath
            if ($versionPath) { $request.VersionPath = $versionPath; $request.VersionHash = $versionHash }
            $checked = if ($applied.Verification) { $applied.Verification } else { Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession }
            $request.Remove('ShowProgress')
            if ($applied.Verification) { $checked | Add-Member -NotePropertyName Status -NotePropertyValue 'OK' }
            if ($checked.Status -cne 'OK') {
                $report.OutcomeCode = $checked.Status
                if ($ResolvedCompose.Storage) { $cleanup = $false }
                $report.Status = if ($checked.Status -in 'TransportUnverified','StateUnverified','SshFailed','SudoSessionLost','InvalidRemoteOutput') { 'UNVERIFIED' } elseif ($checked.Status -ceq 'OperatorCancelled') { 'CANCELLED' } else { 'FAILED' }
                $report.Reason = Get-QuickDeployReason $checked.Status
                if ($checked.Status -notin 'SudoFailed','SudoAuthenticationRequired','SudoCommandFailed','SudoSessionLost','DaemonIdentityUnverified','OperatorCancelled') {
                    $request.Action = 'observe'
                    $report.Observation = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $sudoSession
                }
                $report.Uncertainty = 'Application readiness remains unverified. Inspect the current project and backup before retrying.'
                return $report
            }
            if ($request.ProjectServices) {
                $report.Services = $checked.Services
                $failures = @(foreach ($spec in $request.ProjectServices) {
                    $row = @($checked.Services | Where-Object Service -ceq $spec.Service)
                    $expected = $request.Approved.Model.Services | Where-Object Service -ceq $spec.Service
                    $reason = if ($row.Count -ne 1) { 'Missing or duplicate service result' }
                        elseif ($row[0].Status -cne 'PASS') { if ($row[0].Reason) { $row[0].Reason } else { 'Service state unverified' } }
                        elseif ($row[0].Image -cne $spec.Image -or $row[0].ImageId -cne $expected.ImageId) { 'Running image mismatch' }
                        elseif ($row[0].Container -cnotmatch '^[a-f0-9]{64}$') { 'Container identity unverified' }
                        elseif ($spec.DockerHealthOnly -and $row[0].DockerHealth -cne 'healthy') { 'Docker health check failed' }
                        elseif ($spec.HealthPath -and $row[0].Health.Status -cne 'PASS') { 'HTTP health check failed' }
                        elseif ($spec.VersionPath -and ($row[0].Version.Status -cne 'PASS' -or $row[0].Version.ResponseMatched -ne $true)) { 'HTTP version check failed' }
                    if ($reason) {
                        if ($row.Count -eq 1) {
                            $row[0].Status = 'FAIL'
                            $row[0] | Add-Member -NotePropertyName Reason -NotePropertyValue $reason -Force
                        }
                        "$($spec.Service) ($($spec.Image)) - $reason"
                    }
                })
                if ($failures.Count -or $checked.Services.Count -ne $request.ProjectServices.Count) {
                    $report.Status = 'FAILED'; $report.Reason = "Project verification failed - $($failures -join ', ')."
                    if ($ResolvedCompose.Storage) {
                        if ($checked.StorageVerified -eq $true) {
                            $report.Storage = $checked.Storage
                            $report.LastVerified = 'Running containers and storage verified'
                        }
                        else {
                            $cleanup = $false
                            $report.Uncertainty = 'Storage verification is incomplete. Inspect the current target and backup before retrying.'
                        }
                    }
                    return $report
                }
                if ($ResolvedCompose.Storage) {
                    if ($checked.Storage.Count -ne $report.Storage.Count) {
                        $cleanup = $false
                        $report.Status = 'UNVERIFIED'
                        $report.Reason = 'The worker did not confirm every reviewed mount.'
                        $report.Uncertainty = 'Inspect current Compose, containers, storage and the backup before retrying.'
                        return $report
                    }
                    $report.Storage = $checked.Storage
                }
                $report.Stage = 'Complete'; $report.Status = 'SUCCESS'; $report.Success = $true
                $report.DeploymentOutcome = 'VERIFIED'; $report.LastVerified = 'All required service checks passed'
                return $report
            }
            $report.ObservedImageId = $checked.Runtime.ImageId
            $report.DockerHealth = $checked.DockerHealth
            $report.Health = $checked.Health
            $report.Version = $checked.Version
            $report.LastVerified = 'Expected Compose service and approved image running'
            if ($checked.Health.Status -cne 'PASS') {
                $report.Status = 'FAILED'; $report.Stage = 'Health'; $report.Reason = 'The loopback health endpoint did not return HTTP 2xx.'
                $report.OutcomeCode = 'HttpHealthFailed'
                return $report
            }
            $report.LastVerified = 'Expected service and image running, with HTTP health verified'
            if ($versionPath -and $checked.Version.Status -cne 'PASS') {
                $report.Status = 'FAILED'; $report.Stage = 'Version'
                $report.Reason = if ($checked.Version.ResponseMatched -eq $false) { 'The version endpoint response did not match the approved expectation.' }
                    else { 'The version endpoint did not return a verifiable HTTP response.' }
                return $report
            }
            $report.Stage = 'Complete'; $report.Status = 'SUCCESS'; $report.Success = $true
            $report.DeploymentOutcome = 'VERIFIED'
            $report.LastVerified = 'Expected service, image and required HTTP probes verified'
            return $report
        } finally {
            if ($cleanup) {
                $request.Action = 'cleanup'
                $removed = Invoke-QuickDeployWorker @ssh -Request $request
                if ($removed.Status -ceq 'OK') { $report.StagingPath = $null }
                else {
                    $report.StageCleanup = 'UNVERIFIED'
                    $report.Uncertainty = "$($report.Uncertainty) Private staging cleanup is unconfirmed.".Trim()
                }
            }
        }
    } finally {
        foreach ($file in (@($archive, $repacked, $effectiveFile, $bindArchive) + @($jobs.Values | ForEach-Object { $_.Archive }))) {
            if ($file) {
                try { [IO.File]::Delete($file) }
                catch { $report.Uncertainty = "$($report.Uncertainty) Local temporary file cleanup is unconfirmed.".Trim() }
            }
        }
        if ($sudoSession) { Stop-QuickDeploySudoSession $HostAlias $request $sudoSession }
    }
}

function Invoke-QuickDeployPendingRecovery {
    param([string]$HostAlias, [string]$Project, [string]$Directory, [string]$BackupId,
        [scriptblock]$ApproveDockerSudo, [scriptblock]$ConfirmRecovery, [switch]$InspectOnly, [switch]$ShowProgress)

    if ($Project -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,62}\z' -or -not (Test-DeploymentRemotePath $Directory) -or
        $Directory.Contains(',') -or [Text.Encoding]::UTF8.GetByteCount($Directory) -gt 4000 -or
        ($BackupId -and $BackupId -cnotmatch '\A[a-f0-9]{32}\z')) {
        throw 'Supply a valid Compose project, canonical Ubuntu directory, and an optional 32-character backup ID.'
    }
    $request = @{
        Action = 'pending_inspect'; Directory = $Directory; Project = $Project; Service = 'web'
        Token = [guid]::NewGuid().ToString('N'); BackupId = $BackupId; Recovery = $true
    }
    $ssh = @{ HostAlias = $HostAlias; InteractiveAuthentication = $true }
    $session = $null
    try {
        Initialize-SSHAuthentication -HostAlias $HostAlias
        $review = Invoke-QuickDeployWorker @ssh -Request $request
        if ($review.Status -ceq 'PermissionDenied' -and $review.SudoSocket -cmatch '\A[a-f0-9]{64}\z' -and
            $null -ne $review.Uid -and $ApproveDockerSudo -and (& $ApproveDockerSudo $HostAlias) -eq $true) {
            $request.SudoSocket = $review.SudoSocket
            $request.ExpectedUid = $review.Uid
            $session = Start-QuickDeploySudoSession $HostAlias $request
            $ssh.InteractiveAuthentication = $false
            $review = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $session
        }
        if ($InspectOnly -or $review.Status -cne 'OK' -or $review.Disposition -cnotin 'UNLOCK','RESTORE') { return $review }
        if ($review.Review -cnotmatch '\A[a-f0-9]{64}\z') { return [pscustomobject]@{ Status = 'InvalidRemoteOutput' } }
        $approved = & $ConfirmRecovery $review ([bool]$session)
        if ($approved -isnot [bool] -or -not $approved) { return [pscustomobject]@{ Status = 'OperatorCancelled' } }
        if ($session) {
            $approval = $request.Clone()
            $approval.Action = 'confirm'
            $operation = if ($review.Disposition -ceq 'RESTORE') { 'Restore' } else { 'ClearPending' }
            $approval.ConfirmPrompt = Get-QuickDeployApprovalPrompt $operation $HostAlias $Project
            $confirmation = Invoke-QuickDeployWorker @ssh -Request $approval -SudoSession $session
            if ($confirmation.Status -cne 'OK') { return $confirmation }
            if ($confirmation.Approved -isnot [bool] -or -not $confirmation.Approved) {
                return [pscustomobject]@{ Status = 'OperatorCancelled' }
            }
        }
        $request.Action = 'pending_apply'
        $request.Review = $review.Review
        if ($ShowProgress) {
            Show-DevOpsHeader 'Progress' -Section
            $request.ShowProgress = $true
            if ($review.Disposition -ceq 'RESTORE') { Write-DevOpsMessage 'Preparing to restore the previous release' -Progress }
            else { Write-DevOpsMessage 'Revalidating the running release' -Progress }
        }
        Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $session
    } finally {
        if ($session) { Stop-QuickDeploySudoSession -HostAlias $HostAlias -Request $request -Session $session }
    }
}

function Get-DeploymentIdPrefix {
    param([string]$Id, [string[]]$OtherIds)

    if (-not $Id) { return }
    $length = [Math]::Min(8, $Id.Length)
    foreach ($other in $OtherIds) {
        if (-not $other -or $other -ceq $Id) { continue }
        while ($length -lt $Id.Length -and $other.StartsWith($Id.Substring(0, $length), [StringComparison]::Ordinal)) {
            $length++
        }
    }
    $Id.Substring(0, $length)
}

function Invoke-QuickDeployHistory {
    param([string]$HostAlias, $Project, [scriptblock]$ApproveDockerSudo, [scriptblock]$SelectRelease,
        [scriptblock]$ConfirmRollback, [switch]$ShowProgress, [scriptblock]$ShowRollbackDetails)

    $request = @{ Action = 'history_projects'; Directory = '/'; Project = 'discovery'; Service = 'web'
        Token = [guid]::NewGuid().ToString('N'); Recovery = $true }
    if ($Project) {
        if ($Project.Project -cnotmatch '\A[a-z0-9][a-z0-9_-]{0,62}\z' -or
            -not (Test-DeploymentRemotePath $Project.Directory) -or $Project.Directory.Contains(',')) {
            return [pscustomobject]@{ Status = 'InvalidRemoteOutput' }
        }
        $request.Action = 'history_inspect'
        $request.Directory = $Project.Directory
        $request.Project = $Project.Project
    }
    $ssh = @{ HostAlias = $HostAlias; InteractiveAuthentication = $true }
    $session = $null
    try {
        Initialize-SSHAuthentication -HostAlias $HostAlias
        $result = Invoke-QuickDeployWorker @ssh -Request $request
        if ($result.Status -ceq 'PermissionDenied' -and $result.SudoSocket -cmatch '\A[a-f0-9]{64}\z' -and
            $null -ne $result.Uid -and $ApproveDockerSudo -and (& $ApproveDockerSudo $HostAlias) -eq $true) {
            $request.SudoSocket = $result.SudoSocket
            $request.ExpectedUid = $result.Uid
            $session = Start-QuickDeploySudoSession $HostAlias $request
            $ssh.InteractiveAuthentication = $false
            $result = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $session
        }
        if ($result.Status -cne 'OK' -or -not $Project) { return $result }
        $resumeSudo = [bool]$session
        if ($resumeSudo) {
            # The attached SSH process reads console input. Release it before showing the local menu.
            try { Stop-QuickDeploySudoSession -HostAlias $HostAlias -Request $request -Session $session }
            finally { $session = $null }
        }
        $selected = & $SelectRelease $result
        if ($selected -ceq 'verify' -and $result.CanVerify) { return [pscustomobject]@{ Status = 'VerifyPending' } }
        if (-not $selected) { return [pscustomobject]@{ Status = 'OperatorCancelled' } }
        $selectedEntry = $result.Releases | Where-Object { $_.ReleaseId -ceq $selected -and $_.Available -eq $true }
        if ($selected -cnotmatch '\A[a-f0-9]{32}\z' -or -not $selectedEntry) {
            return [pscustomobject]@{ Status = 'ReleaseMetadataUnavailable' }
        }
        $request.ReleaseId = $selected
        if ($resumeSudo) { $session = Start-QuickDeploySudoSession $HostAlias $request }
        $plan = Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $session
        if ($plan.Status -cne 'OK') {
            return ($plan | Add-Member -NotePropertyName RollbackStage -NotePropertyValue 'Review' -PassThru)
        }
        if ($plan.Review -cnotmatch '\A[a-f0-9]{64}\z') {
            return [pscustomobject]@{ Status = 'InvalidRemoteOutput'; RollbackStage = 'Review' }
        }
        if ($plan.ReleaseId -cne $selected -or $plan.Project -cne $request.Project -or $plan.Directory -cne $request.Directory -or
            $plan.SelectedBackupId -cnotmatch '\A[a-f0-9]{32}\z' -or $plan.SelectedBackupId -cne $selectedEntry.BackupId) {
            return [pscustomobject]@{ Status = 'RollbackTargetChanged'; RollbackStage = 'Review'; Published = $false }
        }
        $releaseIds = @($result.Releases.ReleaseId) + @($plan.CurrentReleaseId)
        $backupIds = @($result.Releases.BackupId) + @($plan.BackupId)
        $shortRelease = Get-DeploymentIdPrefix $selected $releaseIds
        $reviewedBackupId = $plan.SelectedBackupId
        $review = $plan.Review
        $target = [pscustomobject]@{
            Server = $HostAlias; Project = $request.Project; Directory = $request.Directory
            ReleaseId = $selected; BackupId = $reviewedBackupId; ShortRelease = $shortRelease
            ShortCurrentRelease = Get-DeploymentIdPrefix $plan.CurrentReleaseId $releaseIds
            ShortBackup = Get-DeploymentIdPrefix $reviewedBackupId $backupIds
        }
        $approved = & $ConfirmRollback $plan ([bool]$session) $target
        if ($approved -isnot [bool] -or -not $approved) { return [pscustomobject]@{ Status = 'OperatorCancelled' } }
        if ($session) {
            $approval = $request.Clone()
            $approval.Action = 'confirm'
            $approval.ConfirmPrompt = if ($ShowRollbackDetails) { "Apply rollback to ${shortRelease}?" }
                else { Get-QuickDeployApprovalPrompt Rollback $HostAlias $request.Project $selected }
            $approval.ConfirmDetails = [bool]$ShowRollbackDetails
            do {
                $confirmation = Invoke-QuickDeployWorker @ssh -Request $approval -SudoSession $session
                if ($confirmation.Status -cne 'OK') {
                    return ($confirmation | Add-Member -NotePropertyName RollbackStage -NotePropertyValue 'Confirmation' -PassThru)
                }
                $showDetails = $ShowRollbackDetails -and $confirmation.Details -eq $true
                if ($showDetails) { $null = & $ShowRollbackDetails $plan $target }
            } while ($showDetails)
            if ($confirmation.Approved -isnot [bool] -or -not $confirmation.Approved) {
                return [pscustomobject]@{ Status = 'OperatorCancelled' }
            }
        }
        if ($target.Server -cne $ssh.HostAlias -or $target.Project -cne $request.Project -or
            $target.Directory -cne $request.Directory -or $target.ReleaseId -cne $selected -or
            $target.BackupId -cne $reviewedBackupId -or $plan.Project -cne $request.Project -or
            $plan.Directory -cne $request.Directory -or $plan.ReleaseId -cne $selected -or
            $plan.SelectedBackupId -cne $reviewedBackupId -or $plan.Review -cne $review) {
            return [pscustomobject]@{ Status = 'RollbackTargetChanged'; RollbackStage = 'Confirmation'; Published = $false }
        }
        $request.Action = 'history_apply'
        $request.Review = $review
        if ($ShowProgress) {
            Show-DevOpsHeader 'Progress' -Section
            Write-DevOpsMessage 'Checking the reviewed release' -Progress
            $request.ShowProgress = $true
        }
        Invoke-QuickDeployWorker @ssh -Request $request -SudoSession $session
    } finally {
        if ($session) { Stop-QuickDeploySudoSession -HostAlias $HostAlias -Request $request -Session $session }
    }
}

function Get-QuickDeployReason {
    param([string]$Code)
    switch -CaseSensitive ($Code) {
        RollbackTargetChanged { 'The reviewed server, project, directory, or restore point changed. Select the release and review it again.' }
        InvalidCompose { 'Installed Compose did not validate the file.' }
        ServiceRemovalBlocked { 'The incoming release removes existing project services. Removal requires a separate operation.' }
        DependencyChangeBlocked { 'The update changes dependencies of an existing service.' }
        UnsupportedComposeSource { 'Compose source uses syntax or settings outside the supported Quick Deploy file format.' }
        UnsupportedComposeModel { 'The effective Compose project uses an unsupported runtime configuration.' }
        UnsupportedContainerSetting { 'Use a valid Docker container name and a positive shared-memory size.' }
        ContainerNameConflict { 'A fixed container name is occupied by a container outside the verified service.' }
        ContainerNameChangeBlocked { 'The update changes the fixed name of an existing service container.' }
        UnsupportedMount { 'Mounts require a distinct, absolute container target.' }
        UnsupportedBindMount { 'Only project-relative, read-only bind mounts with default bind options are supported.' }
        UnsafeBindPath { 'A bind source or destination uses an unsafe path, reserved name, link, or special file.' }
        BindSourceUnavailable { 'An expected bind source is missing or unreadable. Inspect the current target before retrying.' }
        ConflictingBindPaths { 'Bind sources must be disjoint or refer to the identical relative path.' }
        BindDestinationConflict { 'A bind destination conflicts with an existing path outside the approved deployment state.' }
        BindSourceTypeChanged { 'An update would replace a bind file with a directory or a directory with a file.' }
        BindStateChanged { 'Bind contents or paths changed. Inspect the target and review a fresh plan.' }
        BindInputsTooLarge { 'Bind inputs exceed the supported size or entry count.' }
        StagedBindMismatch { 'The staged bind input tree did not match the reviewed file types and contents.' }
        BindConsumerNotRecreated { 'A service still uses its previous container after its bind content changed.' }
        UnsupportedVolumeDefinition { 'Use project-scoped volumes with the default local driver and no custom options or name.' }
        UnsupportedVolumeMount { 'Use a declared project volume without custom attachment options.' }
        UnusedVolumeDefinition { 'Every declared named volume must be attached to a service.' }
        UnexpectedVolume { 'An unexpected Docker volume conflicts with the intended Compose project.' }
        VolumeIdentityUnverified { 'An expected Docker volume could not be verified with its existing identity and Compose ownership.' }
        VolumeAttachmentUnverified { 'An expected Docker volume has missing or unexpected container attachments.' }
        VolumeTopologyChanged { 'The requested update changes named volume declarations or service attachments. Use a separately reviewed migration.' }
        StorageStateChanged { 'Mount contents or volume identity changed during verification.' }
        StorageRecoveryRequired { 'A previous deployment or recovery is unconfirmed. Open Recover Pending Deployment from Quick Deploy to inspect it.' }
        DeploymentBusy { 'A remote operation still holds the project lock. Wait for it to finish, then reopen deployment or recovery.' }
        OperationCompletionUnknown { 'Quick Deploy could not confirm the previous Compose run finished. Open Deployment Management > Rollback Deployment to select a verified release, or inspect the pending operation in Recover Pending Deployment.' }
        ActiveRelease { 'This release is already active.' }
        VerificationPending { 'This release is active and verification is pending. Choose Verify Current Deployment to run the saved checks.' }
        ReleaseMetadataUnavailable { 'Verified release metadata is missing or incomplete. Inspect the retained backup and recovery records.' }
        PreviousReleaseUnhealthy { 'The active release failed a health check. You can deploy this fix after confirmation. Quick Deploy will keep its backup and will have no verified automatic rollback target for this run.' }
        PreviousReleaseUnverified { 'The earlier operation finished and the active configuration and images match its plan. Quick Deploy will keep a backup and will have no verified automatic rollback target for this run. To verify the active release first, open Rollback Deployment.' }
        RollbackNotReady { 'This update is blocked because automatic rollback is unavailable. Resolve the rollback blocker or explicitly select manual recovery for a new run.' }
        RecoveryEvidenceUnavailable { 'Trusted recovery records are unavailable for this pending deployment. Verify the retained backup and provide its ID if available.' }
        RecoveryReferenceMismatch { 'The selected known-good Compose configuration or bind content differs from the running deployment.' }
        PendingBackupAmbiguous { 'Multiple backups match the active Compose file. Enter the backup ID from the earlier Quick Deploy run.' }
        PendingReviewChanged { 'The pending deployment changed after review. Open recovery again to verify its current state.' }
        RecoveryAlreadyAttempted { 'A restore was already attempted and the running release could not be verified. Inspect the current state and retained backup before any further changes.' }
        DockerHealthFailed { 'The container did not report healthy within the verification window.' }
        DockerHealthRequired { 'The selected service needs a configured Docker health check when HTTP verification is omitted.' }
        UnsupportedPortBinding { 'Use distinct fixed IPv4 TCP ports and select a published port for HTTP verification.' }
        ImageReferenceMismatch { 'The effective Compose image differs from the intended image reference.' }
        ImageUnavailable { 'The intended image is missing from the target Docker daemon cache.' }
        ImageLookupFailed { 'Docker could not verify the image-cache lookup. Check Docker access and retry on the same local daemon.' }
        ImagePullFailed { 'Docker could not pull the image. Check the reference and registry access on Ubuntu.' }
        PulledImageMismatch { 'Docker could not confirm the pulled digest and requested image identity.' }
        InvalidImageOutput { 'Docker image inspection did not return a valid image ID and configuration.' }
        ImageAccessDenied { 'Docker denied authorization for the image-cache lookup.' }
        ImageStateChanged { 'The requested tag changed after inspection. Review a fresh deployment plan.' }
        UnsafeBuildPath { 'Use a readable regular context and Dockerfile. Junctions, special files and links outside the context cannot be staged.' }
        DockerfileUnavailable { 'The selected Dockerfile is unavailable. Match its name and letter case within the context.' }
        DockerfileExcluded { 'The selected Dockerfile is excluded by Docker ignore rules. Include that file before retrying.' }
        InvalidDockerignore { 'The Docker ignore file contains an invalid pattern.' }
        ContextUnreadable { 'The context or its Docker ignore rules could not be read and archived. Check the paths, UTF-8 rules, and local free space.' }
        ContextCredentialFile { 'The context includes a likely credential file. Exclude it with Docker ignore rules before retrying.' }
        BuildStageUnavailable { 'The private Ubuntu build staging directory could not be created or verified.' }
        BuildArchiveMismatch { 'The uploaded archive does not match the approved build context.' }
        BuildContextFormatRejected { 'Docker did not recognize the uploaded archive as a build context.' }
        BuildTimedOut { 'The remote Docker build exceeded its time limit.' }
        ImageBuildFailed { 'Docker build failed. Check Docker build support, Dockerfile instructions, base image access, and remote disk space.' }
        BuildOutOfSpace { 'Docker reported exhausted disk space or quota during the build.' }
        BuildDockerfileError { 'Docker could not read or parse the selected Dockerfile.' }
        BuildBaseImageUnavailable { 'Docker could not resolve or access a base image.' }
        BuildToolUnavailable { 'The Ubuntu Docker build tooling is unavailable.' }
        InvalidBuildArguments { 'Docker build inputs could not be read or validated.' }
        InvalidBuildOutput { 'Docker build did not report a verifiable image ID.' }
        BuiltImageMismatch { 'The requested tag does not resolve to the image ID reported by the build.' }
        BuildCleanupUnverified { 'The run-owned build staging directory could not be verified or removed.' }
        ImageDeclaresVolumes { 'Every image-declared volume destination must be covered by a project named volume for each consuming service.' }
        ProjectConflict { 'Existing project resources or deployment files could not be attributed to the intended project and service.' }
        ConfigHashUnverified { 'Installed Compose did not return a verifiable service configuration hash.' }
        PreviousComposeUnverified { 'The existing Compose file is unreadable, invalid, or outside the supported Quick Deploy format.' }
        RunningConfigHashMismatch { 'The effective Compose file and the running service configuration hash do not match. Inspect the current project and the retained operation journal before retrying.' }
        ServiceNotRunning { 'The expected project service is stopped or absent. Verify its state and bring the existing service back up before retrying the update.' }
        RunningImageMismatch { 'The running service image identity or reference does not match the expected deployment. Compare the container image ID with the release and pending records before retrying.' }
        RunningConfigurationMismatch { 'The running service binding, network or mounts do not match the supported model.' }
        UnsafeDeploymentDirectory { 'Use a deploy-user-owned directory with safe ancestors and no symbolic links.' }
        UpdateAddressChanged { 'An update that reuses the previous published port must keep its IPv4 address. Use a free port for a different binding.' }
        StagedContentMismatch { 'Staged bytes differ from the approved local Compose file.' }
        StagedFileUnavailable { 'The uploaded Compose file is unavailable or unsafe to read in staging.' }
        EffectivePlanChanged { 'The staged effective model or local image identity differs from the approved plan.' }
        StagedImageChanged { 'The intended tag resolved to a different local image ID during staged validation.' }
        PortConflict { 'The approved TCP port became occupied after preflight.' }
        PortUnverified { 'The approved TCP port could not be rechecked immediately before publication.' }
        PreviousStateChanged { 'The verified active file or running project changed after approval.' }
        BackupContentMismatch { 'The required backup is missing, unsafe, or has different Compose or bind content. Inspect it in Backup Management before retrying.' }
        BackupCreationFailed { 'The current deployment backup could not be written. Check backup-store permissions and available disk space before retrying.' }
        FirstDeployment { 'First deployment. No previous release is available to restore.' }
        OperatorSelectedManualRecovery { 'This run authorizes manual recovery only. A failed update can leave the new release running until you recover it.' }
        PreviousChecksUnavailable { 'Automatic rollback requires verification criteria recorded by a successful Quick Deploy of the current release.' }
        PreviousChecksFailed { 'The previous release failed its recorded checks before apply. Review Quick Deploy again for the current state and approve the updated plan.' }
        PreviousImageUnavailable { 'A required exact image ID is unavailable. Restore that image on the target daemon or choose another eligible release.' }
        RecoveryTopologyChanged { 'The releases have different services or storage topology. Inspect the topology and backup before manual recovery.' }
        PersistentDataCompatibilityUnverified { 'A writable persistent mount or recorded migration boundary prevents safe rollback. Establish data compatibility before manual recovery.' }
        RecoveryStateAmbiguous { 'The active configuration, images, or mounts could not be verified. Inspect the current Docker project and retained journal in Recover Pending Deployment.' }
        HttpHealthFailed { 'A required loopback health endpoint did not return HTTP 2xx.' }
        HttpVersionFailed { 'A required version probe failed or its response did not match.' }
        ComposeUpFailed { 'Compose up returned an error after the active file was published.' }
        ComposeUnconfirmed { 'Compose up did not confirm completion after the active file was published.' }
        TransportUnverified { 'OpenSSH did not return a verified Quick Deploy result.' }
        SshFailed { 'OpenSSH could not connect to or authenticate with the selected host.' }
        InvalidRemoteOutput { 'The Quick Deploy worker output could not be parsed.' }
        PermissionDenied { 'Docker denied access. The local socket could not be verified for a sudo retry.' }
        DaemonConnectionFailed { 'Docker could not connect to the local daemon. Check that the daemon is running and listening.' }
        DaemonIdentityUnverified { 'The local Docker socket could not be matched to the socket approved for sudo.' }
        DeployUserChanged { 'The SSH account changed between the ordinary inspection and sudo retry.' }
        TargetIdentityChanged { 'The SSH user or Docker daemon no longer matches the inspected deployment target.' }
        DockerMissing { 'The Docker CLI is missing from the SSH account PATH.' }
        ComposeMissing { 'Docker Compose is unavailable in the selected Docker mode.' }
        InvalidDockerOutput { 'Docker returned unusable diagnostic output.' }
        DockerStateUnavailable { 'Docker could not inspect the project state. Verify access to the local daemon in the selected Docker mode and retry.' }
        TimedOut { 'A Docker check timed out in the selected execution mode.' }
        RemoteToolsMissing { 'The selected host did not provide the required Ubuntu worker tools.' }
        SudoSessionLost { 'The Quick Deploy SSH terminal exited or its sudo session could no longer be reached.' }
        SudoTerminalUnavailable { 'Ubuntu could not use the SSH terminal for interactive sudo or deployment confirmation.' }
        ConfirmationTimedOut { 'Deployment confirmation timed out in the SSH terminal.' }
        SudoCommandFailed { 'Ubuntu sudo could not execute the Docker command.' }
        OperatorCancelled { 'The operator cancelled in the SSH terminal.' }
        SudoAuthenticationRequired { 'Ubuntu sudo requires fresh authentication. Quick Deploy stopped at this stage. This can happen when the sudo timestamp expires or host policy requires a password per command.' }
        SudoFailed { 'Ubuntu sudo failed or was cancelled.' }
        default { "Quick Deploy could not verify the stage ($Code)." }
    }
}
