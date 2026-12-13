$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

function New-LogFrame($Category, $State = 'OK', $Body = '', $Limited = 0) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Body))
    "DEVOPS_LOG $Category $State $Limited $encoded"
}

Describe 'Remote log collection and scan' {
    BeforeEach {
        $script:entry = '{"__REALTIME_TIMESTAMP":"1760000000000000","MESSAGE":"fixture","PRIORITY":"3","_SYSTEMD_UNIT":"demo.service","SYSLOG_IDENTIFIER":"demo"}'
        $script:frames = @()
        $script:exit = 0
        $script:scriptText = ''
        Mock Invoke-SSHCommand {
            $encoded = [regex]::Match($Command, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
            $script:scriptText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
            [pscustomobject]@{ Success = $script:exit -eq 0; ExitCode = $script:exit
                Output = (($script:frames + 'DEVOPS_LOG_END') -join "`n"); Error = 'private stderr' }
        }
    }
    It 'collects structured system entries and defaults to prompt-free SSH' {
        $script:frames = @(New-LogFrame System OK $script:entry)
        $result = Get-RemoteLog demo
        $result.Status | Should Be PASS
        $result.Entries[0].Message | Should Be fixture
        $result.Entries[0].TimestampUtc.Kind | Should Be Utc
        $result.Entries[0].Priority | Should Be 3
        $script:scriptText | Should Not Match '\r'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $BatchMode -and $LogInspection -and -not $PrepareAuthentication -and -not $LogInspectionSudo }
    }
    It 'reports empty visible results' {
        $script:frames = @(New-LogFrame System)
        (Get-RemoteLog demo).Count | Should Be 0
        (Get-RemoteLog demo).Status | Should Be PASS
    }
    It 'reports missing sources, query failure, and sanitized SSH failure' {
        $script:frames = @(New-LogFrame System UNAVAILABLE)
        (Get-RemoteLog demo).Status | Should Be UNAVAILABLE
        $script:frames = @(New-LogFrame System FAIL)
        (Get-RemoteLog demo).Status | Should Be FAIL
        $script:frames = @()
        $script:exit = 255
        (Get-RemoteLog demo).Error | Should Match 'SSH connection'
        (Get-RemoteLog demo).Error | Should Not Match 'private stderr'
    }
    It 'rejects malformed and duplicate frames' {
        $script:frames = @(New-LogFrame System OK '{broken')
        (Get-RemoteLog demo).Error | Should Be 'Unexpected remote output.'
        $script:frames += New-LogFrame System OK $script:entry
        (Get-RemoteLog demo).Status | Should Be FAIL
    }
    It 'enforces limits and marks a lower bound when a sentinel row exists' {
        $script:frames = @(New-LogFrame System OK ($script:entry + "`n" + $script:entry))
        $result = Get-RemoteLog demo -Limit 1
        $result.Entries.Count | Should Be 1
        $result.IsTruncated | Should Be $true
        $result.CountIsExact | Should Be $false
        $script:scriptText | Should Match 'sample_limit=2'
    }
    It 'flags the byte cap and preserves complete records before it' {
        $script:frames = @(New-LogFrame System PARTIAL ($script:entry + "`n{") 1)
        $result = Get-RemoteLog demo
        $result.Status | Should Be PARTIAL
        $result.Count | Should Be 1
        $result.IsTruncated | Should Be $true
    }
    It 'validates time, alias, entry limits and injection before SSH' {
        { Get-RemoteLog 'demo;id' } | Should Throw
        { Get-RemoteLog demo -Limit 501 } | Should Throw
        { Get-RemoteLog demo -Category Service -ServiceName 'ssh;id' } | Should Throw
        { Get-RemoteLog demo -Category Service -ServiceName '-ssh' } | Should Throw
        { Get-RemoteLog demo -TimeRange Custom -SinceUtc '2026-02-30T10:00:00Z' -UntilUtc '2026-03-01T12:00:00Z' } | Should Throw
        { Get-RemoteLog demo -TimeRange Custom -SinceUtc '2026-03-02T10:00:00Z' -UntilUtc '2026-03-01T12:00:00Z' } | Should Throw
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'supports service names, template instances and missing services' {
        $script:frames = @(New-LogFrame Service)
        $null = Get-RemoteLog demo -Category Service -ServiceName ssh
        $script:scriptText | Should Match "--unit='ssh.service'"
        $script:frames = @(New-LogFrame Service MISSING)
        $result = Get-RemoteLog demo -Category Service -ServiceName 'worker@blue\x2dgreen.service'
        $script:scriptText | Should Match ([regex]::Escape("worker@blue\x2dgreen.service"))
        $result.Message | Should Match 'service was not found'
    }
    It 'supports boot history and kernel time and priority selectors' {
        $script:frames = @(New-LogFrame Boot)
        $null = Get-RemoteLog demo -Category Boot
        $script:scriptText | Should Match 'journal Boot --boot=0'
        $script:frames = @(New-LogFrame Boot UNAVAILABLE)
        (Get-RemoteLog demo -Category Boot -Boot Previous).Status | Should Be UNAVAILABLE
        $script:scriptText | Should Match 'journal Boot --boot=-1'
        $script:frames = @(New-LogFrame Kernel)
        $null = Get-RemoteLog demo -Category Kernel -Priority Warning -TimeRange Custom -SinceUtc '2026-11-27T00:00:00Z' -UntilUtc '2026-11-28T00:00:00Z'
        $script:scriptText | Should Match "journal Kernel --since='2026-11-27T00:00:00Z' --until='2026-11-28T00:00:00Z' --priority=4 _TRANSPORT=kernel"
    }
    It 'identifies SSH failure evidence and uses Ubuntu journal identifiers' {
        $auth = $script:entry.Replace('"demo"','"sshd"').Replace('fixture','Failed password for alice from 192.0.2.1 port 42 ssh2')
        $script:frames = @(New-LogFrame Authentication OK $auth)
        (Get-RemoteLog demo -Category Authentication).Entries[0].AuthenticationFailure | Should Be $true
        $script:scriptText | Should Match 'ssh.service.*sshd.service'
        $script:scriptText | Should Match 'SYSLOG_FACILITY=4 .* SYSLOG_IDENTIFIER=sudo'
        $script:frames = @(New-LogFrame Errors)
        $null = Get-RemoteLog demo -Category Errors -Priority Emergency
        $script:scriptText | Should Match 'journal Errors.*--priority=0'
    }
    It 'matches metacharacters literally and keeps keywords out of the shell' {
        $keyword = 'a"b'' ; $(id) * [x]'
        $matched = $script:entry.Replace('fixture', 'a\"b'' ; $(id) * [x]')
        $script:frames = @(New-LogFrame Search OK ($script:entry + "`n" + $matched))
        $result = Get-RemoteLog demo -Category Search -Keyword $keyword
        $result.Count | Should Be 1
        $result.InspectedCount | Should Be 2
        $result.SampleLimit | Should Be 500
        $script:scriptText | Should Not Match ([regex]::Escape($keyword))
    }
    It 'runs all seven clear checks in one SSH invocation with T15b opt-in' {
        $script:frames = @(foreach ($name in @('Critical','Errors','FailedServices','ServiceErrors','Kernel','Authentication','Boot')) { New-LogFrame $name })
        $scan = Get-RemoteLogScan demo -PrepareAuthentication
        $scan.Status | Should Be PASS
        $scan.Checks.Count | Should Be 7
        $scan.Summary.PASS | Should Be 7
        $scan.TimeRange | Should Be 'Last 24 hours'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $PrepareAuthentication -and -not $BatchMode }
    }
    It 'distinguishes historical critical entries, current failed services and missing coverage' {
        $script:frames = @(
            (New-LogFrame Critical OK $script:entry)
            (New-LogFrame Errors OK $script:entry)
            (New-LogFrame FailedServices OK 'demo.service loaded failed failed Demo service')
            (New-LogFrame ServiceErrors ACCESSPARTIAL $script:entry)
            (New-LogFrame Kernel RESTRICTED)
            (New-LogFrame Authentication PARTIAL '' 1)
            (New-LogFrame Boot UNAVAILABLE)
        )
        $scan = Get-RemoteLogScan demo
        $scan.Status | Should Be FAIL
        $scan.Summary.WARN | Should Be 2
        $scan.Summary.RESTRICTED | Should Be 1
        $scan.Summary.UNAVAILABLE | Should Be 1
        $scan.Summary.PARTIAL | Should Be 2
        $scan.Checks[0].Issue | Should Be HistoricalIssue
        $scan.Checks[2].Issue | Should Be CurrentFailure
        $scan.Checks[2].Error | Should BeNullOrEmpty
    }
    It 'returns Restricted for a denied approved sudo read and opts into SSH PTY' {
        $script:frames = @(New-LogFrame Kernel RESTRICTED)
        (Get-RemoteLog demo -Category Kernel -Sudo).PermissionStatus | Should Be Restricted
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter { $LogInspectionSudo -and -not $BatchMode }
        $script:scriptText | Should Match 'sudo -p DEVOPS_SUDO_PASSWORD: -- /usr/bin/journalctl'
        $script:scriptText | Should Not Match '\bsudo -S\b'
    }
}

Describe 'Remote log menu and terminal rendering' {
    BeforeEach {
        $script:menus = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:menus.Dequeue() }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Write-DevOpsMessage { }
        Mock Write-Host { }
        Mock Show-RemoteLogResult { }
        Mock Get-RemoteLogScan {
            [pscustomobject]@{ Checks = @([pscustomobject]@{ PermissionStatus = 'Restricted' }) }
        }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'other' }; [pscustomobject]@{ Alias = 'demo' } }
        Mock Read-Host { $script:answer }
    }
    It 'declines sudo and returns via Back' {
        $script:answer = 'n'
        $script:menus.Enqueue(1); $script:menus.Enqueue(2); $script:menus.Enqueue(0)
        Show-RemoteLogMenu
        Assert-MockCalled Get-RemoteLogScan -Times 1 -Exactly -Scope It -ParameterFilter { $HostAlias -eq 'demo' -and $PrepareAuthentication -and -not $Sudo }
        Assert-MockCalled Get-RemoteLogScan -Times 0 -Exactly -Scope It -ParameterFilter { $Sudo }
    }
    It 'retries with explicit approval and the same alias' {
        $script:answer = 'yes'
        $script:menus.Enqueue(1); $script:menus.Enqueue(2); $script:menus.Enqueue(0)
        Show-RemoteLogMenu
        Assert-MockCalled Get-RemoteLogScan -Times 1 -Exactly -Scope It -ParameterFilter { $Sudo -and $HostAlias -eq 'demo' }
        Assert-MockCalled Show-Menu -Times 1 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
    }
    It 'does not scan or prompt for sudo when profile selection is cancelled' {
        $script:menus.Enqueue(1); $script:menus.Enqueue(0); $script:menus.Enqueue(0)
        Show-RemoteLogMenu
        Assert-MockCalled Get-RemoteLogScan -Times 0 -Exactly -Scope It
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
    }
    It 'strips terminal escapes and embedded newlines and bounds screen output' {
        $hostile = ([string][char]27) + '[2J' + ([char]0x202E) + "`n" + ('x' * 600)
        $clean = ConvertTo-RemoteLogDisplayText $hostile
        $clean | Should Not Match '[\p{Cc}\p{Cf}]'
        $clean.Length | Should Be 303
    }
    It 'routes main menu option 8' {
        Mock Show-RemoteLogMenu { }
        $script:menus.Enqueue(8); $script:menus.Enqueue(0)
        Start-DevOpsCLI
        Assert-MockCalled Show-RemoteLogMenu -Times 1 -Exactly -Scope It
    }
}

Describe 'Remote log Bash transport' {
    $bash = 'C:/Program Files/Git/bin/bash.exe'
    $fixture = Join-Path $TestDrive 'fixture binaries'
    $null = New-Item -ItemType Directory -Path $fixture
    $journal = @'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        --boot=-1) echo 'Failed to look up boot -1: No data available' >&2; exit 1 ;;
        --unit=broken.service) echo 'unrecognized option' >&2; exit 1 ;;
    esac
done
if [[ $DEVOPS_LOG_CASE == restricted ]]; then
    echo 'No journal files were opened due to insufficient permissions.' >&2
    exit 1
fi
printf '%s\n' '{"__REALTIME_TIMESTAMP":"1760000000000000","MESSAGE":"fixture","PRIORITY":"3","_SYSTEMD_UNIT":"demo.service"}'
'@
    $systemctl = @'
#!/usr/bin/env bash
if [[ $1 == show ]]; then
    if [[ $* == *missing.service ]]; then echo not-found; else echo loaded; fi
else
    echo 'demo.service loaded failed failed Demo service'
fi
'@
    $programs = @{ journalctl = $journal; systemctl = $systemctl }
    foreach ($file in $programs.Keys) {
        [IO.File]::WriteAllText((Join-Path $fixture $file), ($programs[$file].Replace("`r", '') + "`n"))
    }
    BeforeEach {
        $env:DEVOPS_LOG_FIXTURE = $fixture
        $env:DEVOPS_LOG_CASE = ''
        Mock Invoke-SSHCommand {
            # Decode nothing here. Exercise the exact shell command built for SSH.
            $prefix = 'PATH="$(cygpath -u "$DEVOPS_LOG_FIXTURE"):$PATH"; export PATH; '
            if ($env:DEVOPS_LOG_CASE -eq 'missing') {
                $prefix += 'command() { if [[ $* == *journalctl* ]]; then return 1; else builtin command "$@"; fi; }; export -f command; '
            }
            $shellFile = Join-Path $fixture 'run.sh'
            [IO.File]::WriteAllText($shellFile, ($prefix + $Command + "`n"))
            $output = & $bash $shellFile
            [pscustomobject]@{ Success = $LASTEXITCODE -eq 0; ExitCode = $LASTEXITCODE; Output = $output -join "`n" }
        }
    }
    AfterEach {
        Remove-Item Env:DEVOPS_LOG_FIXTURE, Env:DEVOPS_LOG_CASE -ErrorAction SilentlyContinue
    }
    It 'runs actual LF-normalized shell transport and JSON collection' -Skip:(-not (Test-Path $bash)) {
        (Get-RemoteLog demo).Entries[0].Message | Should Be fixture
        (Get-RemoteLog demo -Category Service -ServiceName 'worker@blue.service').Status | Should Be PASS
        (Get-RemoteLog demo -Category Service -ServiceName missing).Message | Should Match 'not found'
        (Get-RemoteLog demo -Category Boot -Boot Previous).Status | Should Be UNAVAILABLE
        (Get-RemoteLog demo -Category Service -ServiceName broken).Status | Should Be UNAVAILABLE
    }
    It 'continues failed-unit inspection after journal permission denial' -Skip:(-not (Test-Path $bash)) {
        $env:DEVOPS_LOG_CASE = 'restricted'
        $scan = Get-RemoteLogScan demo
        $scan.Summary.RESTRICTED | Should Be 6
        $scan.Checks[2].Issue | Should Be CurrentFailure
    }
    It 'reports missing journalctl while inspecting failed units' -Skip:(-not (Test-Path $bash)) {
        $env:DEVOPS_LOG_CASE = 'missing'
        $scan = Get-RemoteLogScan demo
        $scan.Summary.UNAVAILABLE | Should Be 6
        $scan.Checks[2].Issue | Should Be CurrentFailure
    }
}

Describe 'Native log SSH transport' {
    $script:probe = Join-Path $TestDrive 'log ssh recorder.exe'
    Add-Type -OutputAssembly $script:probe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
using System.Threading;
public class LogSSHFixture {
    public static int Main(string[] args) {
        string path = Assembly.GetExecutingAssembly().Location;
        if (args.Length == 1 && args[0] == "setup-progress-fixture") {
            Console.Write("\nDEVOPS_DOCKER_SETUP_STA");
            Console.Out.Flush();
            Thread.Sleep(150);
            Console.WriteLine("RTED");
            Console.WriteLine("DEVOPS_DOCKER_SETUP_REFRESHING");
            Console.Out.Flush();
            for (int i=0; i<100 && !File.Exists(path + ".running"); i++) Thread.Sleep(25);
            return File.Exists(path + ".running") ? 0 : 70;
        }
        File.WriteAllLines(path + ".args", args);
        File.WriteAllText(path + ".terminal", Console.IsInputRedirected.ToString());
        Console.Write("DEVOPS_SUDO_");
        Console.Out.Flush();
        Thread.Sleep(150);
        Console.Write("PASSWORD:");
        Console.Out.Flush();
        for (int i=0; i<100 && !File.Exists(path + ".prompt"); i++) Thread.Sleep(25);
        if (!File.Exists(path + ".prompt")) return 70;
        Console.WriteLine("\nDEVOPS_LOG System OK 0\nDEVOPS_LOG_END");
        Console.Error.Write("fixture diagnostic");
        return 0;
    }
}
'@
    It 'shows the native no-newline prompt before completion and retains SSH argv and stdin' {
        Mock Get-Command { [pscustomobject]@{ Source = $script:probe } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Write-Host { [IO.File]::WriteAllText($script:probe + '.prompt', 'shown') } -ParameterFilter { $Object -eq 'Ubuntu sudo password: ' -and $NoNewline }
        $result = Get-RemoteLog demo -Sudo
        $result.Status | Should Be PASS
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { $Object -eq 'Ubuntu sudo password: ' }
        $argv = [IO.File]::ReadAllLines($script:probe + '.args')
        ($argv -contains '-tt') | Should Be $true
        ($argv -contains 'StrictHostKeyChecking=yes') | Should Be $true
        ($argv -contains 'ForwardAgent=no') | Should Be $true
        $argv[-2] | Should Be demo
        $argv[-1] | Should Match "^timeout .* bash -c 'source <\(printf %s "
        [IO.File]::ReadAllText($script:probe + '.terminal') | Should Be ([Console]::IsInputRedirected.ToString())
    }
    It 'shows Docker Setup start and APT progress before the native process exits' {
        Mock Restore-DevOpsConsoleState {}
        Mock Write-Host { } -ParameterFilter { "$Object" -match 'Docker Setup started' }
        Mock Write-Host { [IO.File]::WriteAllText($script:probe + '.running', 'shown') } -ParameterFilter { "$Object" -match 'Refreshing system APT indexes' }
        $exitCode = Invoke-SSHLogTerminal -Executable $script:probe -Arguments 'setup-progress-fixture' `
            -OutputFile (Join-Path $TestDrive 'setup.stdout') -ErrorFile (Join-Path $TestDrive 'setup.stderr')
        $exitCode | Should Be 0
        $rawOutput = [IO.File]::ReadAllText((Join-Path $TestDrive 'setup.stdout'))
        $rawOutput | Should Be "`nDEVOPS_DOCKER_SETUP_STARTED`r`nDEVOPS_DOCKER_SETUP_REFRESHING`r`n"
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match 'Docker Setup started' }
        Assert-MockCalled Write-Host -Times 1 -Exactly -Scope It -ParameterFilter { "$Object" -match 'Refreshing system APT indexes' }
        Assert-MockCalled Restore-DevOpsConsoleState -Times 1 -Exactly -Scope It
    }
}
