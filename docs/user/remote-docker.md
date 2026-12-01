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

The checks run under the selected SSH user's permissions and use the Docker
context available to that user. They require the standard Ubuntu `python3`
(3.7 or later), Bash, `base64`, and `timeout` tools. Docker Management is
read-only. Docker installation is planned for T23a.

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

[Developer interface and test results](../developer/testing.md#t23-docker-management)
