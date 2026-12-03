# Windows PowerShell 5.1 / Pester 3.4.0. SSH and console input are mocked.
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Server health collector' {
    BeforeEach {
        $script:healthFrames = @'
DEVOPS_HEALTH {"Check":"Identity","Status":"OK","Measurements":{"Hostname":"demo","OS":"Ubuntu","Uptime":"up 2 hours"},"Issues":[]}
DEVOPS_HEALTH {"Check":"CPU","Status":"OK","Measurements":{"LogicalCPUs":4,"UtilizationPercent":12.5,"SampleSeconds":1.01,"Load1Minute":0.31,"Load5Minutes":0.45,"Load15Minutes":0.52},"Issues":[]}
DEVOPS_HEALTH {"Check":"Memory","Status":"OK","Measurements":{"MemoryTotalBytes":2147483648,"MemoryAvailableBytes":1073741824,"SwapStatus":"NoSwap","SwapTotalBytes":0,"SwapUsedBytes":0},"Issues":[]}
DEVOPS_HEALTH {"Check":"Storage","Status":"Partial","Measurements":{"Filesystems":[{"MountPoint":"/","MountId":20,"FilesystemType":"overlay","TotalBytes":409600,"UsedBytes":100,"AvailableBytes":409500,"UsagePercent":1,"InodeStatus":"Unsupported"}]},"Issues":["Filesystem does not report inode counts."]}
'@
        $script:healthExitCode = 0
        Mock Invoke-SSHCommand {
            $script:commandText = $Command
            [pscustomobject]@{
                Output = $script:healthFrames
                ExitCode = $script:healthExitCode
                Success = $script:healthExitCode -eq 0
                Error = 'private native diagnostics'
            }
        }
        Mock Select-SSHProfile { throw 'Explicit alias must not prompt' }
        Mock Read-Host { throw 'Collector must not read terminal input' }
        Mock Write-Host { throw 'Collector must not render' }
    }
    It 'collects one batch of measurements without opening a selector' {
        $result = Get-RemoteServerHealth -HostAlias 'Demo'
        $result.HostAlias | Should Be 'Demo'
        $result.Check | Should Be Quick
        $result.Status | Should Be Partial
        ($result.Sections.Check -join ',') | Should Be 'Identity,CPU,Memory,Storage'
        $result.Sections[1].Measurements.UtilizationPercent | Should Be 12.5
        $result.Sections[2].Measurements.SwapStatus | Should Be NoSwap
        $result.Sections[2].Measurements.SwapUsedBytes | Should Be 0
        $row = $result.Sections[3].Measurements.Filesystems[0]
        $row.MountId | Should Be 20
        $row.InodeStatus | Should Be Unsupported
        ($null -eq $row.TotalInodes) | Should Be $true
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $BatchMode -and $LogInspection -and -not $PrepareAuthentication -and $HostAlias -ceq 'Demo'
        }
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        Assert-MockCalled Select-SSHProfile -Times 0 -Exactly -Scope It
    }
    It 'uses the same CPU contract individually and supports interactive authentication' {
        $quick = Get-RemoteServerHealth demo
        $cpu = Get-RemoteServerHealth demo -Check cpu -PrepareAuthentication
        $cpu.Sections.Count | Should Be 1
        ($cpu.Sections[0].Measurements | ConvertTo-Json -Compress) |
            Should Be ($quick.Sections[1].Measurements | ConvertTo-Json -Compress)
        $script:commandText | Should Match 'bash CPU$'
        $encoded = [regex]::Match($script:commandText, 'printf %s ([A-Za-z0-9+/=]+)').Groups[1].Value
        $worker = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
        $worker | Should Match 'python3 -B - CPU'
        $worker | Should Not Match '\r'
        Assert-MockCalled Invoke-SSHCommand -Times 1 -Exactly -Scope It -ParameterFilter {
            $PrepareAuthentication -and -not $BatchMode
        }
    }
    It 'keeps valid sections after malformed frames, duplicate frames, or a remote timeout' {
        $cpuFrame = ($script:healthFrames -split '\r?\n')[1]
        $script:healthFrames = @($cpuFrame, 'DEVOPS_HEALTH {malformed', $cpuFrame,
            'DEVOPS_HEALTH {"Check":"Memory","Status":"Partial","Measurements":{"MemoryTotalBytes":123,"SwapStatus":"Unavailable"},"Issues":["SwapFree: missing or invalid data."]}') -join [Environment]::NewLine
        $script:healthExitCode = 124
        $result = Get-RemoteServerHealth demo
        $result.Status | Should Be Partial
        $result.Message | Should Match 'time limit'
        $result.Sections[1].Status | Should Be Unavailable
        $result.Sections[2].Measurements.MemoryTotalBytes | Should Be 123
        $result.Sections[2].Measurements.SwapStatus | Should Be Unavailable
        $result.Sections[3].Status | Should Be Unavailable
    }
    It 'reports transport and missing tooling separately without leaking stderr' {
        $script:healthFrames = ''
        $script:healthExitCode = 255
        $result = Get-RemoteServerHealth demo -Check Storage
        $result.Status | Should Be Unavailable
        $result.Message | Should Match 'SSH connection or authentication'
        $result.Message | Should Not Match 'private'
        $script:healthExitCode = 127
        (Get-RemoteServerHealth demo -Check Storage).Message | Should Match 'tooling'
    }
    It 'rejects a nonnumeric measurement without discarding other sections' {
        $script:healthFrames = $script:healthFrames.Replace('"UtilizationPercent":12.5', '"UtilizationPercent":"invalid"')
        $result = Get-RemoteServerHealth demo
        $result.Sections[1].Status | Should Be Unavailable
        $result.Sections[0].Status | Should Be OK
        $result.Sections[2].Status | Should Be OK
    }
    It 'rejects an invalid alias before sending an SSH command' {
        { Get-RemoteServerHealth 'bad;alias' } | Should Throw
        Assert-MockCalled Invoke-SSHCommand -Times 0 -Exactly -Scope It
    }
    It 'exercises Python interpretation of Linux fixtures' {
        $python = Get-Command python -CommandType Application -ErrorAction Stop | Select-Object -First 1
        & $python.Source (Join-Path $PSScriptRoot 'RemoteServerHealthWorker.Tests.py') (Join-Path $root 'src/SSH/Remote/ServerHealth/RemoteServerHealth.py') |
            Out-String | Out-Host
        $LASTEXITCODE | Should Be 0
    }
}

Describe 'Server health menu' {
    BeforeEach {
        $script:healthChoices = New-Object 'System.Collections.Generic.Queue[int]'
        Mock Show-Menu { $script:healthChoices.Dequeue() }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias='other' }; [pscustomobject]@{ Alias='demo' } }
        Mock Get-RemoteServerHealth { [pscustomobject]@{ HostAlias = $HostAlias } }
        Mock Show-RemoteServerHealthResult { }
        Mock Write-DevOpsMessage { }
        Mock Write-Host { }
    }
    It 'reaches all actions through the main menu and selects once per action' {
        $script:healthChoices.Enqueue(10)
        foreach ($choice in 1..4) { $script:healthChoices.Enqueue($choice); $script:healthChoices.Enqueue(2) }
        $script:healthChoices.Enqueue(0)
        $script:healthChoices.Enqueue(0)
        Start-DevOpsCLI
        foreach ($expected in @('Quick', 'CPU', 'Memory', 'Storage')) {
            Assert-MockCalled Get-RemoteServerHealth -Times 1 -Exactly -Scope It -ParameterFilter {
                $HostAlias -eq 'demo' -and $Check -eq $expected -and $PrepareAuthentication
            }
        }
        Assert-MockCalled Show-Menu -Times 4 -Exactly -Scope It -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Show-RemoteServerHealthResult -Times 4 -Exactly -Scope It
    }
    It 'skips collection for cancellation and an empty profile list' {
        $script:healthChoices.Enqueue(1); $script:healthChoices.Enqueue(0); $script:healthChoices.Enqueue(0)
        Show-RemoteServerHealthMenu
        Mock Get-SSHConfig { }
        $script:healthChoices.Enqueue(2); $script:healthChoices.Enqueue(0)
        Show-RemoteServerHealthMenu
        Assert-MockCalled Get-RemoteServerHealth -Times 0 -Exactly -Scope It
        Assert-MockCalled Write-DevOpsMessage -Times 1 -Exactly -Scope It -ParameterFilter {
            $Message -match 'No saved SSH profiles'
        }
    }
}
