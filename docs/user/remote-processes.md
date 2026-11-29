# Remote Process Management (T17)

Run `.\devops.ps1`, choose **9 - Process Management**, then choose an action and
select a saved SSH profile. The selected host alias appears with every result.
The menu uses the existing arrows/Enter and numeric shortcuts; **0/Esc** goes
back. Empty PID/search input or backing out of profile selection cancels the
action. If no profiles exist, create one under SSH Configuration first.

| Choice | Action |
| --- | --- |
| 1 | Quick Process Check: total retrieved process count, top five by CPU and top five by memory |
| 2 | List Processes: PID, owner, CPU %, memory %, state and process name |
| 3 | Search Processes: case-insensitive literal match on process name |
| 4 | Inspect Process: one positive PID, parent PID, owner, state, CPU/memory, start and elapsed time, name |
| 5 | Stop Process: inspect, confirm, recheck identity, send SIGTERM to one PID, verify for up to three seconds |
| 0 | Back |

CPU and memory values come from `ps`; CPU is its reported lifetime average, not
an instantaneous sample. Each action is a snapshot and processes may change
between actions. List/search display at most 50 rows and report omitted rows.
Quick Check counts all retrieved rows and shows two independently sorted lists.
Start time is the host's local `ps` time. Names are shown without command-line
arguments, which may contain secrets. Search punctuation, quotes, shell syntax
and regex characters are treated as ordinary text and never sent to a shell.

The Ubuntu target requires Bash, coreutils `timeout`/`base64`, Python 3.6+ and
procps `ps`, with a mounted Linux `/proc`. Safe Stop additionally requires
Python 3.9+ pidfd APIs and Linux 5.3+ with pidfd support permitted by the host.
Missing support cancels Stop; there is no less-safe fallback. No packages are
installed automatically. The local CLI remains Windows PowerShell 5.1 compatible.

All operations use the saved OpenSSH profile, strict host-key verification,
custom identity settings and shared optional authentication preparation.
OpenSSH can prompt directly for a passphrase without ssh-agent. Programmatic
`Invoke-RemoteProcess` defaults to batch mode; the menu opts into interactive
authentication. No sudo or automatic privilege escalation is used. Your SSH
account must have permission to inspect `/proc` and signal the process.
Restricted `/proc` access and Linux permissions may prevent inspection or stop.

Stop accepts only a single positive integer PID other than 1. It shows host,
PID, owner, name and start time before asking for **yes**; Enter, `y`, or any
other response cancels. It records the Linux boot ID and `/proc/PID/stat` start
ticks, opens a kernel pidfd after confirmation, then rechecks that identity in
the same remote operation before sending SIGTERM through the pidfd. A reused
PID cannot redirect the signal to another process. Disappearance, identity
change, unreadable identity or missing pidfd support prevents signaling.

After successful signal delivery, a three-second pidfd poll reports verified
original-process exit or still running. Verification or connection failure is
reported as unknown, never as exit. No stronger signal or repeated signal is
sent. If the connection fails after confirmation, inspect again before retrying:
the signal may already have been delivered. Each remote worker is bounded by a
15-second timeout; SSH retains the existing connection and keepalive behavior.

## Ubuntu acceptance checklist

Use the normal menu with `ubuntu-dev` when the VM is available:

1. Run Quick Check and compare the count and top lists with `ps`.
2. List processes; confirm fields, host label and any omitted-row notice.
3. Search a known name, mixed case, literal punctuation, and a missing name.
4. Inspect a known PID and a nonexistent PID. Reject invalid input before SSH.
5. Start only a disposable process, for example `sleep 120`, in a separate SSH
   session and record its PID with `echo $!` after starting it in the background.
   Inspect it, cancel Stop once, confirm it remains, then explicitly approve
   Stop and verify its exit. Never use an existing application as a test target.
6. Confirm Back, empty inputs, and returning after errors; exercise a custom
   identity/passphrase path without requiring ssh-agent.

The project owner confirmed all T17 Ubuntu manual checks passed on 2026-11-29.
