# Run from the repository root in Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'

$suites = @(
    'tests/Common/Common.Tests.ps1'
    'tests/SSH/Agent/SSHAgent.Tests.ps1'
    'tests/SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'tests/SSH/Config/SSHConfig.Integration.Tests.ps1'
    'tests/SSH/Config/SSHConfig.Tests.ps1'
    'tests/SSH/InstallPublicKey.Tests.ps1'
    'tests/SSH/Key/SSHKey.Tests.ps1'
    'tests/SSH/Remote/DeploymentPreflight.Tests.ps1'
    'tests/SSH/Remote/DeploymentProfiles.Tests.ps1'
    'tests/SSH/Remote/QuickDeploy.Tests.ps1'
    'tests/SSH/Remote/RemoteBackup.Tests.ps1'
    'tests/SSH/Remote/RemoteDocker.Tests.ps1'
    'tests/SSH/Remote/RemoteDockerSetup.Tests.ps1'
    'tests/SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'tests/SSH/Remote/RemoteLog.Tests.ps1'
    'tests/SSH/Remote/RemoteNetworkDiagnostics.Tests.ps1'
    'tests/SSH/Remote/RemoteProcess.Tests.ps1'
    'tests/SSH/Remote/RemoteServerHealth.Tests.ps1'
    'tests/SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'tests/SSH/Remote/RemoteServiceAction.Tests.ps1'
    'tests/SSH/Setup/SSHQuickSetup.Tests.ps1'
    'tests/UI/Menu.Tests.ps1'
)
$runSuite = @'
Import-Module Pester -RequiredVersion 3.4.0 -ErrorAction Stop
$suite = $env:DEVOPS_CI_PESTER_SUITE
if (-not (Test-Path -LiteralPath $suite -PathType Leaf)) {
    throw ('Required suite file is missing: ' + $suite)
}
$result = Invoke-Pester -Script $suite -PassThru
if (-not $result.PassedCount -or $result.FailedCount -or $result.SkippedCount -or $result.PassedCount -ne $result.TotalCount) {
    throw ('Required suite must discover and pass all its tests: ' + $suite)
}
Write-Host ('Passed {0}/{1} tests' -f $result.PassedCount, $result.TotalCount)
exit 0
'@
# Isolate Pester 3's mocks and native fixture types in a child process per file.
$failed = @()
foreach ($suite in $suites) {
    if ($env:GITHUB_ACTIONS) { Write-Host "::group::$suite" }
    else { Write-Host "Running $suite" }
    $env:DEVOPS_CI_PESTER_SUITE = $suite
    powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $runSuite
    $suiteExit = $LASTEXITCODE
    if ($env:GITHUB_ACTIONS) { Write-Host '::endgroup::' }
    if ($suiteExit -ne 0) {
        Write-Host "Pester suite failed (exit ${suiteExit}): $suite"
        $failed += $suite
    }
}
if ($failed.Count) {
    throw "Failed Pester suites: $($failed -join ', ')"
}
