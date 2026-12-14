function ConvertTo-RemoteShellLiteral {
    param([AllowEmptyString()][string]$Value)
    "'" + $Value.Replace("'", "'\''") + "'"
}

function Invoke-SSHCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$HostAlias,

        [Parameter(Mandatory = $true)]
        [string]$Command,

        [ValidateRange(1, 3600)]
        [int]$TimeoutSeconds = 30,

        [switch]$BatchMode,

        [switch]$PrepareAuthentication,

        [switch]$LogInspection,
        [switch]$LogInspectionSudo,

        [switch]$NoRemoteTerminal,

        [switch]$QuickDeployTerminal,

        [scriptblock]$StreamAction
    )

    # Validate the SSH host alias.
    if ($HostAlias -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$') {
        throw "Invalid SSH host alias."
    }

    if ([string]::IsNullOrWhiteSpace($Command)) {
        throw "Remote command cannot be empty."
    }

    # Locate the SSH executable.
    $sshExecutable = Get-Command ssh.exe -ErrorAction SilentlyContinue | Select-Object -First 1

    if (-not $sshExecutable) {
        $sshExecutable = Get-Command ssh -ErrorAction SilentlyContinue | Select-Object -First 1
    }

    if (-not $sshExecutable) {
        throw "OpenSSH client was not found."
    }

    if ($LogInspectionSudo -and ($BatchMode -or -not $LogInspection)) {
        throw 'Interactive sudo requires log inspection and a terminal.'
    }
    if ($StreamAction -and ($LogInspection -or $HostAlias -notmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z' -or $Command -match '["\r\n]')) {
        throw 'Invalid binary SSH command envelope.'
    }
    if ($LogInspection -and $HostAlias -notmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z') {
        throw 'Invalid SSH host alias.'
    }
    if ($LogInspectionSudo) {
        if ($Command -cnotmatch "\Atimeout --foreground --kill-after=3s (120|900)s bash -c 'source <\(printf %s [A-Za-z0-9+/=]+ \| base64 -d\)'\z") {
            throw 'Invalid log inspection command envelope.'
        }
        $terminalTimeout = 30 + [int]$Matches[1]
    }
    if ($QuickDeployTerminal -and ($BatchMode -or $LogInspection -or $LogInspectionSudo -or $NoRemoteTerminal -or $StreamAction -or
        $HostAlias -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z' -or
        $Command -cnotmatch "\Atimeout --foreground --kill-after=3s (?:900|7200)s bash -c 'source <\(printf %s [A-Za-z0-9+/=]+ \| base64 -d \| gzip -dc\)' devops-quick [A-Za-z0-9+/=]+ [A-Za-z0-9+/=]+\z")) {
        throw 'Invalid Quick Deploy SSH terminal request.'
    }
    if ($PrepareAuthentication -and -not $BatchMode) { Initialize-SSHAuthentication -HostAlias $HostAlias }

    $sshArguments = @(
        "-o", "StrictHostKeyChecking=yes",
        "-o", "ConnectTimeout=5",
        "-o", "ConnectionAttempts=1"
    )
    if ($BatchMode) {
        $sshArguments += @("-o", "BatchMode=yes")
    }
    else {
        $sshArguments += @("-o", "BatchMode=no")
    }

    if ($LogInspection -or $StreamAction -or $NoRemoteTerminal -or $QuickDeployTerminal) {
        $sshArguments += @('-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no',
            '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=2',
            '-o', 'ControlPath=none', '-e', 'none')
        if ($LogInspectionSudo -or $QuickDeployTerminal) { $sshArguments += '-tt' } else { $sshArguments += '-T' }
        # A command-only batch relay must leave console input to the attached SSH terminal.
        if ($NoRemoteTerminal -and $BatchMode -and -not $StreamAction) { $sshArguments += '-n' }
        $sshArguments += '--'
    }
    $sshArguments += $HostAlias, $Command

    if ($QuickDeployTerminal) {
        return Start-SSHInteractiveProcess -Executable $sshExecutable.Source -Arguments $sshArguments
    }

    if ($StreamAction) {
        return Invoke-SSHStream -Executable $sshExecutable.Source -Arguments $sshArguments -Action $StreamAction
    }

    $outputFile = [System.IO.Path]::GetTempFileName()
    $errorFile = [System.IO.Path]::GetTempFileName()
    try {
        # Execute SSH with terminal access for passphrase prompts.
        # Output and errors are captured in temporary files.
        if ($LogInspectionSudo) {
            $exitCode = Invoke-SSHLogTerminal -Executable $sshExecutable.Source -Arguments $sshArguments `
                -OutputFile $outputFile -ErrorFile $errorFile -TimeoutSeconds $terminalTimeout
        }
        elseif ($LogInspection -or $NoRemoteTerminal) {
            # Native stderr must not throw before exit inspection in PowerShell 5.1.
            $savedPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $sshExecutable.Source @sshArguments 1> $outputFile 2> $errorFile
                $exitCode = $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $savedPreference }
        }
        else {
            & $sshExecutable.Source @sshArguments 1> $outputFile 2> $errorFile
            $exitCode = $LASTEXITCODE
        }

        $output = [System.IO.File]::ReadAllText($outputFile)
        $errorOutput = [System.IO.File]::ReadAllText($errorFile)

        return [PSCustomObject]@{
            HostAlias = $HostAlias
            Command   = $Command
            Success   = ($exitCode -eq 0)
            ExitCode  = $exitCode
            Output    = $output.TrimEnd()
            Error     = $errorOutput.TrimEnd()
        }
    }
    finally {
        # Remove temporary output files.
        Remove-Item $outputFile -Force -ErrorAction SilentlyContinue
        Remove-Item $errorFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-SSHStream {
    param([string]$Executable, [string[]]$Arguments, [scriptblock]$Action)

    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Executable
    $start.Arguments = (@($Arguments | ForEach-Object {
        if (-not $_ -or $_ -match '\s') { '"' + $_ + '"' }
        else { $_ }
    }) -join ' ')
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    # Keep terminal diagnostics and native authentication prompts visible.
    # .NET Framework can write the console encoding's preamble to the pipe at startup.
    [Threading.Monitor]::Enter([Console])
    try {
        $inputEncoding = [Console]::InputEncoding
        $hasPreamble = $inputEncoding.GetPreamble().Length -gt 0
        try {
            if ($hasPreamble) { [Console]::InputEncoding = [Text.UTF8Encoding]::new($false) }
            $process = [Diagnostics.Process]::Start($start)
        }
        finally {
            if ($hasPreamble) { [Console]::InputEncoding = $inputEncoding }
        }
    }
    finally { [Threading.Monitor]::Exit([Console]) }
    try {
        $stdin = $process.StandardInput.BaseStream
        $stdout = $process.StandardOutput.BaseStream
        $streamFailed = $false
        try { & $Action $stdin $stdout }
        catch { $streamFailed = $true }
        finally {
            try { $stdin.Dispose() }
            catch { $streamFailed = $true }
        }
        $drain = $stdout.CopyToAsync([IO.Stream]::Null)
        if (-not $process.WaitForExit(5000)) {
            return [pscustomobject]@{ ExitCode = $null; StreamFailed = $true }
        }
        try {
            if (-not $drain.Wait(1000)) { $streamFailed = $true }
        }
        catch { $streamFailed = $true }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; StreamFailed = $streamFailed }
    }
    finally {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}

function Start-SSHInteractiveProcess {
    param([string]$Executable, [string[]]$Arguments, [switch]$CaptureOutput)

    # Launch in the current console and let OpenSSH read its input directly.
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Executable
    $start.Arguments = (@($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' ')
    $start.UseShellExecute = $false
    if ($CaptureOutput) {
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = [Text.Encoding]::UTF8
        $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    [Diagnostics.Process]::Start($start)
}

function Invoke-SSHLogTerminal {
    param([string]$Executable, [string[]]$Arguments, [string]$OutputFile, [string]$ErrorFile, [int]$TimeoutSeconds = 150)

    # Watch for the fixed sudo prompt even when it arrives without a newline.
    $consoleState = @(Get-DevOpsConsoleState)
    $process = $null
    $writer = $null
    $promptOnScreen = $false
    try {
        $process = Start-SSHInteractiveProcess -Executable $Executable -Arguments $Arguments -CaptureOutput
        $writer = New-Object IO.StreamWriter($OutputFile, $false, [Text.Encoding]::UTF8)
        $stderr = $process.StandardError.ReadToEndAsync()
        $buffer = New-Object char[] 4096
        $terminalMessages = @{
            'DEVOPS_DOCKER_SETUP_STARTED' = 'Docker Setup started. Rechecking the approved plan...'
            'DEVOPS_DOCKER_SETUP_REFRESHING' = 'Refreshing system APT indexes...'
            'DEVOPS_DOCKER_SETUP_INSTALLING' = 'Installing the approved Docker packages...'
        }
        $terminalMarker = 'DEVOPS_SUDO_PASSWORD:|(?m)^DEVOPS_DOCKER_SETUP_(?:STARTED|REFRESHING|INSTALLING)\r?\n'
        $tail = ''
        $size = 0
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $read = $process.StandardOutput.ReadAsync($buffer, 0, $buffer.Length)
            while (-not $read.IsCompleted) {
                if ($elapsed.Elapsed.TotalSeconds -gt $TimeoutSeconds) { throw 'SSH terminal command timed out.' }
                Start-Sleep -Milliseconds 50
            }
            $length = $read.GetAwaiter().GetResult()
            if (-not $length) { break }
            $size += $length
            if ($size -gt 6MB) { throw 'SSH log inspection exceeded its output limit.' }
            $data = [string]::new($buffer, 0, $length)
            $writer.Write($data)
            $chunk = $tail + $data
            foreach ($marker in [regex]::Matches($chunk, $terminalMarker)) {
                if ($marker.Index + $marker.Length -le $tail.Length) { continue }
                $name = $marker.Value.TrimEnd()
                if ($promptOnScreen) { Write-DevOpsHostLine '' }
                $promptOnScreen = $name -eq 'DEVOPS_SUDO_PASSWORD:'
                if ($promptOnScreen) { Write-DevOpsHostLine 'Ubuntu sudo password: ' -NoNewline }
                else { Write-DevOpsHostLine $terminalMessages[$name] }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 64))
        }
        if (-not $process.WaitForExit(5000)) { throw 'SSH did not exit after closing output.' }
        [IO.File]::WriteAllText($ErrorFile, $stderr.GetAwaiter().GetResult())
        return $process.ExitCode
    }
    finally {
        try {
            if ($writer) { $writer.Dispose() }
            if ($process) {
                try {
                    if (-not $process.HasExited) {
                        $process.Kill()
                        $null = $process.WaitForExit(5000)
                    }
                }
                finally { $process.Dispose() }
            }
            if ($promptOnScreen) { Write-DevOpsHostLine '' }
        }
        finally { Restore-DevOpsConsoleState $consoleState }
    }
}
