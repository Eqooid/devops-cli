# Quick Deploy with Docker Compose

From the main menu, open **16 → Deployment Management → 3 → Quick Deploy**
and choose **Enter Deployment Details** to select a saved Ubuntu SSH alias and
enter a deployment configuration. Choose **Use Saved Profile** to start from
previously saved deployment inputs. Keep the target directory, project
name and existing service names when selecting the next release. An update that
reuses the current host port keeps the current published IPv4 address. A
different port must be free. The selected account needs access to the local Docker
socket and Docker Compose tooling. Quick Deploy reuses a verified cached image,
builds from a configured context, or pulls a missing registry image on Ubuntu.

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
view, edit, or delete profiles. **Edit Profile** can add or replace the local
context, Dockerfile and build arguments. Press Enter to keep a saved value.
Type `-` at the context prompt to remove the build settings, or at the
arguments prompt to clear the saved arguments. Edits require explicit save
confirmation. One-run overrides only persist if you choose to save them.
Deletion shows the profile and its target before asking for confirmation.
Deletion removes the local profile record only.

Profiles are stored in `$HOME\.devops-cli\deployment-profiles.json`, a
versioned JSON file local to the Windows account. The file stores the absolute
local Compose path so the profile works from other directories after restarting
the CLI. It stores deployment inputs such as the expected version response
body. Use a response that contains no secrets. SSH and sudo passwords, SSH
passphrases, registry credentials, environment file contents, and deployment
results are excluded from the profile format. Saved build inputs contain
only the absolute context path, relative Dockerfile and optional non-secret
arguments. Earlier profiles work without these fields.

## Prepare the Compose file

On Windows, install Python 3.11 or later, PyYAML (`python -m pip install PyYAML`)
and the Docker Compose v2 client. Folder discovery and `docker compose config`
run locally and work with the Windows Docker daemon stopped.

At **Local Compose project folder or file**, paste a Windows path. Spaces and
matching surrounding quotes are supported. Folder discovery checks the
immediate directory for standard, versioned and custom YAML entry files.
Choose the exact file in the selector when several appear. A single file is
used for each run. Quick Deploy reads `.env` beside the selected Compose file
for interpolation. Automatic override merging stays disabled. You can enter
an explicit path to a custom file in a subfolder.
Saving a profile records the resolved filename.

Use a UTF-8 file up to 64 KiB with long-running services and fixed IPv4 TCP port
mappings. Choose the published port for HTTP verification when the service
has several. Use `127.0.0.1` for a loopback-only binding or `0.0.0.0` for all IPv4
interfaces. Supply a repository with an explicit tag other than `latest`, or a
repository and SHA-256 digest. Quick Deploy verifies the exact local image ID.

```yaml
services:
  web:
    image: example/demo:${VERSION:-v1}
    ports:
      - "127.0.0.1:${HTTP_PORT:-8080}:8080"
```

Quick Deploy reads the service, image, port bindings, and compatible build
settings from the effective Compose configuration. Short and mapping forms
of `build` are supported. The context must be within the selected file's
directory, and the Dockerfile must be within that context. For build-only
services, enter an explicit release tag. The runtime configuration contains
that same tag. The remote build remains subject to image inspection and approval.

The service can specify a command, entrypoint, working directory, restart
policy, environment, healthcheck, `shm_size`, and `pull_policy: never`.
Quick Deploy accepts fixed container names if they are available on the daemon
or already belong to the expected service. Keep fixed names stable on updates.
A simple HTTP curl or wget healthcheck can suggest a path on the selected port.
A saved health path takes precedence. Supply a health path if it cannot be
inferred. Enter the expected response yourself for an optional version probe.

Use the project `.env` or Compose interpolation defaults for required values.
For credentials, put the value in `.env` and reference it in the service's
`environment`, for example `POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}`. The
preview shows the `.env` path and keeps environment values out of its display.
The resolved runtime Compose file and its backups contain the application
environment. Treat both as sensitive and restrict access to the deploy account.
Exclude `.env` from any build context using `.dockerignore`.

For an image with image-level `VOLUME` declarations, cover each destination
with a project-scoped named volume on every consuming service. Service-level
`env_file`, includes, YAML aliases, custom networks and external resources are
outside this workflow.

## Mount project files and persist application data

Declare storage in the selected Compose file. Quick Deploy derives the storage
plan for both menu entries and shows the consuming service, source, container
target and planned action before the single approval.

```yaml
services:
  web:
    image: example/demo:v1
    ports:
      - '127.0.0.1:8080:8080'
    volumes:
      - './server.js:/app/server.js:ro'
      - type: bind
        source: './public assets'
        target: /app/assets
        read_only: true
      - data:/app/data
volumes:
  data: {}
```

- **Bind files and directories.** Sources are relative to the selected Compose
  file's folder. Quote entries containing spaces. Quick Deploy transfers the
  reviewed tree, including empty directories, to the same relative path under
  the Ubuntu target. It disables implicit host-path creation. Paths use letters,
  digits, spaces, dots, underscores, hyphens, parentheses or `+`, with `/` as the
  separator. The total limit is 128 MiB and 4096 entries. Absolute paths,
  traversal, links, junctions, special files, overlapping bind sources and
  protected deployment paths are blocked. Multiple services can use the same
  source. Use directories containing only files intended for deployment. Keep
  credentials out of the selected inputs.
- **Updates.** Quick Deploy checks the staged file types and bytes before
  promotion and checks the active paths again before any changes. It recreates
  consumers of replaced bind files or directories and verifies that unchanged
  services keep their containers. An existing bind source keeps its file or
  directory type. An unowned existing destination blocks the update.
- **Named volumes.** Compose creates `<project>_<volume-key>` on the first
  deployment. Updates verify its Docker identity, Compose ownership and service
  attachments, then reuse it under the same project name. Keep the volume keys,
  targets and service attachments stable. You can add fresh named volumes for
  newly added services. Missing or conflicting volumes block
  the deploy. Quick Deploy sets `volume.nocopy: true` on reused mounts so a
  replacement image cannot populate an existing empty volume. The first update
  that adds this setting can recreate services that consume those volumes.
  External volumes, custom names, drivers, driver options,
  anonymous volumes and volume topology changes require a separate workflow.
- **Update backups.** The backup contains the previous active `compose.yaml`
  in the T23b archive and the old bind files and trees being replaced in `binds/`
  under the same backup ID. Quick Deploy independently compares both with the
  reviewed previous state before applying changes. Named-volume contents are
  outside Quick Deploy backup and restore. Backup Management verifies its
  Compose archive. Quick Deploy verifies the supplemental `binds/` tree.

## Deploy several services together

Select the project file through either Quick Deploy menu entry. Give every
service an explicit image tag or digest. Quick Deploy discovers the complete
project and groups builds by image reference. A service can use an image
built by another service. Multiple build definitions for the same tag must
agree on the context, Dockerfile and build arguments. Reused ports must
belong to the same service and retain the host address. Service removal,
changes to existing dependencies, Compose profiles and replicas are blocked.
An existing service can add a dependency on a newly added service.
Services can use the implicit default network and
required `depends_on` dependencies with `service_started` or `service_healthy`.

For each service with published ports, select one port and enter its required
HTTP health path and optional version check. If a service declares a Docker
health check, enter `-` at the HTTP health prompt to require Docker health
instead. This works for services such as PostgreSQL with TCP-only ports.
A service without published
ports receives running-container and image checks. Docker health is checked
when available. The preview lists each service, previous container, intended
image and build action. Approve once for the project. A verified backup of
the active configuration and replaced bind inputs gates updates. After apply, inspect the
per-service IDs and probe results. If the run reports partial or uncertain
state, inspect the active configuration, containers and backup before retrying.
The [two-release acceptance fixture](../T25-QUICK-DEPLOY.md#mount-free-fixture-for-t25c-acceptance)
changes only the API image.

## Build an image on Ubuntu

The build uses Docker Buildx on the verified Ubuntu Docker daemon. A cached
image needs no build settings. A build needs an explicit tag. A failed SSH,
sudo or Docker lookup blocks the run.

When a tag is confirmed missing and no build settings are configured, Quick Deploy
looks for `Dockerfile` beside the selected Compose file. If found, it uses that
folder as the build context and displays it for deployment approval. To use a
different context, declare it in Compose or edit the saved profile. The
Dockerfile path is relative to the context, such as `docker/demo.Dockerfile`.
Enter optional non-secret `NAME=value` arguments separated by spaces, such as
`APP_VERSION=v2`. Use a context containing only files meant for the build.
Exclude credentials and local metadata with `.dockerignore`. A
Dockerfile-specific ignore file such as `docker/demo.Dockerfile.dockerignore`
takes precedence. Keep the selected Dockerfile included. Excluded paths stay
on Windows. [Docker build context reference](https://docs.docker.com/build/concepts/context/)

The plan displays **PENDING BUILD**. After approval, Quick Deploy compares the
Ubuntu builder's result digests with the requested tag and pins the exact image
ID returned by the daemon. The same
deployment confirmation covers the upload, build, backup and Compose update.
Quick Deploy uses private staging outside the deployment directory and reports
unconfirmed cleanup. If preparation fails, the active Compose file and
running service are untouched. A completed build can leave its image in the
cache if a later deployment step fails.

An image-only service such as the Node bind-mount demo can use a registry image
without a Dockerfile. When the tag or digest is missing and no local build is
configured, the preview shows **PENDING PULL**. After the same deployment
approval, Quick Deploy pulls the reference on Ubuntu and verifies the returned
digest and local image ID before backup, staging or Compose apply. For a
private registry, Docker on the selected Ubuntu account needs registry access.

## Run the deployment

1. Select the local Compose file or folder, confirm the stable project name
   and canonical Ubuntu directory, and review the inferred service and image.
   Choose the probe port if prompted and enter or confirm the health path. The Ubuntu
   directory must be canonical and contain no commas. It must be absent or
   empty for a first deployment. Updates
   require a deploy-user-owned directory containing `compose.yaml` and a
   matching running project. Existing directories and files must be protected
   from other writers.
2. For a version check, enter a path such as `/version` and the exact expected
   response body. For the demo, enter the version path on both runs. Keep
   credentials out of probe paths. Paths support plain `/`-separated segments
   without query parameters.
3. Review the readiness findings, target, project, service, intended image
   and image action, binding, destination, private staging path, and backup
   plan before entering `y`. For a build, review the context, Dockerfile and
   arguments. Quick Deploy publishes a self-contained Compose document
   rendered from the selected file. Update detection uses the existing remote
   project and running service. The backup must match the previous active
   file's SHA-256 digest and the reviewed content of each bind input being
   replaced. Changes to reviewed inputs require a fresh review.
   Choosing `n` or returning from server selection ends the action before any
   deployment writes. On updates, the verified backup ID identifies the
   snapshot of the previous `compose.yaml` and any replaced bind inputs.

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
and version match result. The storage result confirms the actual container
mount targets and read-only flags. It reports named-volume reuse once the
same volume identity and attachment are confirmed. The HTTP checks establish
readiness from the target's loopback interface.

On failure, use the failed stage, last verified state, previous image ID, and
backup ID in the report to inspect the target. A disconnected session can leave
the new `compose.yaml` or bind inputs published while the workload state is
unconfirmed. Quick Deploy attempts a read-only observation and keeps the
backup and any unconfirmed staging path in the report. The target's
`.devops-quick-storage-pending` marker blocks another deployment after an
unconfirmed storage apply. Inspect the current configuration, mount sources,
containers, volumes and retained backup before resolving the marker and
retrying. When Quick Deploy confirms the storage and running containers but a
health or version probe fails, correct the probe or service and retry through
Quick Deploy. T26 covers the recovery workflow.

See the [T25 task and live acceptance steps](../T25-QUICK-DEPLOY.md).

## Verify profiles with the Nginx demo

1. Deploy Nginx v1 with service `demo` on `ubuntu-dev` and save the verified
   inputs as `quick-deploy-demo`. Use a disposable Ubuntu deployment directory
   and Compose project `quick-deploy-demo`. Configure `/health` and `/version`
   with expected response `v1`.
2. Close and reopen the CLI, then choose **Use Saved Profile** and select
   `quick-deploy-demo`.
3. Select `compose-v2.yaml` from the demo folder. Verify the inferred image
   `quick-deploy-demo:v2` and enter the expected version response `v2`. For the
   build path, start with healthy v1 at `/home/vboxuser/quick-deploy-demo`
   and the v2 tag absent. Select the local demo directory, its `Dockerfile`
   and `APP_VERSION=v2`.
4. Confirm the displayed **Update** with **PENDING BUILD**. Check that the CLI
   uploads the filtered context, builds and independently verifies the image,
   creates and verifies the required backup, updates service `demo` and
   reports passing `/health` and `/version` checks with version `v2`.
5. Skip saving, then use **Manage Deployment Profiles → View Profile** to
   check that the v1 inputs are still saved. Use **Edit Profile** to save an
   explicit change and reopen the profile to verify it persisted.
