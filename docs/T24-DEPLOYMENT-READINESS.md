# T24 Deployment Readiness and Validation

See [Deployment Readiness](user/deployment-readiness.md) for the menu, plan
inputs, and gate policy.

## PowerShell entry points

Dot-source the CLI from Windows PowerShell 5.1. Use the already-selected alias
and supply the same in-memory plan used by the menu.

```powershell
. ./devops.ps1
$plan = @{
    Mode = 'Artifact'
    Deployment = 'First'
    ArtifactPath = './README.md'
    TargetDirectory = '/srv/example-release'
    AllowCreateTarget = $true
    Runtime = 'bash'
    RequiredPorts = @()
    RequiredEndpoints = @()
    EnvironmentFiles = @()
}
$validation = Test-DeploymentPlan -Plan $plan
$readiness = Invoke-DeploymentPreflight -HostAlias $selectedProfile.Alias -Plan $plan
$readiness.Checks | Select-Object Check, Target, Requirement, Status, Verification, Effect, Reason
```

`Test-DeploymentPlan` returns `Valid`, field-specific `Issues`, a redacted
`Summary`, and normalized `Inputs` for a valid plan. It performs no SSH calls.
`Invoke-DeploymentPreflight` validates the original plan and defaults to SSH
batch mode. `-InteractiveAuthentication` enables shared authentication
preparation and native OpenSSH prompts for interactive callers. The selected
alias, strict host-key verification, and configured identity handling stay in
the existing SSH transport.

The readiness result exposes `HostAlias`, `Summary`, `StartedAtUtc`,
`CheckedAtUtc`, `Checks`, `Blockers`, `Warnings`, and `Status`.
Check identifiers are stable within the plan. `*.Endpoint.N`,
`Environment.N`, and indexed validation fields refer to one-based plan
entries. Each finding has `Check`, `Target`, `Requirement`, `Status`,
`Verification`, `Evidence`, `Effect`, `Reason`, and `NextStep`.
Use `Status` and the structured findings for decisions. Human-readable
messages and raw collector observations can change independently.

The preflight groups evidence without a collector into one bounded Bash
read, then uses T18 Quick, T20 All, T16 Errors, and the applicable T19
Listeners and TCP, T23 Check, and T23b Plan operations. T22's local path and
regular-file helpers validate the artifact. The Bash read checks the actual
destination filesystem because T18's inventory does not resolve the target
path or its existing parent. Valid early findings survive later collector
failures. If SSH execution cannot be established, dependent reads are skipped
and marked unverified.

## T25 Quick Deploy handoff

Keep the exact plan and alias used for the report. T25 should review the
structured gate and blocker reasons, then ask the operator to confirm the
deployment before any mutation. Treat the completion timestamp as a snapshot
and recheck conditions that may have changed. When a backup is required, T25
must create and verify it on the same host using the approved plan's exact
files before performing the approved deployment. T23b's Plan result confirms
readiness observations and reserves no archive. See [T23b integration](T23b-BACKUP-RECOVERY.md#quick-deploy-integration).

See [testing](developer/testing.md#t24-deployment-readiness) for fixture and
live results.

## Changed files

- Menu and entry points: `devops.ps1`, `Show-DeploymentMenu.ps1`,
  `Test-DeploymentPlan.ps1`, and `Invoke-DeploymentPreflight.ps1`.
- Workers and shared transport: `RemoteDeploymentPreflight.sh`,
  `Invoke-SSHCommand.ps1`, `Invoke-RemoteBackup.ps1`, `RemoteBackup.sh`,
  `Get-RemoteDocker.ps1`, and `RemoteDocker.py`.
- Tests: `DeploymentPreflight.Tests.ps1`, `DeploymentPreflightWorker.Tests.sh`,
  `RemoteBackupWorker.Tests.sh`, and `RemoteDockerWorker.Tests.py`.
- Documentation: the README, roadmap, T23b and T24 task notes, developer
  testing guide, user guide index, getting-started menu list, and Deployment
  Readiness guide.
