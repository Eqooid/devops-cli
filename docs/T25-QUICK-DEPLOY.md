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

### T25b runtime mount verification

Verified against T25b commit `2f82d09` with Docker Compose
v2.31.0-desktop.2. The user guide explicitly excludes runtime mounts.

| Layout | Native Compose config | T25b Quick Deploy |
| --- | --- | --- |
| `./server.js:/app/server.js:ro` | Reports type `bind`, source `./server.js` with path resolution disabled, target `/app/server.js`, and `read_only: true`. | Unsupported. Discovery identifies the source and target and returns no runtime document. The existing Node fixture asserts this. |
| `./assets:/app/assets:ro` | Reports a read-only bind with a relative source. | Unsupported. The same discovery blocker applies to the directory. |
| `data:/app/data` with a top-level `volumes: {data: {}}` declaration | Reports type `volume` and source `data`. | Unsupported. Discovery rejects `project.volumes`, and the worker rejects a Docker volume labeled for the project during snapshot. |

The local resolver accepts the bind syntax for discovery, then blocks both
bind cases before transfer. The menu stops when the resolver reports a
blocker. The Ubuntu worker independently rejects mounts in both the input
document and effective model, and requires the running container's mount
list to be empty. [Local resolver](../src/SSH/Remote/Deployment/ResolveQuickDeployCompose.py) ·
[Menu](../src/SSH/Remote/Show-DeploymentMenu.ps1) ·
[Ubuntu worker](../src/SSH/Remote/Deployment/RemoteQuickDeploy.py)

For supported plans, the runtime T22 transfer sends only the Compose document
to `<target>/.devops-quick-<token>/compose.yaml`. The worker checks the staged
bytes and effective model, publishes `<target>/compose.yaml`, and runs Compose
with `--project-directory <target>`. An optional upload of a Docker build
context goes to separate staging for the image build. Build staging does not
publish individual source files into the deployment directory.
[Transfer and orchestration](../src/SSH/Remote/Invoke-QuickDeploy.ps1) ·
[Staging and apply](../src/SSH/Remote/Deployment/RemoteQuickDeploy.py)

For example, a relative bind under target `/srv/quick-deploy-demo` would need
the regular file `/srv/quick-deploy-demo/server.js` to appear as
`/app/server.js` with write access disabled. T25b sends no file to that path
and starts no container from this plan. The relative source and read-only flag
were observed only in Compose config output. Live Ubuntu mount behavior is
unverified.

### Update backup coverage

In a supported image-based update, Quick Deploy selects the previous remote
`compose.yaml` as the sole backup source. T23b creates the backup and then
independently verifies the published archive. Either failure stops the update
before deployment staging. Under the deployment lock, the worker compares the
archived file's SHA-256 with the approved previous file's digest before
replacing the active file. The Quick Deploy orchestration and worker tests
exercise the ordering, backup failures, and mismatched archived bytes.
The Ubuntu backup fixture also compares the archived bytes with the source
files and rejects a corrupted copy on independent verification.
[Orchestration tests](../tests/SSH/Remote/QuickDeploy.Tests.ps1) ·
[Quick Deploy worker tests](../tests/SSH/Remote/QuickDeployWorker.Tests.py) ·
[Backup worker fixture](../tests/SSH/Remote/RemoteBackupWorker.Tests.sh)

T25b has no supported update that overwrites a bind-mounted file. Its backup
verification covers the previous Compose document only.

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

Live two-service acceptance is pending. The local Windows Docker daemon was
unavailable and the local Ubuntu WSL distribution had no usable Docker daemon.
There are no live container IDs, image IDs, HTTP responses or backup ID for
this fixture. Steps 1–4 above remain for a disposable SSH-accessible target.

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
