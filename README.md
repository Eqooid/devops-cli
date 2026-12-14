# DevOps CLI

DevOps CLI is a keyboard-driven Windows PowerShell tool for managing Ubuntu
servers over SSH. It helps you set up SSH access, inspect server and Docker
health, transfer files, back up selected files, and deploy supported Docker
Compose projects to a single server.

## Get started from Windows

Use Windows PowerShell 5.1 with the OpenSSH Client tools `ssh` and `ssh-keygen`.
Have a reachable Ubuntu server with OpenSSH Server and an account you can
already sign in to. Git is needed for the clone below. You can also download
and extract the repository ZIP.

```powershell
git clone https://github.com/Eqooid/devops-cli.git
Set-Location .\devops-cli
Get-Command ssh, ssh-keygen -CommandType Application
.\devops.ps1
```

Use **Up/Down** and **Enter** to select menu entries. **Left/Right** turns
pages. Choose **SSH Quick Setup** to save an alias and verify key login, or
use **SSH Configuration** to save connection settings for an existing key.
Check a new host fingerprint through a trusted channel. Then choose
**SSH Connection → Connect to SSH server** and select the alias to log in.
SSH Agent is optional. [Installation and execution policy](docs/user/installation.md) · [SSH Quick Setup](docs/user/ssh-quick-setup.md)

## Quick Deploy

For deployment, Windows also needs Python 3.11+, PyYAML
(`python -m pip install PyYAML`), and the Docker Compose v2 client. Local
Compose discovery can run with the Windows Docker daemon stopped. Ubuntu
needs Python 3, Docker Engine with Compose v2, and an account that can access
the local Docker daemon directly or through the approved sudo flow. Buildx
is needed for image builds on Ubuntu. [Quick Docker Setup](docs/user/remote-docker.md#quick-docker-setup)

1. Open **Deployment Management → Quick Deploy → Enter Deployment Details**.
   Select the Ubuntu SSH alias and a local Compose file or project folder.
   If you already saved a deployment profile, choose **Use Saved Profile**
   and review its target and Compose source.
2. Confirm the Compose project, Ubuntu directory, and service checks. For
   updates, keep the same target, project name, and existing service names.
3. Review the readiness findings, images and any planned builds or pulls,
   ports, mounts, update backup, and rollback policy. Enter `y` to apply the
   reviewed plan.
4. Look for **Deployment verified** and review each service’s image, health,
   and any configured version check. For updates, keep the backup ID. If the
   outcome is unknown, use **Recheck** when offered before retrying.

[Quick Deploy guide](docs/user/quick-deploy.md) ·
[Rollback a deployment](docs/user/quick-deploy.md#roll-back-to-a-selected-release) ·
[Backup and recovery](docs/user/backup-recovery.md#quick-deploy-backups-and-database-recovery)

## v1.0.0 release candidate

Publication is pending. The candidate includes deployment profiles, image
reuse, builds and pulls on Ubuntu, per-service verification, selectable
rollback for eligible releases, and recovery after interrupted updates.
Quick Deploy supports single- and multi-service projects within its Compose
subset, including read-only project bind mounts and project-scoped named
volumes. PostgreSQL backup and restore are operator-run procedures.

[GitHub Actions run 49182133637](https://github.com/Eqooid/devops-cli/actions/runs/49182133637)
passed the Ubuntu and Windows jobs on `91b8a0a`. Earlier live runs verified a
healthy deployment and update, menu rollback after interruption, and deploy of
a corrected release. A separate PostgreSQL exercise checked data persistence
through a compatible update and logical restore of one database into an
isolated target. The owner reported completing the final Quick Deploy smoke
test. [Release verification](docs/developer/testing.md#v100-release-verification)

[User guide](docs/user/README.md) · [Developer guide](docs/developer/README.md) ·
[Testing and CI](docs/developer/testing.md#github-actions-ci) · [Roadmap](docs/ROADMAP.md)
