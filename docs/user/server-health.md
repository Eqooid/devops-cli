# Server Health (T18)

Run `.\devops.ps1` and choose **10 — Server Health** with the arrows and Enter.
From the first main menu entry, Up wraps directly to item 10.

| Choice | Check |
| --- | --- |
| 1 | Quick Health Check |
| 2 | CPU & Load |
| 3 | Memory & Swap |
| 4 | Storage & Inodes |
| 0 | Back |

Choose a saved SSH profile. Quick selects it once, opens one SSH connection,
and shows identity, uptime, and all three measurement sections. The individual
views use the same definitions. Esc or 0 cancels profile selection. An empty
profile list shows a warning before the menu resumes. Results display the
selected alias, and any valid sections stay visible when another read fails.

## What the numbers mean

- **CPU & Load.** Logical CPU count comes from `nproc` and can reflect the CPUs
  available to the SSH process. CPU utilization is aggregate busy time from two
  `/proc/stat` reads, separated by about one second. The calculation excludes
  idle and I/O wait and avoids counting guest time twice. The display shows the
  measured interval. A decreasing counter, zero total delta, or interval outside
  0.9–3 seconds makes utilization unavailable. The separate 1-, 5-, and 15-minute
  load averages come from `/proc/loadavg`. Use Process Management to investigate
  individual processes. [Process guide](remote-processes.md) ·
  [Linux kernel /proc documentation](https://docs.kernel.org/filesystems/proc.html)
- **Memory & Swap.** RAM total and available come from `MemTotal` and
  `MemAvailable`. Swap used is `SwapTotal - SwapFree`. **No swap configured**
  requires valid zero values for both inputs. Missing or inconsistent data is
  reported as unavailable. The console displays GiB, and the API returns bytes.
- **Storage & Inodes.** The check always attempts `/` and includes visible
  mounts whose reported source starts with `/dev/`. Mounts under other sources,
  including network filesystems and most pseudo-filesystems, are outside this
  scope unless they provide `/`. The result preserves the mount path, mount ID,
  filesystem root, type, source, and major/minor device number when readable.
  Used space is total minus free blocks, and available space is what the
  filesystem reports for an unprivileged caller. Usage rounds up
  `100 × used / (used + available)`, so reserved blocks can make total differ
  from used plus available. Inode reporting distinguishes supported,
  unsupported, and failed reads.
  [GNU coreutils on reserved blocks](https://www.gnu.org/software/coreutils/faq/coreutils-faq.html)

## Requirements and limits

The remote worker needs Ubuntu's Bash, GNU `timeout` and `base64`, Python 3.6
or newer, and readable `/proc` and mount information. It runs as the SSH user
and has a 20-second remote deadline. SSH uses the existing profile, verifies
the host key, and can prompt for authentication in the menu. Optional SSH
Agent preparation follows the standard CLI flow. Restricted or missing reads
appear in the affected section's status.

CPU, memory, and mount visibility depend on the remote process's Linux
environment. Mount IDs describe the current mount namespace at collection time.

The checks run on demand and report measurements. Deployment thresholds and
the selection of a deployment destination belong to future preflight logic.
A destination on an excluded mount requires its own measurement.

## Reuse an already-selected profile

```powershell
. .\devops.ps1
$health = Get-RemoteServerHealth -HostAlias $profile.Alias -Check Quick
$storage = $health.Sections | Where-Object Check -eq Storage
$storage.Measurements.Filesystems
```

The command defaults to batch authentication and does not open the picker or
render a table. Available checks are `Quick` (default), `CPU`, `Memory`, and
`Storage`. Each result includes `HostAlias`, `Check`, `Status`, `Success`,
`Sections`, and a `Message` for transport errors. Each section has `Check`,
`Status`, `Measurements`, and `Issues`. Status is `OK`, `Partial`, or `Unavailable`.
`Success` indicates complete measurements. `Partial` preserves available data.
Fields ending in `Bytes`, `Percent`, or `Seconds` use those units, and inode
fields are counts. Missing measurements are omitted. Filesystem `InodeStatus`
is `OK`, `Unsupported`, or `Unavailable`.
