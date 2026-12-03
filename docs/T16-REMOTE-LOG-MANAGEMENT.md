# T16 — Remote Log Management

**COMPLETE — VERIFIED**

The project owner confirmed that T16 manual acceptance passed on Ubuntu on
2026-11-29.

Started on the clean `feature/t16-remote-log-management` branch. The audit found
an explicit loader and numbered menus, T14/T15 collectors using the structured
SSH executor, T15 interactive sudo using an inherited console with a remote PTY,
and T15b's opt-in authentication preparation. Pester 3.4.0 is installed.
Recursive Pester discovery has existing failures documented in the
[testing guide](developer/testing.md). The owner reported T15b accepted.

## Implementation

- Added `src/SSH/Remote/Get-RemoteLog.ps1`, `src/SSH/Remote/Logs/RemoteLogInspection.sh`,
  `Show-RemoteLogMenu.ps1` and `tests/SSH/Remote/RemoteLog.Tests.ps1`.
- Modified `devops.ps1` and `Invoke-SSHCommand.ps1`. Updated README, roadmap,
  user guide, getting started, troubleshooting, developer architecture, function
  reference and testing docs. Added the [user guide](user/remote-logs.md).
- Main menu option 8 exposes Quick Scan and the seven individual log views.
  Quick Scan runs seven checks in a single SSH command. An approved sudo retry
  uses one more connection with the same alias. Failed-service discovery uses
  systemctl's existing list-unit pattern within the combined command.
- Bash code travels in a Base64 envelope normalized to LF, with a separate
  descriptor for the script. Stdin remains available to the remote terminal.
  The common SSH executor retains its original result fields and default paths.
  Log options preserve strict host verification, disable forwarding, and reuse
  T15b authentication when the caller opts in.
- The optional privilege path uses a PTY with inherited input. Only journalctl
  reads run through sudo. Local display watches for the fixed sudo prompt even
  without a newline. Remote echo is disabled for sudo inspection. Structured
  responses are framed separately from terminal text. The CLI does not handle
  passwords or display raw SSH/sudo diagnostics. Displayed message fields have
  control characters stripped and are shortened for readability.

## Structured results and limits

`Get-RemoteLog` returns one check with HostAlias, CheckName, Category, Status,
Success, TimeRange, Count, CountIsExact, Entries, InspectedCount, SampleLimit,
IsTruncated, PermissionStatus, Issue, Message, Recommendations and Error.
Each journal entry includes UTC time, priority when present, service/source
metadata, message availability, and SSH failure evidence. Failed service rows
include the service, description and state. Data fields may contain untrusted
log text and require safe rendering before use in another interface.

`Get-RemoteLogScan` returns HostAlias, TimeRange, Status, Success, Checks,
Summary, Recommendations and Error. Per-check states are PASS, WARN, FAIL,
RESTRICTED, PARTIAL and UNAVAILABLE. Success means PASS or WARN. Historical
evidence sets Issue=HistoricalIssue. A currently failed service sets
Issue=CurrentFailure. Failed queries report Error. An incomplete check makes
the overall status PARTIAL unless a check or transport failed. A check can
contain evidence and still have a lower-bound count. Display-only truncation
can coexist with an exact count. Counts cover retained, visible data only;
categories overlap. Consumers should examine individual check coverage and
Issue alongside Status. These fields support T24, T25 Quick Deploy and T26
without implementing deployment policies.

Default collection limits are 50 displayed entries and at most 500 sample rows
for searches and each scan check, with an extra row for detection. Each remote
query caps output at 512 KiB. The remote inspection deadline is 120 seconds
with per-query limits of 10 seconds for normal reads and 45 seconds for
privileged reads. Sudo timestamp policy can cause multiple prompts. Failed
authorization suppresses later journal attempts in that privileged scan.
A pure byte-limit or parsing partial does not offer sudo. The optional sudo
branch also bounds captured output and how long it waits for SSH output.

Journal history depends on server retention and visibility. Older systemd
versions without the required options can return UNAVAILABLE. Auth sources are
journal-only and the SSH evidence patterns are deliberately limited. Journalctl
may omit large fields. Access detection combines diagnostics and an unfiltered
system-journal probe. An empty probe can be ambiguous on systems with unusual
ACLs, so coverage can be reported conservatively. No system or security setting
changes are required. The existing automatic SSH agent path can ask for consent
as before. Programmatic log calls default to batch SSH; `-Sudo` represents
prior caller approval and requires an interactive console.

## Automated verification

Each isolated run uses a fresh Windows PowerShell 5.1.26100.9818 process with Pester 3.4.0.
Fixture checks use a native Windows SSH recorder and Git Bash stub programs.
They exercise the transport, exit handling, terminal prompt visibility, result
classification, limits and fallback without SSH credentials or server access.

| `$suite` | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| SSH/Remote/RemoteLog.Tests.ps1 | 22 | 0 | 0 |
| SSH/Remote/RemoteServiceAction.Tests.ps1 | 11 | 0 | 0 |
| SSH/Agent/SSHAgent.Tests.ps1 | 47 | 0 | 0 |
| SSH/Agent/SSHAuthentication.Integration.Tests.ps1 | 18 | 0 | 0 |
| SSH/Setup/SSHQuickSetup.Tests.ps1 | 32 | 0 | 0 |
| SSH/Config | 14 | 0 | 0 |
| SSH/Key/SSHKey.Tests.ps1 | 19 | 0 | 0 |
| SSH/InstallPublicKey.Tests.ps1 | 25 | 0 | 0 |
| UI/Menu.Tests.ps1 | 17 | 0 | 0 |

From the repository root, the suite commands used this invocation with each
table value substituted:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
& 'C:/Program Files/Git/bin/bash.exe' -n src/SSH/Remote/Logs/RemoteLogInspection.sh
git diff --check
```

T14 collector output contracts, T15 service and console fixtures, and T15b agent
and fallback tests are covered by the isolated runs. Whole-repository discovery
still encounters the nested Pester state failure and deleted legacy SSH imports.
The recursive run reported 6 passed and 15 failed. An untouched HEAD archive
reported 6 passed and 14 failed. The extra failure is discovery of the new
suite after Pester state has already failed. All 44 PowerShell scripts parse.
The project owner's Ubuntu acceptance is recorded below, separately from the
automated runs.

## Manual acceptance

The project owner confirmed that the Ubuntu acceptance checklist passed.
The checklist remains available for future regression checks.

Use an authorized Ubuntu account and read-only operations. Use existing log
evidence. Leave services, security settings and log retention intact.

1. Open main menu 8 and run Quick Error Log Scan.
2. Select one saved profile and confirm it shows the default last 24 hours.
3. Review all seven diagnostic rows, counts, classifications and recommendations.
4. Compare system logs with a read-only journalctl query.
5. View an existing systemd service, and a template instance if one is present.
6. View current and previous boot. If previous history is absent, verify the message.
7. View kernel entries with time and severity filters.
8. View authentication logs and confirm known SSH failure messages are marked as evidence.
9. Compare recent errors at Error and Warning.
10. Search a known literal phrase and check quoted/metacharacter input.
11. Verify a custom UTC range and rejection of invalid/inverted timestamps.
12. Set a small entry limit and confirm the limit and coverage are visible.
13. Use an existing restricted account. Confirm available checks still complete.
14. Decline sudo and verify the first result remains available.
15. Where authorized, approve sudo and confirm its native password prompt works.
16. Run more log actions with a loaded SSH identity and verify reuse.
17. Run with standard SSH authentication and verify fallback without agent setup.
18. Confirm Back and cancellation return to the expected menu.
19. Check that T14 system information, T15 service inspection and T15b agent
    status still work. Use read-only actions during this acceptance pass.
20. Confirm consult-only behavior and compare exact versus bounded counts.

Next planned task: T17 Remote Process Management.

Reference: [systemd journalctl](https://www.freedesktop.org/software/systemd/man/latest/journalctl.html)
and [systemd timestamp syntax](https://www.freedesktop.org/software/systemd/man/latest/systemd.time.html).
