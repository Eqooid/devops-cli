function Get-DevOpsConsoleState {
    param([switch]$OutputOnly)

    if ($Host.Name -ne 'ConsoleHost' -or [Environment]::OSVersion.Platform -ne 'Win32NT') { return }
    if (-not ('DevOpsConsole' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DevOpsConsole {
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetStdHandle(int handle);
    [DllImport("kernel32.dll")]
    public static extern bool GetConsoleMode(IntPtr handle, out uint mode);
    [DllImport("kernel32.dll")]
    public static extern bool SetConsoleMode(IntPtr handle, uint mode);
}
'@ -ErrorAction Stop
    }
    $streams = if ($OutputOnly) { -11 } else { -10, -11 }
    foreach ($stream in $streams) {
        $handle = [DevOpsConsole]::GetStdHandle($stream)
        [uint32]$mode = 0
        if ([DevOpsConsole]::GetConsoleMode($handle, [ref]$mode)) {
            [pscustomobject]@{ Handle = $handle; Mode = $mode }
        }
    }
}

function Restore-DevOpsConsoleState {
    param($ConsoleState)

    foreach ($state in $ConsoleState) {
        $null = [DevOpsConsole]::SetConsoleMode($state.Handle, $state.Mode)
    }
}

function Write-DevOpsHostLine {
    param([string]$Text, [ConsoleColor]$Color = $Host.UI.RawUI.ForegroundColor, [switch]$NoNewline)

    # The attached Windows OpenSSH client changes the shared console output mode.
    # PowerShell's implicit LF then keeps the current column.
    if ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsOutputRedirected) {
        $output = Get-DevOpsConsoleState -OutputOnly
        if ($output -and ($output.Mode -band 8)) {
            if ($Text -and [Console]::CursorLeft -ne 0) { $Text = "`r`n$Text" }
            if (-not $NoNewline) { $Text += "`r`n" }
            Write-Host $Text -NoNewline -ForegroundColor $Color
            return
        }
    }
    Write-Host $Text -NoNewline:$NoNewline -ForegroundColor $Color
}

function Write-DevOpsText {
    param(
        [string]$Text,
        [string]$Prefix,
        [string]$Continuation = '  ',
        [switch]$Literal,
        [int]$Width = $Host.UI.RawUI.WindowSize.Width,
        [ConsoleColor]$Color = $Host.UI.RawUI.ForegroundColor
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    $Text = $Text -replace '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', ' '
    if (-not $Literal) { $Text = ($Text -replace '\s+', ' ').Trim() }
    if (-not $Text) { return }
    if ($Width -lt 25) { $Width = 80 }
    $limit = $Width - 1
    if ($Literal -and $Prefix.Length + $Text.Length -gt $limit) {
        if ($Prefix.TrimEnd()) { Write-DevOpsHostLine $Prefix.TrimEnd() -Color $Color }
        $Prefix = $Continuation
    }

    while ($Text.Length) {
        $available = [Math]::Max(1, $limit - $Prefix.Length)
        $length = [Math]::Min($available, $Text.Length)
        if ($length -lt $Text.Length) {
            if ($Literal) {
                $separator = $Text.LastIndexOfAny([char[]]'/\@', $length - 1)
                if ($separator -ge ($length / 2)) { $length = $separator + 1 }
                while ($length -gt 1 -and [char]::IsWhiteSpace($Text[$length - 1])) { $length-- }
            } else {
                $space = $Text.LastIndexOf(' ', $length)
                if ($space -gt 0) { $length = $space }
            }
            if ($length -gt 1 -and [char]::IsHighSurrogate($Text[$length - 1])) { $length-- }
        }
        $line = $Prefix + $Text.Substring(0, $length)
        Write-DevOpsHostLine $line.TrimEnd() -Color $Color
        $Text = $Text.Substring($length)
        if (-not $Literal) { $Text = $Text.TrimStart() }
        $Prefix = $Continuation
    }
}

function Write-DevOpsMessage {
    param([string]$Message, [ValidateSet('OK', 'WARN', 'ERROR', 'INFO')][string]$Level = 'INFO', [switch]$Progress)
    $colors = @{ OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red'; INFO = 'Gray' }
    $prefix = if ($Progress) { '  ' } else { "[$Level] " }
    Write-DevOpsText $Message -Prefix $prefix -Color $colors[$Level]
}

function Show-DevOpsHeader {
    param([string]$Title = 'DevOps CLI', [switch]$Section)
    if ($Section) { Write-DevOpsHostLine '' }
    Write-DevOpsHostLine $Title -Color Cyan
}

function Show-SSHConfigTable {
    param([AllowEmptyCollection()][object[]]$Configurations = @())
    if ($Configurations.Count -eq 0) {
        Write-DevOpsMessage 'No SSH configurations found.' -Level WARN
        return
    }
    $width = 100
    if ($Host.UI.RawUI.WindowSize.Width -gt 0) { $width = $Host.UI.RawUI.WindowSize.Width }
    if ($width -lt 80) {
        for ($index = 0; $index -lt $Configurations.Count; $index++) {
            $config = $Configurations[$index]
            if ($index) { Write-DevOpsHostLine '' }
            Write-DevOpsText $config.Alias -Prefix 'Alias: '
            Write-DevOpsText $config.HostName -Prefix 'Host name: '
            Write-DevOpsText $config.User -Prefix 'Username: '
            Write-DevOpsText $config.Port -Prefix 'Port: '
            Write-DevOpsText $config.IdentityFile -Prefix 'Identity file: ' -Literal
        }
    }
    else {
        $Configurations | Format-Table Alias, HostName, @{ Label = 'Username'; Expression = { $_.User } }, Port, IdentityFile -Wrap |
            Out-String -Width $width -Stream | Where-Object { $_.Trim() } |
            ForEach-Object { Write-DevOpsHostLine $_.TrimEnd() }
    }
}

function Select-SSHProfile {
    param([string]$Title = 'SELECT SSH PROFILE')

    $profiles = @(Get-SSHConfig)
    if (-not $profiles.Count) {
        Write-DevOpsMessage 'No saved SSH profiles. Create one in SSH Configuration first.' -Level WARN
        return
    }

    $selection = Show-Menu -Title $Title -Items @($profiles | ForEach-Object { $_.Alias })
    if ($selection -isnot [int]) { throw 'Select a listed SSH profile.' }
    if ($selection -eq 0) { return }
    if ($selection -lt 1 -or $selection -gt $profiles.Count) { throw 'Select a listed SSH profile.' }
    return $profiles[$selection - 1]
}
