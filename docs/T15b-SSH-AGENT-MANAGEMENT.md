# T15b - SSH Agent Management and Authentication Convenience

**IMPLEMENTED — PENDING MANUAL ACCEPTANCE**

Implemented and locally tested on 2026-11-28 with Windows PowerShell
5.1.26100.9818 and Pester 3.4.0. Real UAC, passphrases and Ubuntu acceptance have
not been executed. No real service state, loaded identity, SSH configuration,
private key or remote server was changed during implementation/testing.

## Repository audit

- Started on `feature/t15b-ssh-agent-management` with a clean working tree.
  No AGENTS.md or existing roadmap file was present in the checkout. Existing
  developer architecture, contribution, testing, security, SSH function guides,
  Quick Setup documentation and T15.4 report were reviewed before implementation.
- Runtime uses an explicit dot-source list in `devops.ps1`; no module/framework
  is required. Existing menus use Show-Menu, Invoke-DevOpsAction and 0 Back/Exit.
- Native network paths: Connect-SSH; Invoke-SSHCommand (system information and
  service list/status); Invoke-RemoteServiceAction (its own Start-Process);
  Install-SSHPublicKey; Invoke-SSHQuickSetupClient (bootstrap and verification).
  No SCP/SFTP execution path exists. `ssh -G` in connection/config CRUD functions
  evaluates local configuration and requires no authentication preparation.
- Test-SSHConnection probes TCP only. Bootstrap login/public-key installation
  must work before key authentication, so Quick Setup prepares only at final
  key verification. Standalone public-key installation opts in from its menu.
- T15 service actions inherit terminal handles with Start-Process, pass code as
  a Bash argument, keep stdin free, normalize LF, and collect status in the same
  SSH connection. All of that behavior is retained, including interactive sudo.
- Existing reusable functions handle SSH config/key CRUD and menu presentation.
  ssh -G supplies effective identity settings beyond the simple CRUD parser.
  Ordinary tests use isolated native recorder executables/mocks and Pester 3.
  Legacy recursive source loading/nested tests and deleted flat imports already
  prevent a green single-process whole-repository test run.

## Implementation and files

Created:

- `src/SSH/Agent/SSHAgent.ps1`: read-only detection, approved service lifecycle,
  effective target resolution, fingerprint identity operations and preparation.
- `src/SSH/Agent/Show-SSHAgentMenu.ps1`: seven agent actions with existing UI.
- `tests/SSH/Agent/SSHAgent.Tests.ps1`: lifecycle/identity/offer behavior.
- `tests/SSH/Agent/SSHAuthentication.Integration.Tests.ps1`: native argv, handles,
  output contracts, execution-path integration, menu and fallback checks.
- `docs/user/ssh-agent-management.md`, this report and `docs/ROADMAP.md`.

Modified source: `devops.ps1`; Connect-SSH; Install-SSHPublicKey;
Invoke-SSHCommand; Invoke-RemoteServiceAction; Get-RemoteSystemInfo;
Show-RemoteSystemInfo; Get-RemoteService; Get-RemoteServiceStatus;
Start-SSHQuickSetup. Modified tests: SSHQuickSetup.Tests.ps1. Documentation
updates include overview/indexes, menu guide, Quick Setup guides, architecture,
project structure, function reference, security, troubleshooting and testing.

## Central authentication design

`Initialize-SSHAuthentication -HostAlias <alias>` is the shared interactive
boundary. It resolves effective identities, skips custom agent overrides and
hosts without applicable keys, checks live accessibility, optionally offers
approved setup, compares live fingerprints, and offers loading one relevant
identity. It emits host messages only, returns no success-stream objects and
allows the original SSH operation to proceed after any preparation failure.

Connect-SSH, Invoke-SSHCommand, Install-SSHPublicKey and service actions expose
`-PrepareAuthentication`; remote collectors/presentation forward that opt-in.
Menus supply it. Existing programmatic calls remain free of new prompts, and
Invoke-SSHCommand skips preparation in BatchMode. Future features should use
the shared executor/switch or call the shared preparation function at their
interactive boundary. Load definitions through `. ./devops.ps1` first.

Session state stores only setup/identity offer decisions. Accessibility and
identity fingerprints are queried again, including after external unloading.
`-Explicit` bypasses offer suppression for management retries. No authentication
retry loop is introduced. Quick SSH Setup's existing user-driven step retry is
retained; its final verification uses BatchMode=no with explicit selected key,
IdentitiesOnly and public-key-only authentication, allowing agent-free passphrases.

Status distinguishes missing SSH/ssh-add/service, disabled/stopped/running
service, startup mode, accessible/empty/inaccessible agent and unsupported OS.
The service and communication fields remain independent. ssh-add -l uses SHA256
fingerprints; exit 1 is accepted as empty only with the no-identities diagnostic,
and exit 2 is unavailable. Native stderr cannot preempt exit-code handling on 5.1.

Quick Agent Setup shares Start-SSHAgentSetup with automatic preparation, then
resolves a host or accepts an explicit path, loads with consent and verifies
final status. Disabled service setup selects Manual startup only. UAC runs a
fixed encoded command for ssh-agent service control, never the CLI or key loading.
The command contains no private key paths, secrets or unrelated caller data.

## Security and limits

No passphrases are captured, cached or persisted by the application. ssh-add
inherits terminal handles with Start-Process even when its Boolean result is
captured. Only the selected identity is added/removed; there is no ssh-add -D,
directory-wide auto-load, shutdown cleanup, forwarding change, host trust bypass,
sudo policy change, automatic startup or application version change.

Loaded identities may persist beyond this session and can be used by authorized
local processes. Standard SSH fallback remains available. Agent use cannot remove
remote password, extra authentication, host verification or sudo requirements.
The [user guide](user/ssh-agent-management.md) documents persistence and recovery.

Windows OpenSSH is the supported lifecycle implementation. Installation/repair
of Windows capabilities, custom agents, Linux/macOS/WSL service management,
hardware-backed identity providers and arbitrary OpenSSH tokens are outside this
task. `%d`, `%h`, `%r`, `%n`, `%%`, home and relative paths are resolved; unknown
expansions and public-only IdentityFile entries fall back to SSH. Explicit
IdentityAgent/SSH_AUTH_SOCK overrides are preserved by skipping preparation.
Fingerprint verification requires a usable ssh-keygen and readable key metadata.
Tools from incompatible installations or localized no-identities diagnostics may
be reported unavailable; fallback is preserved. Remote password-only policy
cannot be inferred when local config still enables public-key authentication.

Existing T14 TimeoutSeconds and stderr limitations remain as documented. The
test process has redirected handles; native recorder tests verify inheritance
of those handles, not an actual terminal passphrase or sudo interaction.

## Automated verification

Each suite ran in a fresh Windows PowerShell process; no administrator rights,
real credentials, real agent mutation or server contact were required.

| Suite | Passed | Failed | Skipped |
| --- | --- | --- | --- |
| SSHAgent.Tests.ps1 | 47 | 0 | 0 |
| SSHAuthentication.Integration.Tests.ps1 | 18 | 0 | 0 |
| Menu.Tests.ps1 | 17 | 0 | 0 |
| SSHQuickSetup.Tests.ps1 | 32 | 0 | 0 |
| SSH/Config | 14 | 0 | 0 |
| SSH/Key/SSHKey.Tests.ps1 | 19 | 0 | 0 |
| InstallPublicKey.Tests.ps1 | 25 | 0 | 0 |
| RemoteServiceAction.Tests.ps1 | 11 | 0 | 0 |

183 isolated assertions pass, including T14 structured collector regression
fixtures and T15 native/Bash/service checks. This is not a green whole-repo run.
The full run reports 6 passed / 14 failed / 0 skipped after existing nested
discovery corrupts Pester state; the two new suites then fail discovery too.
An untouched HEAD archive reproduced 6 passed / 12 failed / 0 skipped with the
same root failures before those two suites existed. The full command exits 0
without EnableExit despite failed assertions; its exit code is not evidence of
success. No legacy test architecture was rewritten.

Exact suite commands executed:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Agent/SSHAgent.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Agent/SSHAuthentication.Integration.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/UI/Menu.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Setup/SSHQuickSetup.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Config -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Key/SSHKey.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/InstallPublicKey.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/RemoteServiceAction.Tests.ps1 -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
git diff --check
```

The final command was also run from an untouched temporary HEAD archive for
baseline comparison. PowerShell scripts were parsed with the Windows 5.1 AST
parser: all 41 scripts parse without errors. All 133 relative documentation file
links resolve; `git diff --check` passes. Source was reviewed for security
constraints and all native SSH paths.

A read-only smoke check with the actual installed Windows OpenSSH reported
State=Stopped, StartupType=Manual, ServiceStatus=Stopped, Accessible=False,
IdentityCount=0 and QueryExitCode=2, with all required tools/service present:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command ". ./devops.ps1; Get-SSHAgentStatus | Select-Object State,Supported,SSHAvailable,SSHAddAvailable,ServiceAvailable,StartupType,ServiceStatus,Accessible,IdentityCount,QueryExitCode | Format-List"
```

The initial direct dot-source was blocked by the host's unsigned-script execution
policy; the smoke check then used the same process-only policy option as the
test commands. No persistent policy or UAC setting was changed. This read-only
check does not verify service setup, actual identity loading or live acceptance.

## Manual acceptance checklist

All items below are **pending**, not verified. Use an authorized Windows console
and Ubuntu account with a custom passphrase-protected key. Do not stop services
or remove existing identities merely for testing without explicit authorization.

1. Begin with SSH Agent disabled in an authorized test environment; start the CLI.
2. Select an existing SSH-dependent feature and its configured host alias.
3. Verify the recommendation explains loaded identities and reduced passphrases.
4. Approve automatic setup; confirm only Manual startup is proposed.
5. Approve UAC if required; verify the whole CLI is not restarted as administrator.
6. Check status and verify agent communication works, not merely service Running.
7. Approve the selected host's custom identity, including a path containing spaces.
8. Enter the private key passphrase directly at OpenSSH's terminal prompt.
9. Execute Remote System Information and check structured/displayed values.
10. Execute Remote Service Management listing/status and authorized test actions.
11. Open and exit an interactive SSH connection.
12. Confirm passphrases are not repeatedly requested while that identity is usable.
13. Confirm interactive sudo still displays and accepts its separate password.
14. In a fresh CLI session/test environment, decline setup and complete normal SSH.
15. Repeat operations and confirm setup is not offered repeatedly in that session.
16. Retry explicitly through Quick SSH Agent Setup; test UAC cancellation/failure
    and native fallback, and identity-load decline followed by explicit retry.
17. Use config listing, local key actions and TCP testing; confirm no agent offers.
18. Compare existing SSH configuration and private keys; confirm no agent action
    changed them. New known-host acceptance remains the normal OpenSSH behavior.
19. Check multiple identities, missing files, IdentitiesOnly, password-only config,
    custom agent override and an already-loaded identity without extra prompts.
20. Only in an authorized disposable setup, unload a test identity externally;
    confirm revalidation/fallback and explicit re-add. Confirm unrelated identities
    remain loaded. Verify approved Stop warns about other applications.
21. Run Quick SSH Setup with an unloaded encrypted key: bootstrap without agent
    preparation, then accept or decline final preparation and verify native login.
22. Exit the CLI; confirm it does not stop the agent or remove loaded identities.

## Outstanding work and status

Implementation and isolated automated checks are complete. Real-device manual
acceptance remains outstanding. Existing full-suite discovery debt blocks a green
whole-repository run; it reproduces on untouched HEAD. No commit, merge or push
was created. T16 Remote Log Management remains next; T25 Automated Deployment
Workflow retains the user-facing name Quick Deploy. See [roadmap](ROADMAP.md).

Implementation references: [OpenSSH ssh-add](https://man.openbsd.org/ssh-add),
[OpenSSH client configuration](https://man.openbsd.org/ssh_config), and
[Microsoft Windows key management](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement).
