# Server Security Audit (T20)

Run `.\devops.ps1` and choose **11 — Server Security Audit** with the
arrows and Enter on the T20 branch. Up from the first main-menu item wraps
to the audit.

| Choice | Action |
| --- | --- |
| 1 | Security Check All |
| 2 | Check Firewall Rules |
| 3 | Check SSH Security |
| 4 | Review Listening Services |
| 5 | Check Deployment Permissions |
| 0 | Back |

Pick a saved SSH profile with Up/Down and Enter or its displayed numeric
shortcut. Esc or 0 cancels selection. An empty list returns to the audit menu.
Security Check All picks the profile once and reports its alias above the
findings. The combined and permissions actions accept an optional literal
remote deployment path. Press Enter to skip the directory check and still
collect the SSH user's identity and group membership. Enter paths with spaces
directly. Relative paths start from the remote session's working directory.

- **Firewall** reads `ufw status verbose` for UFW state, inbound default
  policy and the displayed inbound rules. Access restrictions, missing UFW,
  and inactive UFW have separate findings. Other host filtering and upstream
  controls are outside this evidence. [Ubuntu firewall documentation](https://documentation.ubuntu.com/security/security-features/network/firewall/)
- **SSH** reads the default on-disk configuration with `sshd -G` or
  `sshd -T`, and applies `Match` for the SSH user and root where the
  required connection attributes are available. The report labels global-only
  results and gives the setting values it could verify. Startup overrides,
  reload state and routing-domain details remain outside the evaluated scope.
  A separate T16 journal finding counts SSH failure messages in the visible,
  retained part of the last 24 hours. It reports query restrictions and a
  bounded sample of up to 500 records when applicable. The audit shows counts
  and coverage. Use Remote Log Management for event details.
  [OpenSSH daemon manual](https://man.openbsd.org/sshd.8) · [OpenSSH configuration manual](https://man.openbsd.org/sshd_config.5)
- **Listening services** reports `UNAVAILABLE` on this branch. T19 is
  absent here, and its implementation on `main` supports a specified TCP
  port across IPv4 and IPv6. A complete inventory needs a port-independent
  mode in that collector. The action performs no scan.
- **Deployment permissions** reads effective identity and groups, then
  follows the supplied path to read its type, owner, group and mode where
  available. It checks directory search and write access as the SSH user
  with filesystem access queries. Missing paths, inaccessible metadata,
  denied access, and indeterminate errors get separate findings. These are
  point-in-time observations. Group membership is separate from authorization,
  and T24 will decide whether a plan requires an existing writable directory.

The audit uses the saved OpenSSH profile with strict host-key verification,
and the standard CLI authentication and optional agent flow. The server
payload uses Bash, GNU `timeout` and `base64`, and Python 3.6 or newer on
Ubuntu. The initial audit uses the SSH user's permissions. After displaying
the results, the menu offers one sudo retry for eligible UFW, SSH configuration,
and journal reads. Enter **y** to approve. Ubuntu prompts for the sudo password
in the terminal when needed, with input hidden. Press Enter at the approval
prompt to keep the first results and continue. The retry shows updated findings
below the first report.

Identity and directory access checks always use the selected SSH account.
T16's journal collector uses temporary scratch files for bounded collection.
Directory access checks use metadata and access queries only.

## Use from PowerShell or preflight

```powershell
. .\devops.ps1
$audit = Get-RemoteServerSecurity -HostAlias $profile.Alias -DeploymentDirectory '/srv/deploy path'
$audit.Checks | Select-Object Check, HostAlias, Status, Skipped, Reason, Observations
```

The default `-Check All` uses batch SSH. Other values are `Firewall`,
`SSH`, `Listeners`, and `Permissions`. The result has an overall
`Status`, a `Summary` of outcome counts, `Checks`, and an `Error` for
transport or incomplete response errors. The stable finding identifiers are
`Firewall`, `SSHConfiguration`, `SSHAuthentication`, `Listeners`,
`Identity`, and `DeploymentDirectory`.

| Status | Meaning |
| --- | --- |
| `PASS` | The finding's stated criterion was verified and met. |
| `WARN` | The observation warrants review. |
| `FAIL` | The finding's stated criterion was verified and unmet. |
| `RESTRICTED` | Permissions prevented verification. |
| `PARTIAL` | Some evidence was collected and some remains unverified. |
| `UNAVAILABLE` | The check could not run or return usable evidence. |
| `NOT APPLICABLE` | The check does not apply to the context, or an optional input was omitted and `Skipped` is true. |

The summary counts skipped rows separately. Check individual statuses and
observations when applying preflight requirements. For example, an absent
directory may be expected in a plan that creates it later.
`CanRetryWithSudo` identifies reads eligible for the interactive retry.
The menu passes the approved check identifiers through `-PrivilegedChecks`
on that retry.
