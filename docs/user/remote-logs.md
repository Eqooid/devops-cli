# Remote Log Management

From the main menu, choose **8. Remote Log Management**:

| Choice | Operation |
| --- | --- |
| 1 | Quick Error Log Scan |
| 2 | View System Logs |
| 3 | View Service Logs |
| 4 | View Boot Logs |
| 5 | View Kernel Logs |
| 6 | View Authentication Logs |
| 7 | View Recent Errors |
| 8 | Search Logs |
| 0 | Back |

Select a saved SSH profile for Quick Scan or an individual view. Quick Scan
inspects the last 24 hours. It reports critical (priority 0–2) and general
errors (0–3), currently failed systemd
services, service and kernel errors, SSH authentication failure messages, and
errors from the current boot. Failed services reflect current systemd state.
Historical errors and SSH authentication failure evidence warrant review.
One login attempt can produce several journal messages. Counts are per category
and can overlap. The scan also reports incomplete checks and recommends what to
inspect next.

Individual views default to 50 entries from the last 24 hours. Boot defaults to
the entire current boot. Press Enter to accept offered defaults. Time options
include 1h, 6h, 24h, 7d, CurrentBoot, and Custom. Relative ranges use the server's
clock. Enter both custom endpoints in UTC, for example
`2026-11-27T00:00:00Z` and `2026-11-28T00:00:00Z`. Displayed timestamps are UTC.

Enter a service name such as `ssh` or `worker@blue.service`. A unit can exist
and have no matching journal entries. Previous boot needs retained journal
history. Authentication combines SSH journal selectors, auth/authpriv syslog
facilities recorded in the journal, and sudo records. SSH failure flags
recognize common OpenSSH messages. Investigate their context before drawing
conclusions about the cause.

Recent Errors defaults to Error. Selecting Warning also includes Error,
Critical, Alert, and Emergency. Kernel logs can use the same priority range.
Search matches message text literally, case-insensitively, in up to the newest
500 candidate entries in the selected range. Spaces, quotes and shell
metacharacters are accepted. The display limit can be set to 1–500. A byte cap
also applies. The result shows coverage and flags bounded counts or clipped
output. Journal rotation and retention determine which records are available.

The menu uses the existing [SSH agent preparation](ssh-agent-management.md).
Agent setup remains optional. Log inspection starts with the connected user's
permissions. If the journal is restricted, the menu offers a separate sudo
retry for read-only journal commands. Approve only if you want to retry. Enter
the password at the native Ubuntu sudo prompt if requested. The retry reuses
the alias and its SSH settings. If authorization fails or you decline, use the
results available to the original account.

- **RESTRICTED** or **PARTIAL** means coverage is missing. Sudo may help when
  the result identifies a permission restriction and your account is authorized.
- **UNAVAILABLE** can indicate missing history, journalctl, or an unsupported
  option. Try the current boot or a narrower time range.
- **FAIL** on Failed Services can mean systemd confirmed a currently failed
  unit. On a query, it indicates an execution or data error.
- Zero matches apply to the inspected, available scope. SSH failures can be
  investigated with the existing connection tools and host-key verification.

See the [manual checklist](../T16-REMOTE-LOG-MANAGEMENT.md#manual-acceptance).
