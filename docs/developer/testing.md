# Testing

## v1.0.0 release verification

The candidate checkout is `91b8a0a1f8015060d7e66c1ac1530811bd0fc010`.
The GitHub Actions run metadata reports that exact head SHA on `main`.
Both jobs passed on 2026-12-14. [GitHub Actions run 49182133637](https://github.com/Eqooid/devops-cli/actions/runs/49182133637)

| Evidence | Verified or reported scope |
| --- | --- |
| Hosted Windows job | 427 Pester tests passed across 22 isolated suites, with zero skips in those suites. [Windows job](https://github.com/Eqooid/devops-cli/actions/runs/49182133637/job/151297297937) |
| Hosted Ubuntu job | 123 Python worker tests passed and five were skipped. Both Bash fixtures and all three Compose parser checks passed. [Ubuntu job](https://github.com/Eqooid/devops-cli/actions/runs/49182133637/job/151297297564) |
| Owner's final live smoke test | The project owner reported completing the final Quick Deploy smoke test. The tested SHA, operator log, and individual scenarios were unavailable for review. |
| Earlier live application deployment | A healthy first deploy and healthy update, menu rollback after an interrupted update, and deployment of a corrected release were verified on disposable Ubuntu Docker. The T26 and T26a records below document the scripted Windows SSH menu runs, the active-lock and missing-receipt cases, and the separate automatic rollback after HTTP 503. [T26](#t26-post-deployment-verification-and-recovery) · [T26a](#t26a-selectable-deployment-rollback) |
| PostgreSQL volume persistence | On disposable Ubuntu Docker, an API update using the same PostgreSQL volume preserved the test row and volume identity. The unchanged peer kept its container ID. [T25d worker run](#t25d-compose-storage) |
| PostgreSQL logical restore | In a separate local check recorded in `26e3c17`, an operator restored one database from a logical dump into an isolated database on a fresh volume. [Operator procedure](../user/backup-recovery.md#postgresql-logical-backup-and-restore) · [Commit record](https://github.com/Eqooid/devops-cli/commit/26e3c1781604eec428e3446a975600abd0b7b4b4) |

The hosted Ubuntu skips were the live bind/volume and selectable rollback
fixtures, two Windows-only Compose tests, and the native Docker CLI fixture
that requires opt-in and loopback. The hosted workflow excludes live SSH
acceptance and PostgreSQL restore. Interactive SSH sudo for deployment and
rollback remains fixture-covered with live acceptance pending in the task
records. The final smoke report does not establish that path. PowerShell 7
and Linux clients remain unverified support targets.

## GitHub Actions CI

[CI](../../.github/workflows/ci.yml) runs on pull requests targeting `main`
and pushes to `main`. Both jobs use GitHub-hosted runners with read-only
repository access.

- **Windows — PowerShell tests** uses Windows PowerShell 5.1 and the
  runner's inbox Pester 3.4.0. The step **Run isolated Pester suites** calls
  `tests/Invoke-CIPester.ps1`. See the local command below. The runner invokes
  `Invoke-Pester -Script $suite -PassThru` in a fresh process for each required
  file. A missing file, zero discovered tests, or any
  result other than passed fails the job. The list includes menu
  navigation, pagination, and selectable rollback. The Quick Deploy fixtures
  use Python 3.12 with PyYAML 6.0.3 and the runner's Docker Compose v2 client
  for local discovery.
- **Ubuntu — Worker and Compose tests** uses Python 3.12, PyYAML 6.0.3,
  and the runner's Docker Compose v2. The exact Python and Bash commands
  are in **Run Python worker suites** and **Run Bash worker fixtures**.
  `DEVOPS_T25_COMPOSE=1` enables the local interpolation and service-hash
  test in the Quick Deploy suite. The job requires that test to pass.
  **Validate checked-in Compose fixtures** runs
  `docker compose -f "$fixture" config --quiet` for each of the three
  T25c YAML files. These parser checks need only the Compose client. Git
  checks out the Bash fixtures and workers with LF endings, including on
  Windows checkouts used from WSL.

The Windows job excludes three files with documented baseline failures.
`tests/Common/Structure.Tests.ps1` expects help for the removed
`Test-SSHClient` function. `tests/SSH/SSH.Tests.ps1` and
`tests/SSH/RemoteInstall.Tests.ps1` still import deleted scripts.

From the checkout root in Windows PowerShell 5.1, use Pester 3.4.0,
Python 3.12 with PyYAML 6.0.3, and Docker Compose v2 to match CI. The
Windows suites also use OpenSSH on `PATH` and Git Bash from Git for Windows.

```powershell
Get-Module -ListAvailable Pester | Where-Object Version -eq '3.4.0'
python --version
python -m pip install PyYAML==6.0.3
docker compose version
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-CIPester.ps1
```

### Manual and opt-in checks

- Use the VS Code terminal and the documented `ubuntu-dev` profile or
  another disposable SSH target for real SSH login, key passphrase and
  agent/UAC prompts, and attached `ssh -tt`/sudo service and deployment
  acceptance. Run the live menu deployment, verification, and rollback
  scenarios against an authorized disposable target. See the [T25 sudo
  checks](../T25-QUICK-DEPLOY.md#interactive-docker-sudo-retry) and the
  T26/T26a scenarios below.
- Run the live T25d and T26a fixtures separately on a disposable local
  Docker daemon with their documented image and opt-in variables. The
  Windows-only Compose discovery, WSL file-transfer, and native Docker
  fixtures also remain separate local opt-ins.

### Verify a failing and passing Actions run

1. After pushing the implementation, create a temporary branch from its
   commit and open a draft PR targeting `main`. Check that **Windows —
   PowerShell tests** and **Ubuntu — Worker and Compose tests** pass.
2. On the temporary branch, change one expectation in
   `tests/UI/Menu.Tests.ps1` to a wrong value and set `services: []` in
   `tests/fixtures/t25c/compose-v2-unhealthy.yaml`. Commit and push those
   changes. In the draft PR, look for the failed Pester suite and the
   failed Compose validation in their named steps.
3. Revert that commit on the temporary branch and push the revert. Verify
   both jobs pass again. Close the draft PR and delete the temporary
   branch without merging it.

## T26a selectable deployment rollback

Run the five PowerShell suites and both Ubuntu shell fixtures listed under
T26. The Quick Deploy PowerShell suite covers page navigation, duplicate
labels, unavailable entries, cancellation before applying, and the normal
readiness and confirmation flow for an unhealthy release.

The Linux worker suite adds history, backup integrity, missing-image and
completion-gate checks. A repeated image tag can leave the published Compose
checksum unchanged after an interruption. The worker checks the observed
runtime and bind contents against both saved plans before identifying the
active release. A health failure during the final check of an otherwise
unchanged container leads to fix-only approval, while T24's mandatory
readiness findings still apply.

T26 persisted the active verification record in `.devops-quick-release.json`
and retained update archives with their `recovery.json` evidence. T26a adds
the per-project history index and archives each newly verified release. The
pending marker points to the operation journal and Compose receipt under the
deployment directory. The journal and receipt survive a CLI restart. The
Linux project lock remains held while the worker or its Compose supervisor
is running.

To run the live T26a scenario, use a disposable
Ubuntu Docker daemon and three dedicated, distinct Node images. The v1
fixture image is temporarily removed and reloaded to exercise missing-image
handling. Use tags reserved for this test and no other containers or image
aliases for those IDs.

```bash
docker pull node:24-bookworm-slim
for version in v1 v2 v3; do
    container=$(docker create --network none node:24-bookworm-slim)
    docker commit --change "LABEL devops.fixture=$version" "$container" "devops-t26a-node:$version"
    docker rm "$container"
done
DEVOPS_T26A_IMAGES=devops-t26a-node:v1,devops-t26a-node:v2,devops-t26a-node:v3 \
  python3 -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py \
  QuickDeployTests.test_live_selectable_rollback_and_interrupted_fix
```

The fixture applies v1, v2 and v3 and reopens release history with a fresh
worker request. It checks the v1 image ID, bind bytes and probes after
rollback, preserves the named volume, and deploys a corrected release.
It terminates the calling worker while the Compose supervisor owns the
project lock, checks that deploy and rollback are blocked, then lets the
operation finish with HTTP 503. It checks that rollback and corrected
deployment are available after inspection. It also verifies a healthy
interrupted apply without recreating the container and checks that inspecting
or rejecting a rollback with a damaged archive or missing image leaves the
active configuration intact.

**Verification status, 2026-12-10.** The five PowerShell suites passed
116 tests. The Ubuntu worker passed 51 unit checks with four
platform-specific or opt-in checks skipped. Both Ubuntu shell fixtures
and the live T25d storage fixture passed. The scripted Windows menus used
pinned OpenSSH to an isolated Ubuntu 24.04 WSL Docker 29.1.3 daemon with
Compose v2.40.3. Fresh PowerShell
processes deployed v1, v2 and v3, selected v1 from recorded history, restored
its exact image ID, and deployed corrected v3 through normal Quick Deploy.
The loopback health and version probes passed after rollback and redeploy.
Declining rollback preserved the active v3 Compose checksum, container ID,
health and version.

The live T26a Ubuntu fixture passed. Killing the worker during apply kept
both mutation paths blocked with `DeploymentBusy`. After Compose completed,
the service returned HTTP 503 and the worker offered rollback and a
corrected deploy. The fixture verified the restored v1 image and probes,
preserved volume identity, deployed a fix through an unhealthy state, and
verified an interrupted healthy release without recreating its container.
A damaged archive and a removed exact image each blocked rollback while
the active Compose checksum stayed the same. Interactive SSH sudo
acceptance remains pending.

**Verification rerun, 2026-12-12.** Windows PowerShell and pinned OpenSSH
connected to a disposable Ubuntu 24.04 WSL Docker 29.1.3 daemon with Compose
v2.40.3. Fresh CLI sessions deployed v1, v2, and v3. Declining a reviewed
rollback preserved the v3 container ID, image ID, Compose checksum, and
probe responses. Confirming rollback restored v1's exact image ID and
passed its health and version probes. The next Quick Deploy passed its
normal T24 preflight, backed up v1, and verified v3 again.

The five deployment-related Pester suites passed 118 tests. The UI menu
suite passed 24 more. The Ubuntu worker run with Compose enabled passed
53 tests and skipped two Windows-only tests and two opt-in live fixtures.
The T23b backup and T24 preflight shell fixtures both passed. The live T25d
fixture separately passed its bind restore and named-volume retention checks.

The live T26a fixture also passed. Killing the calling worker left both deploy
and rollback blocked while the Compose supervisor held the lock. After the
receipt recorded completion, the HTTP 503 release could be rolled back or
replaced with a fix. The fixture also verified an applied release after a
verification interruption without recreating its container. A damaged archive
and a missing exact image blocked rollback and preserved the active Compose
file. Interactive SSH sudo acceptance is still pending.

The missing-receipt follow-up passed 75 Quick Deploy Pester tests and 53
Ubuntu worker tests, with five opt-in or platform-specific worker tests
skipped. On disposable Ubuntu Docker, v2 remained active when Quick Deploy
reported `OperationCompletionUnknown` and when the rollback plan was previewed.
Confirming the selected v1 rollback restored its exact image and passing
health and version probes and cleared the stale pending marker.

## T26 post-deployment verification and recovery

Run the Quick Deploy, Deployment Profiles, Remote Backup, Deployment
Preflight and Remote Docker PowerShell suites in separate Windows PowerShell
5.1 processes with Pester 3.4.0. On Ubuntu, run the Quick Deploy worker suite
and the backup and deployment preflight shell fixtures. The T25d Docker
command below also exercises a failed update with a restored bind file and
directory and an existing empty read-only named volume.

```powershell
foreach ($suite in 'QuickDeploy','DeploymentProfiles','RemoteBackup','DeploymentPreflight','RemoteDocker') {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/$suite.Tests.ps1 -EnableExit"
}
```

```bash
python3 -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py
bash tests/SSH/Remote/RemoteBackupWorker.Tests.sh src/SSH/Remote/Backup/RemoteBackup.sh
bash tests/SSH/Remote/DeploymentPreflightWorker.Tests.sh src/SSH/Remote/Deployment/RemoteDeploymentPreflight.sh
```

For the two-service menu acceptance, use a disposable SSH-accessible Ubuntu
Docker project with ports 18080 and 18081 available. Build `fixture/web:v1`,
`fixture/api:v1` and `fixture/api:v2` from `tests/fixtures/t25c/Dockerfile`
with the corresponding `SERVICE` and `RELEASE` build arguments before opening
the menu.

1. Through **Enter Deployment Details**, deploy `compose-v1.yaml`. Use `/health`
   and `/version` for both services with expected bodies `web-v1` and `api-v1`.
   Record the web container ID, API image ID and active Compose checksum.
2. On this disposable daemon, optionally move the `fixture/api:v1` tag to the
   v2 image to demonstrate that recovery uses the recorded image ID. Keep the
   old image on the daemon.
3. With the same project and target, select `compose-v2-unhealthy.yaml` and
   expect `api-v2` for the incoming API. Review `READY` rollback readiness and
   approve the plan. The API deliberately returns HTTP 503.
4. Confirm the update reports failure and rollback reports `VERIFIED`.
   Compare the restored Compose checksum, the recovered API image ID and the
   unchanged web container ID with the first deploy. Confirm both v1 version
   responses and HTTP health checks. Verify the reported backup independently.

**Verification status, 2026-12-08.** The Windows menu accepted scripted
operator input and used real SSH with a pinned host key to an isolated
Ubuntu 24.04 WSL Docker 27.5.1 daemon with Compose v2.31.0. The plan showed
`READY`. API v2 ran and returned HTTP 503, so the report recorded
`DeploymentOutcome = FAILED` and `RollbackStatus = VERIFIED` for `api`.
The old API tag had been moved to the v2 image.

| Evidence | Before the update and after recovery |
| --- | --- |
| Web container ID | `55fdc60efecfddb56de3ba88da0d3ca3e70c4610731153d79ec42afc38076044` |
| API image ID | `sha256:5c0e3bef06b414257c99024aec7f1ecb78fb286d96f0f467653f0fb3055c4337` |
| Active Compose SHA-256 | `9bd3a6ecb7c034d261595656d6f50dd612f85ba4c2bafe8a24ac816a9ce4e08b` |

Both health requests returned 200 and the version requests returned `web-v1`
and `api-v1`. Backup `9d759c840e3e44fa90cb1542e8086049` passed an independent
T23b Verify and its archived Compose checksum matched the active v1 file.
A subsequent menu run recognized the recovered release as ready. Declining
the update preserved the Compose checksum, container IDs and probe results.
The Ubuntu live worker fixture also verified restored bind bytes, an empty
directory, unchanged peer containers, and preservation of a read-only named
volume that stayed empty across apply and rollback. The five PowerShell suites
passed 104 tests. The full Ubuntu Quick Deploy suite passed 44 tests with two
Windows-only cases skipped, and both shell fixtures passed. Interactive SSH sudo
acceptance remains pending. The sudo bootstrap and relay are covered by
automated tests.

The pending-recovery regressions cover cancelled approval, a changed review,
unlock after verification, restore failure retaining the marker, and release
verification from a supplied backup for an older marker. They also cover the
known-good Compose reference path for missing metadata, including bind content
mismatch and an approved unlock without applying Compose. Run these with the
same Quick Deploy PowerShell and Ubuntu commands above.

## T25d Compose storage

Run the Windows orchestration and Compose discovery tests in a fresh PowerShell
process with Python, PyYAML and Docker Compose v2 available.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command 'Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/QuickDeploy.Tests.ps1 -EnableExit'
$env:DEVOPS_T25_COMPOSE = '1'
python -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py QuickDeployTests.test_project_release_hashes_and_storage_discovery
Remove-Item Env:DEVOPS_T25_COMPOSE
```

Run the worker tests on Ubuntu. To include the live fixture, use an isolated
local Docker daemon, Docker Compose v2 and Python with PyYAML. The fixture
creates unique temporary projects. It removes its test containers and networks
and leaves its named volume on the disposable daemon.

```bash
docker pull node:24-bookworm-slim
printf 'FROM node:24-bookworm-slim\nRUN mkdir -p /t25d-empty && echo image seed > /t25d-empty/seed.txt\n' | docker build -t devops-t25d-node:v2 -
DEVOPS_T25D_LIVE=1 DEVOPS_T25D_IMAGE=node:24-bookworm-slim DEVOPS_T25D_IMAGE_V2=devops-t25d-node:v2 \
  python3 -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py
```

To also exercise adding PostgreSQL to an existing project, cache
`postgres:17-alpine` on the same disposable daemon and add
`DEVOPS_QUICK_DEPLOY_POSTGRES_IMAGE=postgres:17-alpine` to the test command.
That scenario starts with two app services, adds a PostgreSQL service and a
named volume, and checks that a row survives the next update. It also verifies
`.env` interpolation, Docker-only health for the database, the fixed container
name, and the shared-memory setting.

On 2026-12-08, the PostgreSQL scenario passed on disposable Ubuntu 24.04 WSL
with Docker 27.5.1 and Compose v2.31.0. The API container was replaced, the
unchanged peer kept its container ID, and the PostgreSQL row remained readable
from the same volume after the update.

## T25a Deployment Profiles

Run these suites from the repository root in separate Windows PowerShell 5.1
processes with Pester 3.4.0.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command 'Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/DeploymentProfiles.Tests.ps1 -EnableExit'
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command 'Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/QuickDeploy.Tests.ps1 -EnableExit'
```

The menu fixtures use the normal CLI dispatcher and mock the remote operations.
They exercise saving verified inputs, reading them in a fresh PowerShell
process, and confirming a v2 update with the required backup and probes.
Storage tests exercise duplicate names, unsupported or malformed files, competing
writes, and preservation of the last valid store after replacement fails.
Use the [Nginx demo scenario](../user/quick-deploy.md#verify-profiles-with-the-nginx-demo)
for live acceptance.

## T25 interactive Docker sudo retry

Run the following suite files in separate Windows PowerShell 5.1 processes
with Pester 3.4.0.

```powershell
foreach ($suite in @(
    'SSH/Remote/QuickDeploy.Tests.ps1'
    'SSH/Remote/DeploymentPreflight.Tests.ps1'
    'SSH/Remote/RemoteDocker.Tests.ps1'
    'SSH/Remote/RemoteDockerSetup.Tests.ps1'
    'SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'SSH/Remote/RemoteBackup.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
```

The eight isolated suites passed 125 checks. The Quick Deploy suite covers
ordinary access, verified denial, accept, decline, cancel, failed sudo, missing
or replaced socket evidence, unrelated failures, and the independent deployment
confirmation. It asserts that subsequent Docker stages retain the approved socket.
The T24 and T23 suites verify that only the opted-in deployment path uses the
sudo CLI, Compose, daemon, and image-cache checks.

The local Ubuntu commands passed ten Quick Deploy checks and twelve T23 Docker
checks. One platform-specific case was skipped in each suite. The Windows
Compose fixture command in the original T25 section passed nine cases, with
two Linux-only cases skipped.

```powershell
wsl.exe -d Ubuntu --exec python3 -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py
wsl.exe -d Ubuntu --exec python3 -B tests/SSH/Remote/RemoteDockerWorker.Tests.py src/SSH/Remote/Docker/RemoteDocker.py
```

See the [live sudo checks and remaining acceptance](../T25-QUICK-DEPLOY.md#interactive-docker-sudo-retry).

## T25 Quick Deploy

Run from the repository root with Windows PowerShell 5.1 and Pester 3.4.0.
Each isolated invocation uses a fresh process. The T25 fixtures cover the
main menu, a single profile selection, confirmation, readiness and image
blockers, first deployment and update ordering, backup failure, staged
content changes, lost SSH, and independent image, health and version results.

```powershell
foreach ($suite in @(
    'SSH/Remote/QuickDeploy.Tests.ps1'
    'SSH/Remote/DeploymentPreflight.Tests.ps1'
    'SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'SSH/Remote/RemoteDocker.Tests.ps1'
    'SSH/Remote/RemoteBackup.Tests.ps1'
    'SSH/Remote/RemoteNetworkDiagnostics.Tests.ps1'
    'SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'SSH/Remote/RemoteServerHealth.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteDockerSetup.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Config'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
```

| Suite | Passed |
| --- | ---: |
| Quick Deploy | 12 |
| Deployment Preflight, File Transfer, Docker, Backup | 13, 14, 15, 6 |
| Network Diagnostics, Server Security, Server Health, Remote Log, Docker Setup | 8, 10, 9, 24, 14 |
| Menu, SSH Authentication integration, SSH Config | 24, 20, 14 |

The isolated runs passed 183 checks with zero failures or skips. The recursive
command below passed 338 checks and exited 1 with the three existing failures
recorded for T24. They are
the `Test-SSHClient` help assertion and obsolete imports in
`RemoteInstall.Tests.ps1` and `SSH.Tests.ps1`.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -EnableExit"
```

Run the real Compose parser fixture without a Docker daemon. Compose
v2.31.0-desktop.2 resolved interpolation and returned the same service hash
from stdin and the saved file. Seven Python cases passed on Windows. The
case requiring Linux filesystem and project locks was skipped on Windows.

```powershell
$env:DEVOPS_T25_COMPOSE = '1'
try {
    python -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py
}
finally { Remove-Item Env:DEVOPS_T25_COMPOSE }
```

Run the Ubuntu WSL fixture group locally. Both Bash fixtures passed. The
Quick Deploy, File Transfer and Docker worker suites passed 7, 7 and 12 cases.
The installed Compose fixture was skipped in the Quick Deploy suite, and the
optional Windows-native case was skipped in the Docker suite.

```powershell
$workerTests = @'
set -eu
scratch=$(mktemp -d)
trap 'rm -f -- "$scratch/preflight.sh" "$scratch/backup.sh"; rmdir -- "$scratch"' EXIT
tr -d '\r' < src/SSH/Remote/Deployment/RemoteDeploymentPreflight.sh > "$scratch/preflight.sh"
tr -d '\r' < src/SSH/Remote/Backup/RemoteBackup.sh > "$scratch/backup.sh"
bash <(tr -d '\r' < tests/SSH/Remote/DeploymentPreflightWorker.Tests.sh) "$scratch/preflight.sh"
bash <(tr -d '\r' < tests/SSH/Remote/RemoteBackupWorker.Tests.sh) "$scratch/backup.sh"
python3 -B tests/SSH/Remote/QuickDeployWorker.Tests.py src/SSH/Remote/Deployment/RemoteQuickDeploy.py
python3 -B tests/SSH/Remote/RemoteFileTransferWorker.Tests.py src/SSH/Remote/FileTransfer/RemoteFileTransfer.py
python3 -B tests/SSH/Remote/RemoteDockerWorker.Tests.py src/SSH/Remote/Docker/RemoteDocker.py
'@
($workerTests.Replace([string][char]13, '') + [char]10 + '# End of runner') | wsl.exe -d Ubuntu --exec bash -s
```

The live reachability check used the following read-only command. OpenSSH
could not resolve `ubuntu-dev`. The separate demo checkout was absent from
the inspected directories. See the [live acceptance checklist](../T25-QUICK-DEPLOY.md#live-acceptance).

```powershell
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 -o ConnectionAttempts=1 -- ubuntu-dev true
```

## T24 Deployment Readiness

Run each suite in its own Windows PowerShell 5.1 process with Pester 3.4.0.

```powershell
foreach ($suite in @(
    'SSH/Remote/DeploymentPreflight.Tests.ps1'
    'SSH/Remote/RemoteServerHealth.Tests.ps1'
    'SSH/Remote/RemoteNetworkDiagnostics.Tests.ps1'
    'SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'SSH/Remote/RemoteDocker.Tests.ps1'
    'SSH/Remote/RemoteDockerSetup.Tests.ps1'
    'SSH/Remote/RemoteBackup.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Config'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
```

The focused fixtures cover every gate status, invalid and omitted plan fields,
SSH failure, incomplete independent reads, mount-specific limits, existing
target permissions, environment metadata, Docker and optional Compose, blocked
ordinary daemon access, endpoint failures, port ownership uncertainty, and
backup applicability. They exercise the real menu and programmatic paths using
the same evidence and assert that cancellation and invalid plans never contact
SSH, and that updates use Backup Plan only.

On 2026-12-03, 13 T24 checks and 158 isolated regression checks passed with
zero failures or skips. Both Bash fixtures and 38 Python checks passed on
Ubuntu WSL. The Windows native Docker CLI fixture passed all 13 checks.
Its optional WSL invocation reproduced the starting commit's
`KeyError: 'Accessible'` in the loopback Docker fixture.

The recursive suite reported 326 passed and three failures using
`Invoke-Pester -Script ./tests -EnableExit` with Pester 3.4.0. Running the
same command in a temporary `git archive HEAD` extraction reported 313
passed and the same three failures. They were missing `Test-SSHClient`
help and two legacy imports of removed files
in `RemoteInstall.Tests.ps1` and `SSH.Tests.ps1`.

Run the Bash and existing Python worker fixtures in Ubuntu WSL. The Bash
commands normalize Windows checkout line endings in temporary copies.

```powershell
$workerTests = @'
set -eu
scratch=$(mktemp -d)
trap 'rm -f -- "$scratch/preflight.sh" "$scratch/backup.sh"; rmdir -- "$scratch"' EXIT
tr -d '\r' < src/SSH/Remote/Deployment/RemoteDeploymentPreflight.sh > "$scratch/preflight.sh"
tr -d '\r' < src/SSH/Remote/Backup/RemoteBackup.sh > "$scratch/backup.sh"
bash <(tr -d '\r' < tests/SSH/Remote/DeploymentPreflightWorker.Tests.sh) "$scratch/preflight.sh"
bash <(tr -d '\r' < tests/SSH/Remote/RemoteBackupWorker.Tests.sh) "$scratch/backup.sh"
python3 -B tests/SSH/Remote/RemoteServerHealthWorker.Tests.py src/SSH/Remote/ServerHealth/RemoteServerHealth.py
python3 -B tests/SSH/Remote/RemoteNetworkDiagnosticsWorker.Tests.py src/SSH/Remote/NetworkDiagnostics/RemoteNetworkDiagnostics.py
python3 -B tests/SSH/Remote/RemoteServerSecurityWorker.Tests.py src/SSH/Remote/ServerSecurity/RemoteServerSecurity.py
python3 -B tests/SSH/Remote/RemoteFileTransferWorker.Tests.py src/SSH/Remote/FileTransfer/RemoteFileTransfer.py
python3 -B tests/SSH/Remote/RemoteDockerSetupWorker.Tests.py src/SSH/Remote/Docker/RemoteDockerSetup.py
'@
($workerTests.Replace([string][char]13, '') + [char]10 + '# End of runner') |
    wsl.exe -d Ubuntu --exec bash -s

$env:DEVOPS_T23_NATIVE_DOCKER = '1'
try {
    python -B tests/SSH/Remote/RemoteDockerWorker.Tests.py src/SSH/Remote/Docker/RemoteDocker.py
}
finally { Remove-Item Env:DEVOPS_T23_NATIVE_DOCKER }
```

On 2026-12-03, scripted menu input selected the real saved `ubuntu-dev` profile
once and exercised both actions with a first-deployment artifact plan using
the local README and a proposed directory under `/tmp`. Configuration validation
passed without connecting. The combined action reported `BLOCKED` when OpenSSH
timed out. Dependent reads were skipped, so authenticated evidence collection
and physical keyboard navigation were not verified on that profile.

## T23b Backup and Recovery

Run the Windows PowerShell 5.1 tests in separate Pester 3.4.0 processes. The
Linux fixture uses an isolated home path in a copy of the worker and runs
without an SSH server.

```powershell
foreach ($suite in @(
    'SSH/Remote/RemoteBackup.Tests.ps1'
    'SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'SSH/Config'
    'SSH/Remote/RemoteDockerSetup.Tests.ps1'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
wsl.exe -d Ubuntu --exec bash tests/SSH/Remote/RemoteBackupWorker.Tests.sh
wsl.exe -d Ubuntu --exec python3 -B tests/SSH/Remote/RemoteFileTransferWorker.Tests.py src/SSH/Remote/FileTransfer/RemoteFileTransfer.py
```

The backup worker fixture covers literal paths, matching basenames, modes,
same-size corruption, malformed manifests, symlinks, source mutation,
interruption during copy, and destination collisions after validation.
Run the [live acceptance procedure](../user/backup-recovery.md#live-acceptance)
for a real Ubuntu OpenSSH profile.

On 2026-12-03, all six T23b Pester checks and 120 focused regression checks
passed. The Bash worker fixture and all seven file transfer worker checks
passed on WSL Ubuntu. A separate run of the file transfer suite with
`DEVOPS_T22_WSL=1` passed all 15 checks.

The live run used scripted menu input through `Start-DevOpsCLI` with real
OpenSSH to `ubuntu-dev`. All four actions ran successfully. The original,
archived, and restored hashes matched for both disposable same-basename
files. Declined previews created no backup or restore. A directory created
after restore preview kept its sentinel file. Scripted input exercises menu
routing and prompts without testing physical keyboard navigation.

The [recursive Pester command](#pester-340-commands) reported 313 passed
and three failed. An archive of the starting commit reported 307 passed and
the same three failures. These were the missing `Test-SSHClient` help and
removed flat-file imports in the two legacy SSH suites.

## T23 Docker Management

Dot-source the CLI and pass an already-selected alias. `Get-RemoteDocker`
defaults to SSH batch mode. The menu opts into shared interactive authentication
with `-PrepareAuthentication`.

```powershell
. ./devops.ps1
$report = Get-RemoteDocker -HostAlias $profile.Alias -Operation Quick
$report.Checks | Select-Object Check, Status, Reason, Observations
```

The report holds `HostAlias` and ordered `Checks`. Each finding has `Check`,
`Status`, `Reason`, `Message`, and `Observations`. Use the stable check and
reason values for programmatic decisions. `Check` returns `DockerCli`, `Compose`,
and `Daemon`. `Quick` adds `Containers` using the same collector as `List`.
`Inspect` takes a full 64-character lowercase hexadecimal `-ContainerId` from
the list and returns `ContainerInspection` with image, state, health, and
published port bindings.

`OK` confirms the operation, `EMPTY` confirms an accessible daemon with zero
containers, and `PARTIAL` preserves rows or inspection fields when health data
is incomplete. `DockerMissing`, `ComposeMissing`, `PermissionDenied`,
`DaemonConnectionFailed`, `DaemonAccessRequired`, `ContainerMissing`, and
`SshFailed` distinguish common incomplete findings. Version findings report
`Available` when known and `Version` when collected. Verified daemon access
reports `Accessible = $true`. T24 applies deployment-strategy requirements to
this evidence. T23a can use the same checks after setup.

The Docker menu owns retry approval. Ordinary calls to `Get-RemoteDocker`
return the SSH-user findings even when the daemon refuses access. On an
eligible denial, `SudoSocket` identifies the verified local socket so the menu
can request a separate diagnostic over the shared SSH terminal transport.
The worker pins the retry to that endpoint and checks socket identity before
and after each privileged read. Focused fixtures cover default-No approval,
separate privileged results, interruption, and socket replacement.

Run the isolated suites from the repository root. Windows PowerShell 5.1 with
Pester 3.4.0 returned zero failures and skips in each suite.

| Suite under `tests/` | Passed |
| --- | ---: |
| SSH/Remote/RemoteDocker.Tests.ps1 | 15 |
| UI/Menu.Tests.ps1 | 24 |
| SSH/Agent/SSHAuthentication.Integration.Tests.ps1 | 20 |
| SSH/Remote/RemoteLog.Tests.ps1 | 23 |
| SSH/Remote/RemoteProcess.Tests.ps1 | 15 |
| SSH/Config | 14 |

```powershell
foreach ($suite in @(
    'SSH/Remote/RemoteDocker.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteProcess.Tests.ps1'
    'SSH/Config'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
$env:DEVOPS_T23_NATIVE_DOCKER = '1'
try {
    python -B tests/SSH/Remote/RemoteDockerWorker.Tests.py src/SSH/Remote/Docker/RemoteDocker.py
}
finally { Remove-Item Env:DEVOPS_T23_NATIVE_DOCKER }
```

The 12 worker fixtures cover missing Docker and Compose, denied and failed
daemon access, an accessible empty daemon, partial health data, disappearance,
inspection field filtering, and sudo retry eligibility. The opt-in fixture runs
the installed Docker CLI against a loopback Engine API fixture to verify the
version query and template behavior. It requires a Docker client and uses a
temporary client configuration.

On 2026-12-02, the project owner confirmed that T23 passed manual testing.
The separate automated run on 2026-12-01 could not reach `ubuntu-dev` and
had no usable Docker daemon in local Ubuntu WSL. Its missing-Docker menu
path and Docker-present paths passed fixture verification.

On 2026-12-02, the project owner also confirmed that the interactive sudo
retry succeeded in **Quick Docker Health Check**.

## T23a Quick Docker Setup

The setup preview resolves APT packages as the SSH user with scratch indexes
and update hooks disabled. Ubuntu's APT downloader fetches the signing key
with address-family fallback and a separate deadline. Approval binds the SSH host boot identity, Ubuntu
target, repository state, signing key and exact resolved package plan. Apply
uses the shared SSH sudo terminal. It rechecks the preview, publishes missing
repository files without overwriting existing files, refreshes system indexes,
and checks the effective plan again. An APT hook validates the transaction
under the dpkg lock before package changes. T23 then checks the local daemon
using normal SSH-user permissions.

The sudo fixtures exercise confirmation before authentication, authorization
denial, cancelled and failed authentication, and password-required and
passwordless outcomes without a console.

Run each Pester suite in its own Windows PowerShell 5.1 process. The setup
fixtures simulate SSH and package changes. The final run had zero failures and
skips across these suites.

| Suite | Passed |
| --- | ---: |
| Quick Docker Setup Pester | 14 |
| Quick Docker Setup worker | 9 |
| T23 Docker diagnostics Pester | 15 |
| T23 Docker worker with native Docker CLI fixture | 12 |
| UI Menu | 24 |
| SSH Authentication Integration | 20 |
| Remote Log | 24 |
| Server Security Audit | 10 |
| Remote Service Action | 11 |
| SSH Config | 14 |

```powershell
foreach ($suite in @(
    'SSH/Remote/RemoteDockerSetup.Tests.ps1'
    'SSH/Remote/RemoteDocker.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'SSH/Remote/RemoteServiceAction.Tests.ps1'
    'SSH/Config'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
python -B tests/SSH/Remote/RemoteDockerSetupWorker.Tests.py src/SSH/Remote/Docker/RemoteDockerSetup.py
$env:DEVOPS_T23_NATIVE_DOCKER = '1'
try {
    python -B tests/SSH/Remote/RemoteDockerWorker.Tests.py src/SSH/Remote/Docker/RemoteDocker.py
}
finally { Remove-Item Env:DEVOPS_T23_NATIVE_DOCKER }
```

On 2026-12-03, the read-only preview on `ubuntu-dev` reached the `INSTALL`
confirmation and showed five versioned packages. A scripted Enter cancelled
the action. Live package installation and post-install verification remain
pending on an explicitly approved disposable Ubuntu VM.
See the [manual checks](../user/remote-docker.md#live-verification).

## T22 File Transfer verification

On 2026-12-01, the project owner confirmed live Ubuntu acceptance. Upload and
download succeeded, SHA-256 hashes matched, and declining an overwrite
preserved the original destination. See the [live acceptance procedure](../user/file-transfer.md#live-acceptance).
An independent run through `Start-DevOpsCLI` over SSH to `ubuntu-dev` also
passed all three checks with scripted menu input and disposable files.

Run the focused suites in separate Windows PowerShell 5.1 processes with Pester
3.4.0. T22 passed 14 checks and the five existing suites passed 91 checks, with
zero failures and skips. They cover menu routing, selection and authentication
regressions, literal paths, overwrite refusal, ownership and cleanup, and
Windows publication. Windows OpenSSH 9.5p2 accepted the transfer options.

```powershell
foreach ($suite in @(
    'SSH/Remote/RemoteFileTransfer.Tests.ps1'
    'UI/Menu.Tests.ps1'
    'SSH/Agent/SSHAuthentication.Integration.Tests.ps1'
    'SSH/Remote/RemoteLog.Tests.ps1'
    'SSH/Remote/RemoteServerSecurity.Tests.ps1'
    'SSH/Config'
)) {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
    if ($LASTEXITCODE) { throw "Suite failed: $suite" }
}
wsl.exe -d Ubuntu --exec python3 -B tests/SSH/Remote/RemoteFileTransferWorker.Tests.py src/SSH/Remote/FileTransfer/RemoteFileTransfer.py
```

The optional Windows-to-WSL fixture passed through `Start-DevOpsCLI`, routing
Quick upload and individual Download and Upload actions. It substitutes WSL
for the SSH executable boundary. All three SHA-256 hashes matched and the
declined replacement preserved the Ubuntu destination. The seven Python
worker fixtures passed on WSL Ubuntu. They cover upload
interruption, a destination appearing before publication, cleanup and Ubuntu
filesystem error results. In a shell with WSL access, run the optional fixture
alongside the isolated T22 suite:

```powershell
$env:DEVOPS_T22_WSL = '1'
try {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command 'Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/RemoteFileTransfer.Tests.ps1 -EnableExit'
}
finally { Remove-Item Env:DEVOPS_T22_WSL }
```

The recursive run returned 6 passed and 19 failed before T22. With T22 it
returned 6 passed and 20 failed, adding a discovery failure for the new suite
after Pester's existing state error. See [the recursive command](#pester-340-commands).

## T20 verification (2026-11-30)

The project owner confirmed manual acceptance of the implemented audit
actions after the sudo retry was added on 2026-11-30.
The listener inventory action reports `UNAVAILABLE` pending a
port-independent mode in the T19 collector.

Windows PowerShell 5.1.26100.9818 and Pester 3.4.0 passed the following
isolated suites. Every row has zero failures and zero skips.

| Suite under `tests/` | Passed |
| --- | ---: |
| SSH/Remote/RemoteServerSecurity.Tests.ps1 | 10 |
| SSH/Remote/RemoteLog.Tests.ps1 | 23 |
| SSH/Remote/RemoteServerHealth.Tests.ps1 | 9 |
| SSH/Remote/RemoteProcess.Tests.ps1 | 15 |
| SSH/Remote/RemoteServiceAction.Tests.ps1 | 11 |
| SSH/Agent/SSHAuthentication.Integration.Tests.ps1 | 20 |
| SSH/Agent/SSHAgent.Tests.ps1 | 47 |
| SSH/Config | 14 |
| SSH/Setup/SSHQuickSetup.Tests.ps1 | 32 |
| SSH/Key/SSHKey.Tests.ps1 | 19 |
| SSH/InstallPublicKey.Tests.ps1 | 25 |
| UI/Menu.Tests.ps1 | 24 |

From the repository root, substitute each suite table value for `$suite`.
The recursive command produced 6 passed and 17 failed on the clean starting
tree and 6 passed and 18 failed on the T20 feature branch. The additional
discovery failure occurs when the T20 file is reached after Pester's known
state error. The legacy imports also still fail. The isolated T20 suite passed, as did nine
Python worker fixtures. All 53 PowerShell scripts parsed.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/$suite -EnableExit"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
python tests/SSH/Remote/RemoteServerSecurityWorker.Tests.py src/SSH/Remote/ServerSecurity/RemoteServerSecurity.py
& 'C:/Program Files/Git/bin/bash.exe' -n src/SSH/Remote/Logs/RemoteLogInspection.sh
git diff --check
```

The earlier agent-run `Test-SSHConnection -Alias ubuntu-dev -TimeoutSeconds 5`
probe timed out. The project owner's later manual acceptance is recorded above.
The local smoke test substituted `wsl.exe -d Ubuntu --exec bash -c $Command`
at the SSH boundary and ran the payloads from all five action selections,
using `/tmp` as the known directory. The identity and directory checks
passed. The journal query observed zero matching SSH failures in its
verified scope. UFW and sshd tooling were unavailable on WSL, and the
listener action reported its dependency gap. The combined result was
`PARTIAL`. The Pester menu test exercised all five routes through
`Start-DevOpsCLI`, profile selection, cancellation and empty profiles.
The follow-up fixtures cover approving and declining sudo, retrying only the
eligible reads on the selected alias, keeping the initial report visible, and
running the fixed firewall command through the existing sudo prompt transport.

## T19 verification

T19 is **COMPLETE — VERIFIED**. The project owner confirmed manual verification.

Windows PowerShell 5.1 and Pester 3.4.0 passed 8 focused T19 checks and 239
existing isolated checks. The focused suite runs 7 Python fixtures for route
and listener parsing, resolver and TCP outcomes, partial collection, and
missing or restricted tools.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/RemoteNetworkDiagnostics.Tests.ps1 -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
python tests/SSH/Remote/RemoteNetworkDiagnosticsWorker.Tests.py src/SSH/Remote/NetworkDiagnostics/RemoteNetworkDiagnostics.py
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
```

The recursive run reported 6 passed and 18 failed, compared with 6 passed
and 17 failed on the unchanged branch. The extra discovery failure names the
new T19 suite, which passes in its own process. Two earlier agent-run TCP
probes to the saved `ubuntu-dev` profile timed out. The project owner
subsequently confirmed manual verification.

The Windows console harness ran all five actions against the real T19 payload
in local WSL Ubuntu with two fixture profiles and temporary loopback listeners.
It checked Quick with and without an endpoint, successful hostname resolution,
IPv6 TCP connectivity, both listener families, and profile cancellation and
empty-profile handling without dispatch. A separate loopback run observed a
refused connection and a verified listener snapshot with no match.

## T18 verification

T18 is **COMPLETE — VERIFIED**. The project owner confirmed manual
verification on 2026-11-30.

Windows PowerShell 5.1 and Pester 3.4.0 passed 9 focused T18 checks and 230
existing isolated checks. The focused suite runs 6 additional Python worker
fixtures for Linux counter parsing, zero and missing swap, mount paths with
spaces, filesystem capacity, and inode reporting.

The recursive run reported 6 passed and 17 failed, compared with 6 passed and
16 failed on the untouched branch. The only added discovery failure is the
T18 test file, which passes when run in its own process.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Remote/RemoteServerHealth.Tests.ps1 -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
python tests/SSH/Remote/RemoteServerHealthWorker.Tests.py src/SSH/Remote/ServerHealth/RemoteServerHealth.py
```

Local WSL Ubuntu ran the same Bash and Python payloads and returned usable
results for all four actions through the Windows console menus. The harness
substituted WSL for the SSH transport and used two fixture profiles. It
verified arrow and numeric profile selection, cancellation, and an empty list
without dispatch. T14's identity and logical CPU count matched Quick Health
Check. Two earlier agent-run TCP probes to `ubuntu-dev` timed out. The project
owner subsequently confirmed manual verification.

## T17 verification (2026-11-29)

T17 is **COMPLETE — VERIFIED**. The owner confirmed all Ubuntu manual checks passed on 2026-11-29. Windows PowerShell 5.1 /
Pester 3.4.0: 15 new Pester checks plus 18 Python worker fixtures passed; 205
existing isolated checks passed. Recursive discovery remains broken (6 passed,
16 failed). The earlier agent-run ubuntu-dev connection timed out; subsequent manual acceptance was confirmed by the owner. See the [T17 report](../T17-REMOTE-PROCESS-MANAGEMENT.md)
for exact commands, scope, safe-stop prerequisites and owner-confirmed Ubuntu acceptance.

## T16 verification (2026-11-28)

In Windows PowerShell 5.1 and Pester 3.4.0, T16's 22 tests and 183 existing
feature tests passed in isolation. The recursive suite still encounters the
known discovery failures. See the [T16 report](../T16-REMOTE-LOG-MANAGEMENT.md)
for exact commands, counts, and the Ubuntu acceptance checklist. On 2026-11-29,
the project owner confirmed manual acceptance on Ubuntu. T16 is
**COMPLETE — VERIFIED**.

## T15b verification (2026-11-28)

At the time of this run, manual acceptance was pending. The project owner
subsequently accepted SSH Agent Management. [Roadmap](../ROADMAP.md)

Windows PowerShell 5.1.26100.9818,
Pester 3.4.0: agent unit tests 47/0, authentication integration 18/0, menu 17/0,
Quick Setup 32/0, config 14/0, key 19/0, installer 25/0, T15 service 11/0
(passed/failed; all zero skipped). The 183 isolated passing assertions include
new T14 collector output fixtures. These suites use fixtures for passphrase,
UAC, and Ubuntu checks.

Whole-repo invocation remains broken: 6 passed / 14 failed after nested discovery
corrupts Pester state. An untouched HEAD archive reproduces 6 passed / 12 failed
before the two new suites existed; these counts do not represent feature coverage.
See the [exact commands, audit and checklist](../T15b-SSH-AGENT-MANAGEMENT.md).

[Developer guide](README.md)

## T14 completion and verification

| Task | Status |
| --- | --- |
| T14.1 — Remote SSH Command Execution | COMPLETE — VERIFIED |
| T14.2 — Remote System Information | COMPLETE — VERIFIED |
| T14.3 — CLI Menu Integration | COMPLETE — VERIFIED |
| T14 Overall | COMPLETE — VERIFIED |

The project owner reported successful manual verification on Windows PowerShell
5.1 with Windows OpenSSH connecting to Ubuntu, using configured aliases, custom
identity files, and interactive passphrase prompts without requiring SSH Agent.
This covers remote command execution, structured system information retrieved
through one SSH execution, and main menu option **5** with readable sections,
error handling, and return to the menu. This is the owner's previously reported
verification; Codex did not independently execute those live manual tests.

During documentation finalization on 2026-11-18, Codex reviewed the three
`src/SSH/Remote` functions and `devops.ps1` against the documented parameters,
commands, paths, output fields, and menu flow. Documentation checks cover
Markdown links/heading targets, PowerShell example syntax, and comparison of
non-documentation file hashes with the starting working tree. These are static
checks, not renewed SSH acceptance or evidence of a green full Pester suite.

Documentation checks passed: 20 Markdown files with 114 relative links and
heading targets; 59 PowerShell blocks parsed with Windows PowerShell
5.1.26100.9711; five T14 example calls checked against source parameter names;
balanced fenced blocks; and `git diff --check`. All 35 non-documentation files
matched their starting SHA-256 hashes, including the owner's existing source and
test changes. No application source, tests, SSH configuration, or keys were edited;
no dependencies were added, and no commit or push was performed.

Current source limits are documented rather than changed: `TimeoutSeconds` is
unused (SSH connection timeout is fixed at five seconds), and native stderr under
Windows PowerShell 5.1 `ErrorActionPreference=Stop` can throw before a structured
failure result is returned. `nproc` reports CPUs available to the remote process,
which can differ from the host's total logical CPU count under restrictions.
See the [T14 function reference](ssh-module.md#invoke-sshcommand).

The following existing scripts are interactive manual helpers, not Pester suites:

| Path | Purpose |
| --- | --- |
| `tests/SSH/Remote/Test-SSHCommand.ps1.ps1` | Prompt for an alias; run hostname, kernel, and uptime in one command and check three output lines; doubled extension is the actual filename |
| `tests/SSH/Remote/Test-RemoteSystemInfo.ps1` | Load the command/collector functions, prompt for an alias, display collected data |
| `tests/SSH/Remote/Show-RemoteSystemInfo.ps1` | Standalone manual display script, distinct from the production presentation function |

These helpers contact a real server and were not run during this documentation
task. Historical results below retain their original scope; earlier statements
about unverified live SSH do not override the owner's T14 verification. No T15
implementation was introduced.

## T13 terminal UI verification

Executed on 2026-11-16 with Windows PowerShell 5.1.26100.9711 and Pester 3.4.0,
in fresh processes for each isolated suite:

| Invocation | Passed | Failed | Skipped |
| --- | --- | --- | --- |
| `tests/UI/Menu.Tests.ps1` | 17 | 0 | 0 |
| `tests/SSH/Setup/SSHQuickSetup.Tests.ps1` | 32 | 0 | 0 |
| `tests/SSH/Config` | 14 | 0 | 0 |
| `tests/SSH/Key/SSHKey.Tests.ps1` | 19 | 0 | 0 |
| `tests/SSH/InstallPublicKey.Tests.ps1` | 25 | 0 | 0 |

These isolated runs cover 107 passing tests. The full `tests` run still fails
in existing recursive discovery/nested Pester state and deleted flat-file
imports; later suites cannot reliably run in that contaminated session. One
full run reported 6 passed/11 failed; a quiet run stopped in Pester failure
formatting without a usable result. Neither is the total intended coverage.
No legacy tests were rewritten as part of UI modernization.

All 27 project PowerShell scripts parse with the 5.1 parser. `git diff --check`
passes. New key-mapping tests exercise wraparound, Enter, every numeric shortcut,
invalid keys, Back/Exit, empty/single-item boundaries, and menus over nine items.
Handler tests mock SSH operations, including explicit remote-write confirmation.
Child-process tests verify redirected-menu rejection and preservation of direct
setup dispatch, cancellation and exit codes 0/1/2. Setup tests additionally
exercise the interactive key menus without touching a real console or server.

Run UI tests in a fresh reviewed PowerShell process (process-only policy
override, subject to organizational policy):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/UI/Menu.Tests.ps1 -PassThru"
```

Run the setup suite the same way with `./tests/SSH/Setup/SSHQuickSetup.Tests.ps1`.
Menu mapping is pure; rendering and physical keys require the
[manual keyboard checklist](../user/getting-started.md#manual-keyboard-verification).
Interactive rendering, physical keys, resizing, Ctrl+C restoration, live SSH,
and real key generation were **not manually verified** during T13.

## T12 Quick Setup verification

Executed on 2026-11-15 with Windows PowerShell 5.1 and Pester 3.4.0,
using fresh processes for isolated suites:

| Invocation | Passed | Failed | Skipped | Total |
| --- | --- | --- | --- | --- |
| `tests/SSH/Setup/SSHQuickSetup.Tests.ps1` | 29 | 0 | 0 | 29 |
| `tests/SSH/Config` | 14 | 0 | 0 | 14 |
| `tests/SSH/Key/SSHKey.Tests.ps1` | 19 | 0 | 0 | 19 |
| `tests/SSH/InstallPublicKey.Tests.ps1` | 25 | 0 | 0 | 25 |
| Legacy `SSH.Tests.ps1` and `RemoteInstall.Tests.ps1` | 0 | 2 | 0 | 2 |
| Full `tests` invocation | 6 | 10 | 0 | 16 |

The full invocation is still broken by existing nested test discovery and deleted
flat-file imports; its totals do not represent every intended test. Isolated
feature suites pass 87 tests. The two legacy discovery failures refer to deleted
`SSHDetection.ps1` and `SSHKeyInstall.ps1`. These unrelated tests were not rewritten.

Quick Setup tests mock all network and key/config mutation boundaries, substitute
a TestDrive home in in-memory functions, and use Pester 3 assertions and mock
scopes. A native executable recorder checks Windows argument boundaries and
exit handling; its expected permission-denied diagnostic is simulated. Child
processes verify real command cancellation (exit 2) and launcher dispatch with a
stub wizard for success/failure (exits 0/1). Menu tests exercise all four choices.
The installer adds an argv test for its optional interactive authentication mode.

The 5.1 parser accepted all 24 source/test/entry scripts. All 97 relative file
links and Markdown heading targets resolved, 52 documentation PowerShell blocks parsed, and `git diff --check`
passed. No live Ubuntu login, real key generation, or passphrase/agent acceptance
was performed. Follow the [manual acceptance steps](../user/ssh-quick-setup.md#manual-end-to-end-acceptance)
before treating the feature as live verified. This task remains
**PARTIAL — VERIFICATION REQUIRED**.

## Pester 3.4.0 commands

Run from the checkout root in Windows PowerShell 5.1. Select the installed
version explicitly; Pester 5 discovery/lifecycle syntax is different.

```powershell
Import-Module Pester -RequiredVersion 3.4.0
$r = Invoke-Pester -Script ./tests -PassThru
$r | Select-Object TotalCount, PassedCount, FailedCount, SkippedCount
```

The recursive run includes legacy suites with imports of deleted SSH scripts.
Run a single file in a fresh PowerShell process for isolated results:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script ./tests/SSH/Key/SSHKey.Tests.ps1 -PassThru | Select-Object TotalCount,PassedCount,FailedCount,SkippedCount"
```

The bypass is process-only and appropriate only for a reviewed checkout where
organizational policy permits it. To run the other current feature suites:

```powershell
Import-Module Pester -RequiredVersion 3.4.0
Invoke-Pester -Script ./tests/SSH/Config -PassThru
Invoke-Pester -Script ./tests/SSH/InstallPublicKey.Tests.ps1 -PassThru
```

Each independent installer-suite invocation should use a fresh PowerShell
process: it compiles a named native test recorder type with `Add-Type`.
To signal failure to a script runner, explicitly inspect `FailedCount` and exit
nonzero in that runner. The normal interactive app process is not a test runner.

## Existing test architecture

| Location | Coverage and isolation |
| --- | --- |
| `tests/Common/Common.Tests.ps1` | Legacy input validation and input trimming; mocks Read-Host |
| `tests/Common/Structure.Tests.ps1` | Parse all scripts, then recursively load source definitions and check function help from another directory |
| `tests/SSH/Config/SSHConfig.Tests.ps1` | File structure, syntax, definitions, source-level backup/ShouldProcess contracts |
| `tests/SSH/Config/SSHConfig.Integration.Tests.ps1` | Real create/read/update/delete against test-only HOME substitutions; real `ssh -F <fixture> -G`, no login |
| `tests/SSH/Key/SSHKey.Tests.ps1` | Structure, syntax, definitions, missing-file cases and overwrite refusal using TestDrive |
| `tests/SSH/InstallPublicKey.Tests.ps1` | Native argv/exit/stderr recorder, real public-only key validation, actual shell script in isolated HOME |
| `tests/SSH/SSH.Tests.ps1` | Legacy flat-file imports/API tests; currently references deleted scripts |
| `tests/SSH/RemoteInstall.Tests.ps1` | Legacy local POSIX installer test; currently imports deleted `SSHKeyInstall.ps1` |

The config integration test rewrites `$HOME` references in in-memory function
copies to a test-owned variable, refuses alternative home lookups, and never
edits production source. The installed public-key tests redirect executable
discovery to a small compiled recorder for `ssh`; no SSH server is contacted.
The shell fixtures live below `tests` and cleanup verifies the resolved absolute
path before recursive deletion.

The SSH key regression suite lives at `tests/SSH/Key/SSHKey.Tests.ps1`.
The former copy under `src` was identical and caused nested Pester discovery
when the structure test loaded the source tree.

The local shell tests use Git Bash on Windows when installed at its expected
path; otherwise their POSIX cases skip. The executable recorder is specific to
Windows PowerShell/.NET Framework. Git Bash execution is neither live SSH
verification nor proof of Linux ownership/mode enforcement.

## Writing compatible tests

Use `Describe`, `Context`, `It`, `BeforeEach`, `AfterEach`, `Mock`, and Pester 3
assertion syntax such as `Should Be` and `Should Throw`. Avoid Pester 5-only
containers, configuration objects, discovery semantics, or assertion syntax.
Use a unique TestDrive path when tests in one Describe might share files.

Example pattern for a new test file (the file must reside under `tests` for the
source-relative path below):

```powershell
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'src/SSH/Connection/Test-SSHConnection.ps1')
Describe 'Connection configuration failure' {
    BeforeEach {
        Mock Get-Command { [pscustomobject]@{ Source = 'Invoke-TestSSH' } }
        function Invoke-TestSSH { $global:LASTEXITCODE = 255 }
    }
    It 'throws when effective config cannot be read' {
        { Test-SSHConnection -Alias fixture } | Should Throw
    }
}
```

Mock/fake external calls before a write or network boundary. A fake native
command must set `LASTEXITCODE`; throwing alone does not simulate a native exit.
Filter mocks by parameter when unrelated commands need real behavior, and
consider Pester 3's mock lifetime. For quoting changes, a PowerShell mock only
shows pre-native arguments; retain the real executable argument-recorder test.

Never use the developer's real `$HOME/.ssh` as a fixture, derive a real private
key in an automated test, or install a key on Ubuntu by default. Do not redefine
the automatic `$HOME` variable. Give disposable key-generation tests their own
directory and explicit noninteractive native fixture handling; do not let a
test wait for a real passphrase prompt.

## Observed results

Executed during T11 on 2026-11-14 with Windows PowerShell 5.1 and Pester 3.4.0:

| Invocation | Passed | Failed | Skipped | Total |
| --- | --- | --- | --- | --- |
| Full `./tests` invocation | 6 | 9 | 0 | 15 |
| Isolated `./tests/SSH/Config` | 14 | 0 | 0 | 14 |
| Isolated `./tests/SSH/Key/SSHKey.Tests.ps1` | 19 | 0 | 0 | 19 |
| Isolated `./tests/SSH/InstallPublicKey.Tests.ps1` | 24 | 0 | 0 | 24 |

The full-run total is **not** a count of every intended assertion. A nested
Describe error in the structure test corrupts Pester's remaining lifecycle;
subsequent failures include EnterDescribe/EnterTest and ConvertTo-FailureLines.
The two legacy SSH files also fail to import deleted flat source paths. Even
after isolating the misplaced test, old API/help expectations need review.
Do not add up isolated results and call the full suite green.

Menu navigation was separately smoke-tested in a child process with inputs
`1,0,2,0,3,0,0`, reaching every submenu, returning, and exiting with code 0.
No write action was selected. Test/source/launcher hashes are checked against
the documentation-task baseline to detect unintended changes.

PowerShell 7, live Ubuntu, real key generation with passphrases, and real
network/authentication acceptance were not executed in T11. Use the
[user key-login check](../user/ssh-key-management.md#verify-key-based-login)
and [historical installer's manual acceptance commands](../T09.4-SSH-PUBLIC-KEY-INSTALL.md#manual-ubuntu-acceptance)
only against an explicitly authorized account. Documentation changes do not
resolve the existing failing test architecture.

T11 documentation checks passed: 18 Markdown files, 84 relative links (including
heading targets), 48 PowerShell blocks parsed by the 5.1 parser, and 27 example
calls checked against source parameter names. All ten reference functions exist;
their signatures/defaults, menu choices, and source paths were reviewed against
the implementation. The documentation scan found no private-key blocks, common
credential patterns, or copied machine-specific paths. SHA-256 comparison of
23 source/test/launcher files found no changes from the task's starting tree.
Documentation write examples were syntax-checked, not executed against real
SSH files or a server. External web availability and Mermaid rendering were not
tested; internal links and diagram structure were reviewed locally.
