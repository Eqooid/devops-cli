# Pester 3.4.0; no console, key generation, or network required.
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $root 'devops.ps1')

function New-TestMenuKey {
    param([ConsoleKey]$Key, [char]$Character = [char]0)
    New-Object ConsoleKeyInfo($Character, $Key, $false, $false, $false)
}

Describe 'Console launcher guard' {
    It 'rejects redirected menus with a clear error and exit 1' {
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = 'powershell.exe'
        $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'devops.ps1') + '"'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        try {
            $process.StandardInput.Close()
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit(15000) | Should Be $true
            $process.ExitCode | Should Be 1
            $stdout.Result | Should Match '\[ERROR\].*unredirected'
            $stderr.Result | Should Be ''
        }
        finally { if (-not $process.HasExited) { $process.Kill() }; $process.Dispose() }
    }
}

Describe 'Menu key mapping' {
    It 'handles empty configuration lists without reading files' {
        Mock Write-DevOpsMessage { }
        Show-SSHConfigTable -Configurations @()
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Exactly -Scope It -ParameterFilter { $Level -eq 'WARN' }
    }
    It 'wraps up from the first item and down from the last' {
        (Resolve-MenuKey (New-TestMenuKey UpArrow) 4 0).Index | Should Be 3
        (Resolve-MenuKey (New-TestMenuKey DownArrow) 4 3).Index | Should Be 0
    }
    It 'moves in both directions and Enter selects the highlighted item' {
        (Resolve-MenuKey (New-TestMenuKey DownArrow) 4 1).Index | Should Be 2
        (Resolve-MenuKey (New-TestMenuKey UpArrow) 4 2).Index | Should Be 1
        (Resolve-MenuKey (New-TestMenuKey Enter) 4 2).Choice | Should Be 3
    }
    It 'selects every valid digit immediately independent of the highlight' {
        for ($number = 1; $number -le 9; $number++) {
            (Resolve-MenuKey (New-TestMenuKey D1 ([char][string]$number)) 9 0).Choice | Should Be $number
        }
        (Resolve-MenuKey (New-TestMenuKey NumPad4 '4') 4 0).Choice | Should Be 4
    }
    It 'ignores invalid digits, letters, and modified digit characters' {
        foreach ($character in @('5', '9', 'x', '!')) {
            $result = Resolve-MenuKey (New-TestMenuKey D5 $character) 4 2
            $result.Choice | Should Be -1
            $result.Index | Should Be 2
        }
    }
    It 'maps Escape and zero to Back or Exit' {
        (Resolve-MenuKey (New-TestMenuKey Escape) 4 2).Choice | Should Be 0
        (Resolve-MenuKey (New-TestMenuKey D0 '0') 4 2).Choice | Should Be 0
    }
    It 'handles a single item and empty menus' {
        (Resolve-MenuKey (New-TestMenuKey UpArrow) 1).Index | Should Be 0
        (Resolve-MenuKey (New-TestMenuKey DownArrow) 1).Index | Should Be 0
        (Resolve-MenuKey (New-TestMenuKey Enter) 0).Choice | Should Be 0
        Show-Menu -Items @() | Should Be 0
    }
    It 'rejects invalid selection boundaries' {
        { Resolve-MenuKey (New-TestMenuKey Enter) 4 -1 } | Should Throw
        { Resolve-MenuKey (New-TestMenuKey Enter) 4 4 } | Should Throw
    }
    It 'shows only the shortcuts available on four- and nine-item menus' {
        foreach ($count in 4, 9) {
            $view = Get-MenuViewport $count 1
            $view.PageCount | Should Be 1
            $items = @(1..$count | ForEach-Object { "Item $_" })
            $lines = @(Get-MenuLines -Items $items -View $view -Index 1 -Width 80)
            $lines[-1] | Should Be "1-$count Select"
            $lines -match '^Page ' | Should BeNullOrEmpty
        }
        $unused = Resolve-MenuKey (New-TestMenuKey D5 '5') 4 1
        $unused.Index | Should Be 1
        $unused.Choice | Should Be -1
    }
    It 'selects original items ten and eleven by digit or highlight on page two' {
        $pageTwo = Resolve-MenuKey (New-TestMenuKey RightArrow) 11 3
        $pageTwo.Index | Should Be 9
        $pageTwo.Choice | Should Be -1
        $view = Get-MenuViewport 11 $pageTwo.Index
        $lines = @(Get-MenuLines -Items @(1..11 | ForEach-Object { "Item $_" }) -View $view -Index $pageTwo.Index -Width 80)
        ($lines -ccontains '> [1] Item 10') | Should Be $true
        ($lines -ccontains '  [2] Item 11') | Should Be $true
        ($lines -ccontains 'Page 2 of 2 | Left/Right') | Should Be $true
        $lines[-1] | Should Be '1-2 Select'
        (Resolve-MenuKey (New-TestMenuKey D1 '1') 11 $pageTwo.Index $view).Choice | Should Be 10
        (Resolve-MenuKey (New-TestMenuKey D2 '2') 11 $pageTwo.Index $view).Choice | Should Be 11
        $down = Resolve-MenuKey (New-TestMenuKey DownArrow) 11 $pageTwo.Index $view
        (Resolve-MenuKey (New-TestMenuKey Enter) 11 $down.Index $view).Choice | Should Be 11
        $unused = Resolve-MenuKey (New-TestMenuKey D3 '3') 11 $down.Index $view
        $unused.Index | Should Be $down.Index
        $unused.Choice | Should Be -1
    }
    It 'keeps page boundaries and preserves Back or Exit on a sixteen-item menu' {
        (Resolve-MenuKey (New-TestMenuKey LeftArrow) 16 3).Index | Should Be 3
        (Resolve-MenuKey (New-TestMenuKey RightArrow) 16 3).Index | Should Be 9
        (Resolve-MenuKey (New-TestMenuKey RightArrow) 16 13).Index | Should Be 13
        $pageOne = Resolve-MenuKey (New-TestMenuKey LeftArrow) 16 13
        $pageOne.Index | Should Be 0
        $pageOne.Choice | Should Be -1
        (Resolve-MenuKey (New-TestMenuKey D0 '0') 16 13).Choice | Should Be 0
        (Resolve-MenuKey (New-TestMenuKey Escape) 16 0).Choice | Should Be 0
        $items = @(1..16 | ForEach-Object { "Item $_" })
        $view = Get-MenuViewport 16 13
        (@(Get-MenuLines -Items $items -View $view -Index 13 -Width 80 -Root) -ccontains 'Up/Down Enter Esc/0 Exit') | Should Be $true
        (@(Get-MenuLines -Items $items -View $view -Index 13 -Width 80) -ccontains 'Up/Down Enter Esc/0 Back') | Should Be $true
    }
    It 'only selects rows visible in a short viewport and keeps the highlighted item through resize' {
        $items = @(1..11 | ForEach-Object { "Item $_" })
        $view = Get-MenuViewport 11 0 -Rows 3
        @(Get-MenuLines -Items $items -View $view -Index 0 -Width 80)[-1] | Should Be '1-3 Select'
        $hidden = Resolve-MenuKey (New-TestMenuKey D9 '9') 11 0 $view
        $hidden.Index | Should Be 0
        $hidden.Choice | Should Be -1
        $up = Resolve-MenuKey (New-TestMenuKey UpArrow) 11 0 $view
        $view = Get-MenuViewport 11 $up.Index -Rows 3 -First $view.First
        @(Get-MenuLines -Items $items -View $view -Index $up.Index -Width 80)[-1] | Should Be '7-9 Select'
        (Resolve-MenuKey (New-TestMenuKey D9 '9') 11 $up.Index $view).Choice | Should Be 9
        (Resolve-MenuKey (New-TestMenuKey D1 '1') 11 $up.Index $view).Choice | Should Be -1
        $view = Get-MenuViewport 11 $up.Index -Rows 9 -First $view.First
        $lines = @(Get-MenuLines -Items $items -View $view -Index $up.Index -Width 80)
        $lines[-1] | Should Be '1-9 Select'
        ($lines -ccontains '> [9] Item 9') | Should Be $true
        (Resolve-MenuKey (New-TestMenuKey Enter) 11 $up.Index $view).Choice | Should Be 9
    }
    It 'keeps the unnumbered action available independently of releases and digits' {
        $view = Get-MenuViewport 11 9
        $items = @(1..11 | ForEach-Object { "Item $_" })
        $lines = @(Get-MenuLines -Items $items -View $view -Index 9 -Width 80 -ActionLabel 'Verify Current Deployment' -ActionKey V)
        $lines[-1] | Should Be '1-2 Select | V Verify Current Deployment'
        (Resolve-MenuKey (New-TestMenuKey V 'v') 11 9 $view -ActionKey V).Choice | Should Be 12
        (Resolve-MenuKey (New-TestMenuKey D3 '3') 11 9 $view -ActionKey V).Choice | Should Be -1
        (Resolve-MenuKey (New-TestMenuKey V 'v') 0 -ActionKey V).Choice | Should Be 1
        (Resolve-MenuKey (New-TestMenuKey Enter) 0 -ActionKey V).Choice | Should Be -1
    }
}

Describe 'Menu integration' {
    BeforeEach {
        $script:choices = New-Object 'System.Collections.Generic.Queue[object]'
        Mock Show-Menu {
            if ($script:choices.Count -eq 0) { throw 'Unexpected menu prompt' }
            $script:choices.Dequeue()
        }
        Mock Clear-Host { }
        Mock Wait-DevOpsInput { }
        Mock Write-Host { }
        Mock Read-Host { 'fixture' }
        Mock Get-SSHConfig {
            [pscustomobject]@{ Alias = 'other' }
            [pscustomobject]@{ Alias = 'Fixture'; HostName = 'example'; User = 'alice'; Port = 22; IdentityFile = 'key' }
        }
    }
    It 'routes configuration listing to the table with actual config properties' {
        $script:choices.Enqueue(1); $script:choices.Enqueue(0)
        Mock Show-SSHConfigTable { }
        Show-SSHConfigMenu
        Assert-MockCalled Show-SSHConfigTable -Times 1 -Exactly -Scope It -ParameterFilter { $Configurations[1].User -eq 'alice' }
    }
    It 'accepts a typed alias when creating a configuration' {
        $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Read-Host {
            switch ($Prompt) {
                'SSH alias' { 'NewTarget' }
                'HostName / IP address' { 'new.example' }
                'Ubuntu username' { 'alice' }
                default { '' }
            }
        }
        Mock New-SSHConfig { }
        Show-SSHConfigMenu
        Assert-MockCalled New-SSHConfig -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'NewTarget' }
        Assert-MockCalled Get-SSHConfig -Times 0 -Exactly -Scope It
    }
    It 'updates the selected profile with only the entered fields' {
        $script:choices.Enqueue(3); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Read-Host { if ($Prompt -eq 'New port') { '2222' } else { '' } }
        Mock Set-SSHConfig { }
        Show-SSHConfigMenu
        Assert-MockCalled Set-SSHConfig -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'Fixture' -and $Port -eq 2222 -and -not $HostName }
    }
    It 'previews deletion for the selected profile and requires confirmation' {
        $script:choices.Enqueue(4); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Remove-SSHConfig { }
        Show-SSHConfigMenu
        Assert-MockCalled Remove-SSHConfig -Times 1 -Exactly -Scope It
        Assert-MockCalled Remove-SSHConfig -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'Fixture' }
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It -ParameterFilter { $Prompt -eq 'Delete this alias? (yes/no)' }
    }
    It 'reports an unreachable port without claiming login success' {
        $script:choices.Enqueue(1); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Test-SSHConnection { [pscustomobject]@{ Reachable = $false; Error = 'timeout' } }
        Mock Write-DevOpsMessage { }
        Show-SSHConnectionMenu
        Assert-MockCalled Test-SSHConnection -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'Fixture' }
        Assert-MockCalled Show-Menu -Times 1 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' -and ($Items -join ',') -ceq 'other,Fixture' }
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Scope It -ParameterFilter { $Level -eq 'ERROR' -and $Message -match 'timeout' }
    }
    It 'calls the existing SSH session handler' {
        $script:choices.Enqueue(2); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Connect-SSH { }
        Show-SSHConnectionMenu
        Assert-MockCalled Connect-SSH -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'Fixture' }
    }
    It 'does not dispatch a connection when selection is cancelled or invalid' {
        Mock Connect-SSH { }
        Mock Write-DevOpsMessage { }
        foreach ($selection in @(0, -1, 3, 1.5, '2')) {
            $script:choices.Enqueue(2); $script:choices.Enqueue($selection); $script:choices.Enqueue(0)
            Show-SSHConnectionMenu
        }
        Assert-MockCalled Connect-SSH -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-DevOpsMessage -Times 4 -Exactly -Scope It -ParameterFilter { $Message -eq 'Select a listed SSH profile.' }
    }
    It 'reports an empty profile list and returns without dispatching' {
        $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Get-SSHConfig { }
        Mock Connect-SSH { }
        Mock Write-DevOpsMessage { }
        Show-SSHConnectionMenu
        Assert-MockCalled Show-Menu -Times 0 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Connect-SSH -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Exactly -Scope It -ParameterFilter { $Level -eq 'WARN' -and $Message -match 'No saved SSH profiles' }
    }
    It 'passes the selected alias from the main menu to system information' {
        $script:choices.Enqueue(5); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Show-RemoteSystemInfo { }
        Start-DevOpsCLI
        Assert-MockCalled Show-RemoteSystemInfo -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -ceq 'Fixture' -and $PrepareAuthentication }
    }
    It 'does not install a public key without explicit yes' {
        $script:choices.Enqueue(4); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Install-SSHPublicKey { throw 'Must not install' }
        Show-SSHKeyMenu
        Assert-MockCalled Install-SSHPublicKey -Times 0 -Exactly -Scope It
    }
    It 'calls the existing public key installer after confirmation and reports its result' {
        $script:choices.Enqueue(4); $script:choices.Enqueue(2); $script:choices.Enqueue(0)
        Mock Read-Host { if ($Prompt -eq 'Continue? (yes/no)') { 'yes' } else { 'fixture' } }
        Mock Install-SSHPublicKey { [pscustomobject]@{ Success = $true; Status = 'ALREADY_INSTALLED' } }
        Mock Write-DevOpsMessage { }
        Show-SSHKeyMenu
        Assert-MockCalled Install-SSHPublicKey -Times 1 -Exactly -Scope It -ParameterFilter { $Alias -ceq 'Fixture' -and $PublicKeyPath -eq 'fixture' }
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Scope It -ParameterFilter { $Level -eq 'OK' -and $Message -match 'ALREADY_INSTALLED' }
    }
    It 'shows a recoverable error and pauses for return to the menu' {
        Mock Write-DevOpsMessage { }
        Invoke-DevOpsAction { throw 'fixture failure' }
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Scope It -ParameterFilter { $Level -eq 'ERROR' -and $Message -eq 'fixture failure' }
        Assert-MockCalled Wait-DevOpsInput -Times 1 -Exactly -Scope It
    }
    It 'returns immediately from every submenu for zero' {
        foreach ($menu in @('Show-SSHConfigMenu', 'Show-SSHConnectionMenu', 'Show-SSHKeyMenu')) {
            $script:choices.Enqueue(0)
            & $menu
        }
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
}
