# T17 - Remote Process Management

**COMPLETE — VERIFIED** (2026-11-29)

## Audit and integration

Started on clean `main`. No AGENTS.md was found in the repository or checked
parent directories. README, roadmap, T16 report, user log guide, testing guide,
menu/loader, SSH executor, authentication, config reader, service confirmation,
and Pester fixtures were reviewed. No conflicting T17 definition was found.
Windows PowerShell 5.1.26100.9818 and Pester 3.4.0 are installed and used.

The entry point explicitly dot-sources function files. Main option 9 uses
Show-Menu and Invoke-DevOpsAction, including pause/error recovery and Back.
T17 originally combined Get-SSHConfig with the existing numeric Show-Menu.
T17b moved that selection into the shared `Select-SSHProfile` helper.
The process display reuses T16's terminal text sanitizer.
Invoke-SSHCommand's existing non-sudo LogInspection transport
provides reliable native exit capture, strict host verification, disabled
forwarding, keepalives and interactive authentication preparation without
changing the executor or profile format. Direct function calls default to batch.

## Implementation

All five actions share a fixed Python worker sent through T16's LF-normalized
Base64/Bash envelope, bounded remotely by timeout. The worker invokes ps through
an argument array and emits JSON. No search input is sent remotely. Names are
collected without raw command arguments. Quick Check uses the same rows as List
and shows total count plus top five CPU and memory rows. Tables show 50 rows
and disclose omissions. Inspection includes parent, owner, state, percentages,
start time and elapsed seconds. Empty results, missing processes, changed
identity, malformed output, unavailable tooling, permission denial, command
failure and SSH failure have separate diagnostics.

Stop validates before SSH, blocks PID 1, inspects before confirmation and
accepts only explicit yes. It pins a process with pidfd_open, compares boot ID
and proc start ticks immediately before pidfd_send_signal(SIGTERM), and polls
that pidfd for three seconds. This avoids signaling a replacement process during
PID reuse. Missing/changed/unreadable identities and missing pidfd capability
send no signal. Delivery without exit is StillRunning; verification failure is
Unknown; only pidfd exit readiness establishes Exited. There is no escalation,
bulk operation, sudo or service management. Python 3.9+ and a supporting Linux
kernel are required for Stop; unsupported hosts fail closed. See the
[user guide](user/remote-processes.md) for dependencies and live acceptance steps.

## Automated results

Fresh Windows PowerShell 5.1 processes selected Pester 3.4.0 explicitly.
All isolated suites have zero failures and zero skipped tests:

| Suite under tests/ | Passed |
| --- | ---: |
| SSH/Remote/RemoteProcess.Tests.ps1 | 15 |
| SSH/Remote/RemoteLog.Tests.ps1 | 22 |
| SSH/Remote/RemoteServiceAction.Tests.ps1 | 11 |
| SSH/Agent/SSHAgent.Tests.ps1 | 47 |
| SSH/Agent/SSHAuthentication.Integration.Tests.ps1 | 18 |
| SSH/Setup/SSHQuickSetup.Tests.ps1 | 32 |
| SSH/Config | 14 |
| SSH/Key/SSHKey.Tests.ps1 | 19 |
| SSH/InstallPublicKey.Tests.ps1 | 25 |
| UI/Menu.Tests.ps1 | 17 |
| Total isolated Pester tests | 220 |

The T17 suite invokes 18 additional standard-library Python worker tests.
These mock kernel calls, ps and proc reads; no real signal or SSH is used.
They cover identity mismatch/disappearance/unreadability, pidfd unavailability,
permission denial, verified exit, delivery without exit, verification errors,
proc stat parsing with parentheses, and fixed ps arguments. Pester checks
literal punctuation/case, invalid PID/identity rejection before SSH, no Stop SSH
operation on cancellation or inspection mismatch, confirmed identity forwarding,
structured errors and all five menu routes.

Exact isolated commands (each suite table value substituted for `$suite`):

```powershell
$suites = @('SSH/Remote/RemoteProcess.Tests.ps1','SSH/Remote/RemoteLog.Tests.ps1','SSH/Remote/RemoteServiceAction.Tests.ps1','SSH/Agent/SSHAgent.Tests.ps1','SSH/Agent/SSHAuthentication.Integration.Tests.ps1','SSH/Setup/SSHQuickSetup.Tests.ps1','SSH/Config','SSH/Key/SSHKey.Tests.ps1','SSH/InstallPublicKey.Tests.ps1','UI/Menu.Tests.ps1')
foreach ($suite in $suites) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
}
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/RemoteProcess.Tests.ps1 -EnableExit"
python tests/SSH/Remote/RemoteProcessWorker.Tests.py src/SSH/Remote/Processes/RemoteProcess.py
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
git diff --check
```

The recursive command reported **6 passed, 16 failed, 0 skipped**. It hits the
already documented nested Pester discovery/state error and deleted legacy
SSHDetection.ps1/SSHKeyInstall.ps1 imports. The T17 suite adds a discovery entry
after Pester state has failed; these totals are not isolated feature coverage.
No unrelated legacy tests were changed. The complete suite remains red.
All project PowerShell files parse with the Windows PowerShell 5.1 parser;
worker source compiles through the fixture import; git diff --check passes.

## Live Ubuntu outcome

A permitted read-only Get-SSHConfig check found ubuntu-dev. An actual batch
Invoke-RemoteProcess call through that alias returned SSH exit 255. The existing
Test-SSHConnection -Alias ubuntu-dev returned Reachable=False, Connection timed
out. No native SSH diagnostics, identity files or credentials were displayed.
No remote process was created or signaled during the agent-run checks.

On 2026-11-29, the project owner confirmed that all T17 manual checks passed
and were clear. This records owner-confirmed acceptance of the five normal-menu
actions, disposable-process Stop, navigation, and live SSH authentication
checks. The agent did not repeat those live checks. This confirmation supersedes
the earlier live-verification-pending status; the initial timeout remains part
of the execution record. The known recursive Pester discovery failures remain
unresolved and separate from the passing isolated suites and manual acceptance.
