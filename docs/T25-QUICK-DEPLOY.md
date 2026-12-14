# T25 Quick Deploy with Docker Compose

See the [Quick Deploy user guide](user/quick-deploy.md) for menu navigation,
supported Compose syntax, inputs, and HTTP verification.

## Single-service integration

`Invoke-QuickDeploy` accepts an already-selected SSH alias, a plan, and a
`ConfirmDeployment` script block that must explicitly return Boolean `$true`.
It returns one structured report. `PresentPreflight` can display the T24
findings before confirmation. Authentication uses `Invoke-SSHCommand` with
strict host-key checking, the saved profile, and the existing interactive or
batch path. The worker uses Python 3, already required by T22 and T23 on Ubuntu,
and the existing Linux and Docker tools.

The steps in this section describe the original single-service, mount-free
path. Single services with storage use the project verifier described below.

```powershell
. ./devops.ps1
$plan = @{
    ComposeFile = './compose.yaml'
    TargetDirectory = '/srv/quick-deploy-demo'
    Project = 'quick-deploy-demo'
    Service = 'web'
    Image = 'example/demo:v1'
    HealthPath = '/health'
    VersionPath = '/version'
    ExpectedVersion = 'v1'
}
$report = Invoke-QuickDeploy -HostAlias $selectedProfile.Alias -Plan $plan `
    -InteractiveAuthentication -PresentPreflight ${function:Show-DeploymentPreflight} `
    -ConfirmDeployment {
        param($preview)
        $preview | Format-List | Out-Host
        (Read-Host 'Approve the displayed deployment? [y/n]') -eq 'y'
    }
```

- The initial read resolves the effective Compose model from stdin and inspects
  the destination and Docker project without staging the file. An absent or
  empty destination and absence of related Docker resources establish a first
  deploy. An update requires `compose.yaml`, one running container, matching
  project and service labels, matching working directory and config file
  labels, matching service configuration hash, and the existing Docker port
  binding. Ambiguous or unsupported existing state blocks the run.
- T24 takes the observed deployment type, local image reference, required space
  and inodes, and applicable backup path or free-port requirement. T24 reuses
  T23 in local-daemon mode. Quick Deploy adds a mandatory local image ID and
  refuses images declaring volumes. For updates, T24's expected-listener check
  cannot attribute a listener to the old service. Quick Deploy verifies the
  current Docker binding directly and preserves the IPv4 address when reusing
  the port. A changed port must pass T24's free-port
  check. If SSH, Docker, or destination evidence prevents discovery,
  the action reports the inspection failure before a T24 plan can be derived.
- After confirmation, Quick Deploy compares the prior state, effective model,
  and image ID with the approved observations. For updates it runs T23b
  `Create` and an independent `Verify`, then checks the archived bytes against
  the old file's approved SHA-256. T22 uploads with `FailIfExists` to a private
  staging directory. Stage validation rechecks the source and rendered model
  with the same Compose tooling and rechecks any port that must be free.
- Publication uses an exclusive hard link for a first deployment and an atomic
  same-filesystem replacement for an update. Linux locks serialize cooperating
  Quick Deploy participants by both destination directory and project during
  apply and verification. The project and previous snapshot are rechecked
  before publication. The selected deploy account and pinned local Docker
  socket run `docker compose up --detach --no-deps --no-build --pull never`
  for the approved service. [Docker Compose up reference](https://github.com/docker/compose/blob/main/docs/reference/compose_up.md)
- Verification checks the active file, running project and service, image ID,
  and bounded HTTP probes. The container ID and start time must stay stable
  through verification. On ambiguous mutation results a read-only inspection
  records available evidence before the report ends. External changes by the
  deploy account or daemon administrators can invalidate a snapshot, and
  publication and Docker convergence are separate operations. The deployment
  resolves a mutable tag again just before publication and verifies the actual
  container image ID afterward. A repository digest keeps the reference stable.

## Verification

See [the exact fixture and regression commands](developer/testing.md#t25-quick-deploy).
The owner reported that v1 deployed to `ubuntu-dev` in sudo mode and Ubuntu
prompted several times. A Windows menu run with the v2 plan displayed one Ubuntu
password prompt in the original terminal. That run cancelled at the prompt,
before authentication or deployment confirmation. The demo's `/health` passed
afterward and `/version` still returned `v1`.

### T25d bind mounts and named volumes

The selected Compose file's parent is the Windows project directory. The local
reader resolves the effective model with path resolution disabled, validates
the mount declarations, and writes project-relative bind sources into the
self-contained runtime document. The Ubuntu worker uses the approved target
as its Compose project directory for inspection, staging validation and apply.
The published runtime document sets `bind.create_host_path: false`, including
for short-syntax mounts.

The preview shows what each service mounts and which remote paths will be
created, reused or replaced. Quick Deploy checks the reviewed local tree again
after confirmation and before apply. It uploads the reviewed files and
directory entries via T22 to private staging and independently checks the
Ubuntu copy. Promotion runs under the deployment lock after checking the
previous state and backup. A replaced bind source requires a new container
for each consumer. Unchanged services keep their containers.

Image-only projects can also deploy when the requested registry image is
missing on Ubuntu. The confirmation shows the planned pull. After approval,
the worker pulls on the verified daemon, inspects the registry digest and
matches it to the requested reference before any backup or apply.

For a storage update, T23b creates and independently verifies a regular-file
archive of the previous active Ubuntu `compose.yaml`. A supplemental
`binds/` tree under the same backup ID contains each active bind file or
directory being replaced. It includes empty directories. The worker reads
it back and compares it against the reviewed previous tree before deployment
staging and again before promotion. The backup path is separate from the
active deployment and its staging. Backup Management's Verify and Test
Restore cover the T23b archive. The Quick Deploy worker verifies `binds/`.

For named volumes, first deploy checks that the planned Docker names are
unused. Updates check the previous project's volume names, local driver,
Compose ownership labels, creation time, mountpoint and container attachments.
Volume declarations and their service attachment mapping stay stable across
releases. The worker checks the same identity and actual container mount
destinations after apply. Deployment, failure handling and staging cleanup do
not remove volumes. The archive does not include named-volume contents.

When updating a project with named volumes, the worker sets `volume.nocopy: true`
on reused mounts in the Compose document it validates for approval and passes
to Compose. Docker then leaves an existing empty volume empty even if the new
image has files at its mount destination. First deployments retain Docker's
default behavior.

Quick Deploy creates `.devops-quick-storage-pending` before active changes.
Verified deployment or verified rollback clears it. An interrupted operation
retains the backup and journal. Quick Deploy checks remote completion and
the live project before allowing a new deployment or selectable rollback.
See [rollback eligibility and recovery](user/quick-deploy.md#roll-back-to-a-selected-release).

#### Disposable Docker acceptance

Run the [T25d worker acceptance fixture](developer/testing.md#t25d-compose-storage)
on a local Ubuntu daemon. It mounts the Node fixture's `server.js` and a directory
with spaces in its name, updates both, and checks the HTTP response, read-only
mounts, unchanged peer and previous bytes in the verified backup. A second
project writes a value to one named volume and leaves another empty. It updates
the consuming image, checks that the new container can still read the value
from the same Docker volume, and verifies that the second volume stays empty
even though the new image contains a file at its mount destination. The fixture
also repeats the bind release with unchanged content.

**Verification status, 2026-12-07.** Both projects passed on a disposable
Ubuntu 24.04 WSL daemon with Docker 27.5.1 and Compose v2.31.0. The Node service
served `v1`, then `v2-new` from the updated file and directory mount. Both mounts
rejected writes, the peer container kept its ID, and the repeated release kept
both container IDs. The verified backup held the previous Compose bytes and
bind inputs, including an empty directory. The storage fixture kept the same
volume identity and read the persisted test value after replacing the app
container. This ran the Ubuntu worker and T23b against real Docker. A separate
check promoted a Windows-generated archive in Ubuntu and verified file,
directory and deployment paths containing spaces. This run covered the worker
and archive transfer. See [release verification](developer/testing.md#v100-release-verification)
for later menu runs and remaining acceptance gaps.

**Empty-volume follow-up, 2026-12-08.** The disposable Ubuntu Docker fixture
confirmed the v2 image contained the seed file, the app container was replaced,
and the same named volume stayed empty. Docker inspection showed `NoCopy: true`
on both reused mounts. The populated volume retained its value, the peer kept
its container ID, and the verified backup matched the previous Compose file.

### Mount-free fixture for T25c acceptance

The [fixture](../tests/fixtures/t25c) packages `server.js` in each image.
The service name is built into the image so web and API have distinct image
configurations even at v1. Both files use the same loopback bindings and default network. Release
two changes the API tag and its build-time release value. The runtime web
configuration is identical.

1. On a disposable Ubuntu Docker target with ports 18080 and 18081 available,
   use **Enter Deployment Details** and select `compose-v1.yaml` from the fixture.
   Choose a dedicated directory and stable project name. For each service enter
   `/health` and `/version`. Expect `web-v1` and `api-v1`.
2. Approve once and record each reported container ID, image ID and HTTP result.
   Save the verified profile. Choose **Use Saved Profile**, select
   `compose-v2.yaml` and change the API version expectation to `api-v2`.
3. Check that the plan says Update, with web unchanged and API changing.
   Record the SHA-256 of the active remote Compose file. After confirmation,
   compare that digest to the archived Compose file at the reported backup
   location. Verify web retained both IDs and its v1 response while API now
   serves v2 from the approved image.
4. In an isolated v1 run, fail required backup creation or verification and
   confirm the active digest and both original containers and responses persist.

**Verification status, 2026-12-07.** Native Compose resolved both fixture
releases. The web service hash matched across releases and the API hash
changed. Windows menu fixtures exercised both entry points, one confirmation,
the saved project identity and the required update backup. Ubuntu worker
fixtures checked the previous archive bytes, blocked replacement on mismatch
or image drift, and rejected replacement of an unchanged container.

This run used fixtures because neither local environment had a usable Docker
daemon. The owner later confirmed deployment verification in the
[T25c implementation record](https://github.com/Eqooid/devops-cli/commit/3d714dd).
The [T26 live run](developer/testing.md#t26-post-deployment-verification-and-recovery)
records the container and image IDs, HTTP results, and backup from a
two-service deployment followed by an unhealthy update and automatic rollback.

## Interactive Docker sudo retry

The original `Inspect` mapped failing `docker info` commands to
`DockerStateUnavailable`. The T23 diagnostic now runs first and confirms an
ordinary permission denial against the actual Unix socket before enabling a retry.
Quick Deploy requires the interactive menu's explicit consent, the original
SSH UID, and the original socket fingerprint. Normal programmatic calls return
the blocker and the availability of the interactive retry.

The repeated prompts came from separate SSH PTYs. Sudo inspection, the T24 Docker
collector, the post-confirmation recheck, staging preparation, apply, and
verification each opened their own terminal. Recovery observation could open
another. Ubuntu sudo can key its timestamp to the terminal or parent process.

| Stage | Privileged Docker commands |
| --- | --- |
| Initial inspection and post-confirmation recheck | `compose version`, `info`, `compose config --format json`, `compose config --hash`, `container ls`, `container inspect`, `volume ls`, `network ls`, `network inspect`, `image inspect` |
| T24 preflight | `info`, `--version`, `compose version`, `version`, `image inspect` |
| Prepare staging | `info`, `container ls`, `container inspect`, `volume ls`, `network ls`, `network inspect`, `compose config --format json`, `compose config --hash` |
| Apply | The same state checks as staging preparation, staged `compose config` and `image inspect`, `container ls` and `container inspect` for a new port, then `compose up` |
| Verification and recovery observation | `info`, `container ls`, `container inspect` |

The first session-reuse implementation used PowerShell's `Start-Process` to
open a separate Windows console for OpenSSH. It now uses the attached process
launcher shared with the existing SSH sudo flow. The first privileged Compose
version check uses Ubuntu's normal sudo prompt in the menu's terminal.
The same Ubuntu worker launches all subsequent sudo Docker commands with
`sudo -n`, so a valid timestamp carries across the deployment confirmation.
OpenSSH also reads the confirmation from the remote TTY after the menu displays
the preview. Quick Deploy uses batch authentication for the other SSH channels
while OpenSSH owns the terminal input.
The run stops with a stage-specific reason if the session is lost or sudo
requires fresh authentication. The ordinary SSH channels relay requests and
candidate Compose bytes in memory between processes owned by the same deploy
account. T24's Docker CLI, Compose, daemon, and image cache checks use that
session. The v2 image lookup distinguishes an explicit image-cache miss from
sudo authentication and Docker execution failures. T24 verifies the inspected
daemon ID and each privileged command checks the approved Unix socket
fingerprint. Privileged
Compose receives the validated bytes over stdin and records `-` as its Compose
file label. The project working directory, service, and configuration hash
still tie the container to the published `compose.yaml`. Docker uses the
Ubuntu root account's Docker configuration for privileged plugin discovery.
SSH and non-Docker deployment operations run as the original deploy user.

For a live prompt count without changing v1, select the current Compose plan,
accept sudo mode, count the Ubuntu password prompts, and decline the deployment
confirmation. A full run through backup, Compose, `/health`, and `/version`
requires the owner's approval for v1 → v2.

The fix touches `Show-DeploymentMenu.ps1`, `Invoke-QuickDeploy.ps1`,
`Invoke-DeploymentPreflight.ps1`, `Invoke-SSHCommand.ps1`,
`Deployment/RemoteQuickDeploy.py`, and `Docker/RemoteDocker.py` under
`src/SSH/Remote`. The Quick Deploy PowerShell and Python suites, Deployment
Preflight suite, and Remote Docker PowerShell suite cover the retry. See the
[exact test commands and results](developer/testing.md#t25-interactive-docker-sudo-retry).

## Live acceptance

1. Use a saved `ubuntu-dev` profile with working SSH and ordinary Docker access.
   Make the demo's v1 and v2 images available locally on that daemon. Choose a
   disposable absent or empty directory, a unique stable project, and an unused
   published port. Use the demo's actual image references and service name.
2. Select Quick Deploy with the v1 Compose file. Supply `/health`, `/version`,
   and the demo's expected v1 response. Verify the first deployment is reported
   as verified with backup `NOT APPLICABLE` and the approved image ID running.
3. Select Quick Deploy with the v2 Compose file and the same host, directory,
   project, service, and binding. Supply the expected v2 response. Verify the
   report shows v1's previous image ID, the v2 image ID, passing probes, and a
   verified backup ID. Verify that ID independently in Backup Management and
   check its stored Compose file resolves to the expected v1 reference.

## Changed files

- Menu and orchestration in `devops.ps1`, `src/SSH/Remote/Show-DeploymentMenu.ps1`,
  and `src/SSH/Remote/Invoke-QuickDeploy.ps1`.
- Ubuntu worker in `src/SSH/Remote/Deployment/RemoteQuickDeploy.py`.
- Fixtures in `tests/SSH/Remote/QuickDeploy.Tests.ps1` and
  `tests/SSH/Remote/QuickDeployWorker.Tests.py`.
- Documentation in `README.md`, `docs/ROADMAP.md`, this task note,
  `docs/T24-DEPLOYMENT-READINESS.md`, `docs/T23b-BACKUP-RECOVERY.md`,
  `docs/developer/testing.md`, `docs/user/README.md`,
  `docs/user/getting-started.md`, `docs/user/deployment-readiness.md`,
  and `docs/user/quick-deploy.md`.
