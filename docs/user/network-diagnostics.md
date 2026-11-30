# Network Diagnostics (T19)

Run `.\devops.ps1` and choose **11 — Network Diagnostics** with arrows and
Enter. From the first main-menu entry, Up wraps to item 11. Choose an action
and a saved SSH profile. Esc or 0 cancels the picker. An empty profile list
returns without an SSH command.

| Choice | Action |
| --- | --- |
| 1 | Quick Network Check |
| 2 | Interfaces & Routes |
| 3 | DNS Lookup |
| 4 | Check TCP Connectivity |
| 5 | Check Listening Ports |
| 0 | Back |

The results identify the selected alias. The Ubuntu host runs the checks
within its current network namespace. The SSH Connection menu's reachability
test probes Ubuntu from the Windows client.

## What the checks report

- **Quick Network Check** reports interfaces flagged up, their addresses, and
  any default routes. Press Enter at the destination prompt to skip DNS and TCP.
  A hostname alone enables hostname resolution. A hostname and port enable
  resolution and TCP. An IP literal and port enable TCP and mark DNS
  `NotApplicable`. Enter `/cancel` at either prompt to go back. Quick reuses
  one SSH command and keeps completed sections when another fails.
- **Interfaces & Routes** shows the interface link state the kernel reports,
  assigned IPv4 and IPv6 addresses, and available prefixes. The route snapshot
  includes both families, all reported tables, multiple default routes, and
  available gateways, interfaces, metrics, and next hops. A successful family
  query with no default route displays that observation explicitly.
- **DNS Lookup** uses Ubuntu's system hostname resolver through
  `getaddrinfo`. Successful addresses can come from sources such as
  `/etc/hosts` or DNS. The check accepts single-label or qualified hostnames,
  including a trailing dot. It distinguishes zero usable addresses, system
  resolution errors, timeouts, and an unavailable resolver.
  [Python socket reference](https://docs.python.org/3.12/library/socket.html)
- **Check TCP Connectivity** tests one address and port. A hostname uses
  the first usable address in the resolver's order. Supply an unbracketed IP
  literal to choose the address directly. Scoped IPv6 literals are outside
  the input format. Ports must be whole numbers from 1 to 65535. The
  result reports the attempted address, including on failure when known.
  A connection establishes TCP reachability for that address and port.
  Application authentication, TLS verification, and application health
  require their own checks.
- **Check Listening Ports** reads local IPv4 and IPv6 TCP listeners for
  the supplied port and classifies binds as loopback, wildcard, or specific
  address. A verified empty match displays **No matching TCP listener observed**.
  A failed family query is reported as incomplete. Process details are omitted
  so privileges for process inspection do not affect listener detection.
  Listener evidence applies to the snapshot. A later bind may still fail,
  and external reachability requires a separate check.

The worker uses Bash, GNU `timeout` and `base64`, Python 3.6 or newer, and
Ubuntu's `ip` and `ss` from iproute2 for snapshots. It runs as the SSH user.
Each snapshot query has a three-second timeout. Resolution and the single TCP
connection each have a four-second timeout, with a 25-second remote deadline.
The menu uses the existing OpenSSH profile, strict host-key verification,
and optional interactive authentication preparation.

## Reuse an already-selected target

```powershell
. .\devops.ps1
$network = Get-RemoteNetworkDiagnostics -HostAlias $profile.Alias -Check Quick -Destination 'localhost'
$listeners = Get-RemoteNetworkDiagnostics -HostAlias $profile.Alias -Check Listeners -Port 22
$listeners.Sections[0].Observations
```

Available checks are `Quick`, `Interfaces`, `DNS`, `TCP`, and `Listeners`.
Direct calls use batch SSH by default and take all inputs as parameters.
Results include `HostAlias`, `Check`, `Destination`, `Port`, `Status`,
`TransportStatus`, `Success`, `Reason`, and `Sections`. Each section has
its own identifier, status, endpoint inputs where applicable, reason, and
observations. Snapshots include the status and rows for each read.

Quick uses `Findings` when a completed diagnostic reports a negative
observation, such as connection refusal. `Partial` retains completed data
alongside a collection failure. `Skipped` and `NotApplicable` do not
count as failures. `NoMatch` is an observation attached to the listener
snapshot. `Success` is true when the result and transport both have status
`OK`. Use the section status and observations to interpret negative results.
T24 can evaluate these results against application requirements.
