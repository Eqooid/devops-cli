# Deployment readiness

Open **16 → Deployment Management** in the main menu.

1. **Quick Pre-Deployment Check** selects one saved Ubuntu SSH profile, validates
   the plan locally, and collects evidence as the selected SSH user.
2. **Validate Deployment Configuration** collects and validates the same plan
   locally. A valid configuration still needs a server readiness check.
3. **[Quick Deploy](quick-deploy.md)** deploys and verifies a single HTTP service.
4. **Manage Deployment Profiles** lists, views, edits, and deletes local
   [Quick Deploy profiles](quick-deploy.md#save-and-reuse-deployment-profiles).

**0 / Esc** returns to the previous menu. Backing out of SSH profile selection
   or having no saved profiles ends the check before any SSH command.

## Plan inputs

| Field | Supported input |
| --- | --- |
| `Mode` | `Artifact` or `Docker`. |
| `Deployment` | `First` or `Update`. First asserts there is no prior state outside the target that needs preserving. The check verifies that the target is absent or empty, including hidden entries. |
| `TargetDirectory`, `AllowCreateTarget` | Canonical absolute Ubuntu path other than `/` and an explicit Boolean. Updates require an existing directory. For a first deployment that permits creation, the check uses the nearest existing parent. Symlink components are rejected. |
| `ArtifactPath`, `Runtime` | Artifact mode requires a readable local Windows file supported by File Transfer. Supply an external executable name on the SSH user's PATH, or explicitly set `Runtime = $null` if none applies. |
| `ImageReference`, `RequireCompose` | Docker mode requires a repository reference with an optional tag or SHA-256 digest, and an explicit Compose Boolean. Use a reference without registry credentials. |
| `RequiredPorts` | TCP ports that must be free across the server's IPv4 and IPv6 listeners. |
| `ApplicationPorts` | Update-only TCP ports expected to be held by the existing application. Omit or use an empty array if none apply. A port cannot also be listed in `RequiredPorts`. |
| `RequiredEndpoints` | TCP endpoints reachable from the server, as `host:port`, `IPv4:port`, or `[IPv6]:port`. |
| `EnvironmentFiles` | Absolute Ubuntu paths to required readable regular files. The check reads file metadata only. |
| `BackupFiles` | Updates require one or more explicit canonical absolute Ubuntu file paths. The backup store is T23b's host-local store under the deploy user's home. |
| `RequiredSecurityChecks` | Optional list of mandatory T20 findings. Accepted names are `Firewall`, `SSHConfiguration`, `SSHAuthentication`, `Listeners`, `Identity`, and `DeploymentDirectory`. |
| `MinimumFreeBytes`, `MinimumFreeInodes` | Optional positive integers. Defaults are one free byte and one free inode. Artifact deployments always require at least the file size in free bytes. Include staged copy, extraction, and application overhead in the plan when applicable. |

Supply explicit arrays for `RequiredPorts`, `RequiredEndpoints`, and
`EnvironmentFiles`. Use `@()` for a known empty list. Each list accepts up to
20 entries, subject to the SSH command size limit for combined paths. The
menu accepts one entry per line. Keep environment values and other secrets
out of plan fields.

## How to read the gate

- **READY** means all required checks passed and there are no advisory findings to review.
- **READY WITH WARNINGS** means all required checks passed and some advisory findings need review.
- **BLOCKED** means configuration is invalid or a required finding failed or is unverified.

The default gate requires valid local inputs, verified SSH execution and
Ubuntu identity, usable destination permissions, and enough bytes and inodes
on the destination filesystem. Existing directories require T20's individual
`DeploymentDirectory` permission finding to pass. A permitted missing target
requires effective write and traversal access to its nearest existing parent.
The gate also requires first-deployment state or
update backup readiness, as applicable. The plan makes its environment files,
TCP requirements, runtime, and selected security findings mandatory. Docker
plans require the CLI and ordinary SSH-user access to the local
`/var/run/docker.sock` daemon. Compose is checked only when required. A mandatory
security finding must individually report `PASS`.

The report also shows T18 health summaries, T20 audit findings, and maintenance
observations. The checkout has no T21 collector. The report reads the Ubuntu
reboot marker and local APT metadata, and uses T16 to summarize visible and
retained system journal errors from the last 24 hours without displaying log
messages. Pending package updates, a reboot marker, recent errors, and an APT
successful-update stamp older than 48 hours are advisory. Missing or restricted
advisory evidence produces a warning. The APT candidate count depends on the
installed indexes and the check never refreshes them.

T20's broad listener inventory is unavailable in this checkout. It contributes
a warning by default and blocks a plan that makes it mandatory. The separate
T19 single-port checks still run. A listener on a port that must be free is a
conflict. T19 cannot verify whether a listener belongs to the application being
updated, so an expected application listener remains unverified and blocks
that requirement. TCP endpoint checks establish a connection from the Ubuntu
host and cover neither application-level health nor inbound reachability.

Docker image inspection checks the local engine cache without pulling. Registry
availability and pull authorization are outside the check. Missing or inaccessible
local cache evidence is advisory. Runtime checks establish executable presence
and access from the SSH account's PATH. Directory and filesystem checks are
point-in-time observations. They cannot establish quota, future writes, or the
capacity of separate Docker storage. Backup Plan checks explicit sources and
store permissions, available bytes against selected file sizes, and a minimum
inode count. Archive overhead and creation and integrity verification remain for
Quick Deploy.

T24 performs diagnostic reads, including T16's temporary journal-inspection
scratch data. Deployment, package changes, uploads, pulls, and backup creation
belong to workflows invoked separately.

See the [PowerShell entry points and T25 handoff](../T24-DEPLOYMENT-READINESS.md).
