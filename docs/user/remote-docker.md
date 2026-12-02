# Remote Docker Management

Open **14. Docker Management** from the main menu with the arrow keys and
Enter. Each action uses a saved SSH profile and displays its alias. Press Esc
or **0** to go back or cancel a selection.

| Action | What it reports |
| --- | --- |
| 1. Quick Docker Health Check | Docker CLI, Compose, and daemon access in one SSH call, followed by counts of all, running, and unhealthy containers when the daemon is accessible |
| 2. Check Docker & Compose | Separate findings for the Docker CLI version, Compose plugin version, and the SSH user's access to the configured daemon |
| 3. List Containers | Running and stopped containers with name or ID, image, state, and health |
| 4. Inspect Container | Choose a container from the list to see its image, state, health, and reported published port bindings |
| 5. Quick Docker Setup | Preview and approve a fresh Docker Engine and Compose installation on an eligible Ubuntu server |

The checks run under the selected SSH user's permissions and use the Docker
context available to that user. They require the standard Ubuntu `python3`
(3.7 or later), Bash, `base64`, and `timeout` tools. Actions 1–4 are
read-only.

An absent CLI or Compose plugin reports `UNAVAILABLE`. Denied daemon access
reports `RESTRICTED`. A daemon connection failure has a separate explanation.
The Quick check preserves version findings and marks the container check
`SKIPPED` when it cannot verify daemon access. A successful query with no
containers reports `EMPTY`.

After a verified permission denial on the default context's Ubuntu Docker
socket (`/var/run/docker.sock`), the menu offers one read-only sudo retry for
the action. Press Enter to decline or enter **y** to approve. Ubuntu may prompt
for your sudo password in the SSH terminal. Cancel a remote prompt with
Ctrl+C. The report keeps **SSH user access: RESTRICTED** and shows the
privileged diagnostic separately. If the context or socket cannot be
matched, the menu explains that it could not verify the original daemon.
For inspection, approval covers the container picker and the selected
container if both reads are denied on the same socket.

Health can be healthy, unhealthy, starting, unconfigured, or unavailable. A
stopped container with a configured check may have no current health status.
When Docker cannot supply all health details, the list keeps the rows it found
and reports `PARTIAL`. Inspection reports active port bindings supplied by
Docker. If the selected container disappears before the inspection query, the
action reports it as unavailable and returns to the menu.

## Quick Docker Setup

Open **14 > 5** and select the saved server. Setup first runs the Docker and
Compose checks and inspects Ubuntu, APT, Docker-related packages, and repository
configuration. A complete existing installation is reported and preserved.
Conflicting packages, incomplete installs, daemon configuration, foreign Docker
repositories, and unfinished dpkg operations require review.

The setup supports Ubuntu 22.04, 24.04, 26.04, and 26.10 on amd64, armhf,
arm64, s390x, and ppc64el. The host needs systemd, standard APT paths, working
configured repositories, and access to Docker's HTTPS repository. Approval
requires an account authorized for the setup's remote sudo command.
[Docker's Ubuntu installation instructions](https://docs.docker.com/engine/install/ubuntu/)

The preview resolves exact versions of Docker Engine, the Docker CLI,
containerd, Buildx, Compose, and required dependencies using temporary APT
metadata. It shows the target, the signing key and source paths, and the
expected APT and service changes. Type **INSTALL** to approve, or press Enter
to cancel. Ubuntu handles the sudo prompt in the SSH terminal. Password input
is hidden. Once the approved command starts, the console shows setup and APT
progress. Package scripts
can enable and start Docker and containerd, create the docker group, and set up
Docker networking and firewall rules. Setup leaves existing user memberships
as configured.

The preview runs without sudo. After approval, Ubuntu can reuse a valid sudo
session or run an authorized passwordless command. If authentication is
required and the SSH session cannot prompt, rerun the action from an
interactive PowerShell console with a profile that permits a remote TTY.
Sudo policy denial and failed authentication are reported separately.

Setup records the completed steps if a later step fails. A rerun rechecks the
host and can reuse its matching key and source after an interrupted repository
setup. A changed package plan or partial Docker installation stops for review.

After installation, T23 checks versions and local daemon access as the selected
SSH user. The menu can show **Installation: SUCCESS** and **SSH user access:
RESTRICTED** together. If you approve the separate read-only sudo diagnostic,
the original user-access result stays visible and readiness stays unverified
until an ordinary check succeeds. Setup does not pull images or create test
containers.

## Live verification

On a saved host without Docker, use **14 > 1** and select the host. Expect
`[UNAVAILABLE] Docker CLI`, skipped dependent checks, and a clean return.
On a Docker-enabled test host, use **14 > 1** and **14 > 2** to compare the
version and daemon findings. Use **14 > 3** and **14 > 4** with existing
containers to verify the list, health values, and published ports. On an empty
daemon, both container actions should report `EMPTY`.

On an account that already receives a socket permission denial, use **14 > 2**
and press Enter at the retry prompt. Run the action again and approve the
retry to check the separate privileged result. Repeat and cancel the remote
sudo prompt if the host requires a password. Keep the account and socket
permissions as configured.

Live T23a installation verification is pending. On an explicitly approved
disposable Ubuntu VM, first cancel the setup and check that the source, key,
and package state are unchanged. Then approve a fresh plan, check the separate
installation and daemon access results, and reopen the action to verify it
reports the existing installation.

[Developer interface and test results](../developer/testing.md#t23-docker-management)
