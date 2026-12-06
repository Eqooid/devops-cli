# Quick Deploy with Docker Compose

From the main menu, open **16 → Deployment Management → 3 → Quick Deploy**
and choose **Enter Deployment Details** to select a saved Ubuntu SSH alias and
enter a deployment configuration. Choose **Use Saved Profile** to start from
previously saved deployment inputs. Use the same target directory, project
name, and service name for the initial deployment and updates. An update that
reuses the current host port keeps the current published IPv4 address. A
different port must be free. The selected account needs ordinary access to the local Docker socket
and existing Docker Compose tooling. Load the intended prebuilt image into that
daemon in advance.

## Save and reuse deployment profiles

After Quick Deploy reports a verified deployment, enter **y** to save a new
profile and give it a unique name. After deploying with a saved profile,
enter **u** to update that profile, **n** to save under a new name, or press
**Enter** to skip saving.

The profile picker shows the name, SSH alias, and Compose project. Use the
arrow keys and Enter, or the numeric shortcuts shown in the menu. Review
each saved input. Press Enter to keep it or type a replacement for this run.
Type `-` at a configured version-path prompt to omit the version check.
Quick Deploy asks for a replacement if an SSH alias or local Compose file is
unavailable. The resolved inputs go through the same readiness checks and
deployment confirmation as manually entered inputs.

Use **16 → Deployment Management → 4 → Manage Deployment Profiles** to list,
view, edit, or delete profiles. Edits require explicit save confirmation.
Deletion shows the profile and its target before asking for confirmation.
Deletion removes the local profile record only.

Profiles are stored in `$HOME\.devops-cli\deployment-profiles.json`, a
versioned JSON file local to the Windows account. The file stores the absolute
local Compose path so the profile works from other directories after restarting
the CLI. It stores deployment inputs such as the expected version response
body. Use a response that contains no secrets. SSH and sudo passwords, SSH
passphrases, registry credentials, environment file contents, and deployment
results are excluded from the profile format.

## Prepare the Compose file

Use a UTF-8 file up to 64 KiB with one service and one fixed IPv4 TCP port
mapping. Use `127.0.0.1` for a loopback-only binding or `0.0.0.0` for all IPv4
interfaces. Supply a repository with an explicit tag other than `latest`, or a
repository and SHA-256 digest. Quick Deploy verifies the exact local image ID.

```yaml
services:
  web:
    image: example/demo:${VERSION:-v1}
    ports:
      - "127.0.0.1:${HTTP_PORT:-8080}:8080"
```

The supported file format uses two-space block indentation, short port syntax,
and optional `name`, `restart`, `pull_policy: never`, or an `environment`
mapping of plain or simply quoted scalar values. Compose resolves interpolation using a reduced shell
environment and defaults in the file. Quick Deploy disables `.env` loading.
Choose a self-contained stateless image with no declared `VOLUME` and an
entrypoint that starts the HTTP service. Auxiliary files, database migrations,
mounts, custom networks, external Compose resources, builds, and pulls are
outside this strategy.

## Run the deployment

1. Enter the local Compose path, canonical Ubuntu directory, project, service,
   intended image reference, and health path such as `/health`. The Ubuntu
   directory must be canonical and contain no commas. It must be absent or
   empty for a first deployment. Updates
   require a deploy-user-owned directory containing `compose.yaml` and a
   matching running project. Existing directories and files must be protected
   from other writers.
2. For a version check, enter a path such as `/version` and the exact expected
   response body. For the demo, enter the version path on both runs. Keep
   credentials out of probe paths. Paths support plain `/`-separated segments
   without query parameters.
3. Review the readiness findings, current and intended image, binding, file
   destination, private staging path, and backup plan before entering `y`.
   Choosing `n` or returning from server selection ends the action before any
   deployment writes. On updates, the verified backup ID identifies the
   snapshot of the previous `compose.yaml` in Backup Management.

If Ubuntu denies the SSH account access to the verified local Docker socket,
Quick Deploy offers **Retry Docker operations with sudo? [y/N]**. Enter `y` to
authorize Docker inspection, preflight, and verification in sudo mode for this
run. The same approval covers Compose execution if you separately confirm the
deployment. Ubuntu asks for your sudo password in the same Windows terminal as
the menu. The deployment confirmation appears in that terminal after preflight.
Quick Deploy reuses the authentication for the rest of the run. Use a console with
terminal input and output. The background SSH checks use batch authentication
while OpenSSH handles keyboard input, so the saved profile needs an available
SSH identity, which can be loaded in the optional agent. If the session closes
or Ubuntu requires fresh authentication, the report shows where the run stopped
and what it last verified. File transfer, backups, staging, and HTTP probes keep
the deploy account's ordinary permissions.

The probes run from Ubuntu at `127.0.0.1` on the approved published port. Health
requires an HTTP 2xx response. The optional version check requires HTTP 2xx and
an exact UTF-8 body match after trailing CR and LF are removed. Each probe
allows up to five attempts, with up to three seconds per request and one second
between failed attempts. The report shows the response status, attempt count,
and version match result. These checks establish readiness from the target's
loopback interface.

On failure, use the failed stage, last verified state, previous image ID, and
backup ID in the report to inspect the target. A disconnected session can leave
the new `compose.yaml` published while the workload state is unconfirmed. Quick
Deploy attempts a read-only observation and keeps the backup and any
unconfirmed staging path in the report. T26 covers the recovery workflow.

See the [T25 task and live acceptance steps](../T25-QUICK-DEPLOY.md).

## Verify profiles with the Nginx demo

1. Deploy Nginx v1 with service `demo` on `ubuntu-dev` and save the verified
   inputs as `quick-deploy-demo`. Use a disposable Ubuntu deployment directory
   and Compose project `quick-deploy-demo`. Configure `/health` and `/version`
   with expected response `v1`.
2. Close and reopen the CLI, then choose **Use Saved Profile** and select
   `quick-deploy-demo`.
3. Change only the local Compose file to `compose-v2.yaml`, the image to
   `quick-deploy-demo:v2`, and the expected version response to `v2`. Have the
   v2 image in the target Docker daemon before the run.
4. Confirm the displayed **Update**. Verify that Quick Deploy reports a
   verified backup and passing `/health` and `/version` checks.
5. Skip saving, then use **Manage Deployment Profiles → View Profile** to
   check that the v1 inputs are still saved. Use **Edit Profile** to save an
   explicit change and reopen the profile to verify it persisted.
