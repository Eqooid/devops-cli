function Get-MenuViewport {
    param([int]$Count, [int]$Index = 0, [int]$Rows = 9, [int]$First = 0)

    $pageStart = $Index - ($Index % 9)
    $pageEnd = [Math]::Min($pageStart + 9, $Count) - 1
    $visible = [Math]::Min($Rows, $pageEnd - $pageStart + 1)
    if ($visible -gt 0) {
        $first = [Math]::Max($pageStart, [Math]::Min($First, $pageEnd - $visible + 1))
        $first = [Math]::Max($Index - $visible + 1, [Math]::Min($Index, $first))
    } else {
        $first = 0
    }
    [pscustomobject]@{
        Page = [int]($pageStart / 9) + 1; PageCount = [Math]::Max(1, [Math]::Ceiling($Count / 9))
        PageStart = $pageStart; PageEnd = $pageEnd; First = $first; Last = $first + $visible - 1
    }
}

function Resolve-MenuKey {
    param([ConsoleKeyInfo]$Key, [int]$Count, [int]$Index = 0, $View, [Nullable[ConsoleKey]]$ActionKey)

    $choice = -1
    if ($Count -le 0 -and $null -eq $ActionKey) { return [pscustomobject]@{ Index = 0; Choice = 0 } }
    if ($Count -gt 0 -and ($Index -lt 0 -or $Index -ge $Count)) { throw 'Menu index is out of range.' }
    if ($Key.Key -eq [ConsoleKey]::Escape -or $Key.KeyChar -eq '0') { $choice = 0 }
    elseif ($null -ne $ActionKey -and $Key.Key -eq $ActionKey -and $Key.Modifiers -in @(0, [ConsoleModifiers]::Shift)) {
        $choice = $Count + 1
    } elseif ($Count -gt 0) {
        if (-not $View) { $View = Get-MenuViewport $Count $Index }
        switch ($Key.Key) {
            UpArrow { $Index = if ($Index -eq $View.PageStart) { $View.PageEnd } else { $Index - 1 } }
            DownArrow { $Index = if ($Index -eq $View.PageEnd) { $View.PageStart } else { $Index + 1 } }
            LeftArrow { if ($View.Page -gt 1) { $Index = $View.PageStart - 9 } }
            RightArrow { if ($View.Page -lt $View.PageCount) { $Index = $View.PageStart + 9 } }
            Enter { $choice = $Index + 1 }
            default {
                if ([string]$Key.KeyChar -cmatch '^[1-9]$') {
                    $item = $View.PageStart + [int]::Parse([string]$Key.KeyChar) - 1
                    if ($item -ge $View.First -and $item -le $View.Last) { $choice = $item + 1 }
                }
            }
        }
    }
    [pscustomobject]@{ Index = $Index; Choice = $choice }
}

function Get-MenuLines {
    param([string]$Title, [string[]]$Items, [string[]]$Descriptions, $View, [int]$Index, [int]$Width,
        [switch]$Root, [string]$ActionLabel, [Nullable[ConsoleKey]]$ActionKey)

    'DevOps CLI'
    ''
    $Title
    ''
    for ($i = $View.First; $i -le $View.Last; $i++) {
        $marker = if ($i -eq $Index) { '>' } else { ' ' }
        $label = "$marker [$($i - $View.PageStart + 1)] $($Items[$i])"
        if ($Width -ge 80 -and $i -lt $Descriptions.Count) { $label += " - $($Descriptions[$i])" }
        $label
    }
    ''
    if ($View.PageCount -gt 1) { "Page $($View.Page) of $($View.PageCount) | Left/Right" }
    $back = if ($Root) { 'Exit' } else { 'Back' }
    "Up/Down Enter Esc/0 $back"
    $shortcuts = @()
    if ($View.Last -ge $View.First) {
        $firstDigit = $View.First - $View.PageStart + 1
        $lastDigit = $View.Last - $View.PageStart + 1
        $digits = if ($firstDigit -eq $lastDigit) { "$firstDigit" } else { "$firstDigit-$lastDigit" }
        $shortcuts += "$digits Select"
    }
    if ($ActionLabel) { $shortcuts += "$ActionKey $ActionLabel" }
    if ($shortcuts.Count) { $shortcuts -join ' | ' }
}

function Show-Menu {
    <# Returns the original one-based item number, zero for Back/Exit, or Count + 1 for the optional unnumbered action. #>
    param(
        [string]$Title,
        [AllowEmptyCollection()][string[]]$Items = @(),
        [string[]]$Descriptions = @(),
        [switch]$Root,
        [int]$InitialChoice = 1,
        [string]$ActionLabel,
        [ConsoleKey]$ActionKey = 'V'
    )

    if ($Items.Count -eq 0 -and -not $ActionLabel) { return 0 }
    if ($InitialChoice -lt 1 -or $InitialChoice -gt [Math]::Max(1, $Items.Count)) { throw 'Initial menu choice is out of range.' }
    if ($Host.Name -ne 'ConsoleHost' -or [Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
        throw 'Interactive menus require a console terminal with unredirected input/output. Run devops.ps1 in Windows Terminal or a console PowerShell window; use ssh setup for the text workflow.'
    }

    $cursorVisible = [Console]::CursorVisible
    try {
        [Console]::CursorVisible = $false
        Clear-Host
        $index = $InitialChoice - 1
        $view = Get-MenuViewport -Count $Items.Count -Index $index
        $action = if ($ActionLabel) { $ActionKey }
        $redraw = $true
        $lastWidth = 0
        $lastHeight = 0
        $lastLines = @()
        while ($true) {
            $width = [Console]::WindowWidth
            $height = [Console]::WindowHeight
            if ($width -lt 25 -or $height -lt 12) { throw 'Enlarge the terminal to at least 25 columns and 12 rows.' }
            $resized = $width -ne $lastWidth -or $height -ne $lastHeight
            if ($redraw -or $resized) {
                if ($resized -and $lastWidth -ne 0) {
                    Clear-Host
                    $lastLines = @()
                }
                $view = Get-MenuViewport -Count $Items.Count -Index $index -Rows ($height - 9) -First $view.First
                $lines = @(Get-MenuLines -Title $Title -Items $Items -Descriptions $Descriptions -View $view -Index $index -Width $width -Root:$Root -ActionLabel $ActionLabel -ActionKey $action)
                $rowCount = [Math]::Max($lines.Count, $lastLines.Count)
                for ($row = 0; $row -lt $rowCount; $row++) {
                    # Keep one spare column so output never wraps or scrolls the menu.
                    $line = ([string]$lines[$row] -replace '[\x00-\x1f\x7f]', ' ').TrimEnd()
                    if ($line.Length -gt $width - 1) { $line = $line.Substring(0, $width - 4) + '...' }
                    if ($row -lt $lines.Count) { $lines[$row] = $line }
                    $previous = [string]$lastLines[$row]
                    if ($line -ceq $previous) { continue }
                    $color = 'Gray'
                    if ($row -eq 0 -or $row -eq 2 -or $line.StartsWith('>')) { $color = 'Cyan' }
                    [Console]::SetCursorPosition(0, $row)
                    # Replace the changed row in one write, including any stale suffix.
                    Write-Host $line.PadRight($previous.Length) -NoNewline -ForegroundColor $color
                }
                $lastLines = $lines
                $lastWidth = $width
                $lastHeight = $height
                $redraw = $false
            }
            # Poll only for keys/resizes; there is no animation or periodic repaint.
            if (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 40; continue }
            $state = Resolve-MenuKey -Key ([Console]::ReadKey($true)) -Count $Items.Count -Index $index -View $view -ActionKey $action
            if ($state.Choice -ge 0) { return $state.Choice }
            $redraw = $state.Index -ne $index
            $index = $state.Index
        }
    }
    finally {
        [Console]::CursorVisible = $cursorVisible
        # Do not leak held/repeated menu keys into the next text prompt.
        while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
        [Console]::SetCursorPosition(0, [Math]::Max(0, [Console]::WindowHeight - 1))
    }
}
