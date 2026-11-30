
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
    if ($LogInspectionSudo -and $Command -notmatch "\Atimeout --foreground --kill-after=3s 120s bash -c 'source <\(printf %s [A-Za-z0-9+/=]+ \| base64 -d\)'\z") {
        throw 'Invalid log inspection command envelope.'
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

    if ($LogInspection -or $StreamAction) {
        $sshArguments += @('-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no',
            '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=2',
            '-o', 'ControlPath=none', '-e', 'none')
        if ($LogInspectionSudo) { $sshArguments += '-tt' } else { $sshArguments += '-T' }
        $sshArguments += '--'
    }
    $sshArguments += $HostAlias, $Command

    if ($StreamAction) {
        return Invoke-SSHStream -Executable $sshExecutable.Source -Arguments $sshArguments -Action $StreamAction
    }

    $outputFile = [System.IO.Path]::GetTempFileName()
    $errorFile = [System.IO.Path]::GetTempFileName()
    try {
        # Execute SSH with terminal access for passphrase prompts.
        # Output and errors are captured in temporary files.
        if ($LogInspectionSudo) {
            $exitCode = Invoke-SSHLogTerminal -Executable $sshExecutable.Source -Arguments $sshArguments -OutputFile $outputFile -ErrorFile $errorFile
        }
        elseif ($LogInspection) {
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
    $process = [Diagnostics.Process]::Start($start)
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

function Invoke-SSHLogTerminal {
    param([string]$Executable, [string[]]$Arguments, [string]$OutputFile, [string]$ErrorFile)

    # Like T15 service actions, inherit stdin and use an SSH PTY. Watch its
    # output for the fixed sudo prompt even when it arrives without a newline.
    # The inspection command is an ASCII envelope with no embedded double quotes.
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Executable
    $start.Arguments = (@($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' ')
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $process = [Diagnostics.Process]::Start($start)
    $writer = $null
    try {
        $writer = New-Object IO.StreamWriter($OutputFile, $false, [Text.Encoding]::UTF8)
        $stderr = $process.StandardError.ReadToEndAsync()
        $buffer = New-Object char[] 4096
        $prompt = 'DEVOPS_SUDO_PASSWORD:'
        $tail = ''
        $size = 0
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $read = $process.StandardOutput.ReadAsync($buffer, 0, $buffer.Length)
            while (-not $read.IsCompleted) {
                if ($elapsed.Elapsed.TotalSeconds -gt 150) { throw 'SSH log inspection timed out.' }
                Start-Sleep -Milliseconds 50
            }
            $length = $read.GetAwaiter().GetResult()
            if (-not $length) { break }
            $size += $length
            if ($size -gt 6MB) { throw 'SSH log inspection exceeded its output limit.' }
            $data = [string]::new($buffer, 0, $length)
            $writer.Write($data)
            $chunk = $tail + $data
            $position = $chunk.IndexOf($prompt, [StringComparison]::Ordinal)
            while ($position -ge 0) {
                Write-Host 'Ubuntu sudo password: ' -NoNewline
                $chunk = $chunk.Substring($position + $prompt.Length)
                $position = $chunk.IndexOf($prompt, [StringComparison]::Ordinal)
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - $prompt.Length + 1))
        }
        if (-not $process.WaitForExit(5000)) { throw 'SSH did not exit after closing output.' }
        [IO.File]::WriteAllText($ErrorFile, $stderr.GetAwaiter().GetResult())
        return $process.ExitCode
    }
    finally {
        if ($writer) { $writer.Dispose() }
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
