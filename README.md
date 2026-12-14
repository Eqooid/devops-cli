# DevOps CLI

A PowerShell menu application for managing OpenSSH aliases, connections, and
keys. It uses the installed OpenSSH tools and an existing Ubuntu account.

## Implemented features

- Deployment Management (main menu **16**) includes Quick Deploy for supported
  single- and multi-service Compose projects, verification and rollback, optional
  Ubuntu image builds, reusable deployment profiles, and the Ubuntu readiness gate.
  [Quick Deploy guide](docs/user/quick-deploy.md) · [Deployment Readiness guide](docs/user/deployment-readiness.md)
- Backup Management (main menu **15**) creates and verifies host-local backups
  of selected files and restores them to an isolated directory.
  [Backup Management guide](docs/user/backup-recovery.md)
- Docker Management (main menu **14**) checks Docker CLI and Compose versions,
  daemon access, and container state, health, and published ports through a saved
  SSH profile. Quick Docker Setup previews and installs Docker Engine and Compose
  on an eligible Ubuntu server after approval. [Docker Management guide](docs/user/remote-docker.md)

- File Transfer (main menu **13**) uploads or downloads one file through a saved
  SSH profile. Quick File Transfer guides both directions.
  [File Transfer guide](docs/user/file-transfer.md)

- Network Diagnostics (main menu **11**) shows Ubuntu interfaces, routes, system
  hostname resolution, single-endpoint TCP reachability, and local listeners.
  [Network Diagnostics guide](docs/user/network-diagnostics.md)

- Server Security Audit (main menu **12**): combined and
  individual read-only checks for UFW, SSH and deployment permissions.
  Listener inventory requires a port-independent collector.
  [Server Security Audit guide](docs/user/server-security-audit.md)

- Server Health (main menu **10**): on-demand Ubuntu identity, CPU utilization
  and load, RAM and swap, filesystem space, and inodes. See the
  [Server Health guide](docs/user/server-health.md).

- Process Management (main menu **9**): quick overview, list, literal search,
  PID inspection and confirmed single-process SIGTERM. See the
  [process guide](docs/user/remote-processes.md) for permissions and safe-stop prerequisites.

- Remote Log Management (main menu **8**) with a one-connection Quick Error Log
  Scan and bounded journal views, severity filters, and literal search.

- Optional SSH Agent Management, approved Windows service setup, custom identity
  loading, and shared authentication preparation across interactive SSH features.
- SSH Quick Setup: one guided command to configure, install, and verify key login.
- List, create, update, and delete simple SSH configuration entries.
- Back up configuration before updates and deletion; preview deletion.
- Check TCP reachability and open an interactive SSH session.
- Generate ED25519 keys, list public-key metadata, and validate key pairs.
- Install a public key through an existing alias while preserving authorized keys
  and detecting duplicate key material.
- Execute remote Linux commands through configured aliases and custom identity
  files, with interactive passphrase prompts and structured results.
- View remote hostname, OS, kernel, CPU, RAM, root disk usage, and uptime through
  one SSH execution using main menu **5 — Remote System Information**.

Remote package installation is limited to Quick Docker Setup.
General-purpose provisioning, key deletion, and automatic SSH server
configuration are outside the current feature set.

## Requirements and quick start

The verified client environment is Windows PowerShell 5.1 on Windows with `ssh`
and `ssh-keygen` in PATH. PowerShell 7 and Linux clients are not verified.
Ubuntu needs OpenSSH Server and an account you can already authenticate to.
SSH Agent is optional; SSH can prompt for a private-key passphrase directly.
Main menu **7** opens [SSH Agent Management](docs/user/ssh-agent-management.md).
See [installation](docs/user/installation.md) for server prerequisites.
Quick Deploy also needs Windows Python 3.11 or later, PyYAML, and Docker Compose
v2 for local Compose discovery. See the [Quick Deploy guide](docs/user/quick-deploy.md#prepare-the-compose-file)
for deployment requirements.

```powershell
git clone https://github.com/Eqooid/devops-cli.git
Set-Location ./devops-cli
$PSVersionTable.PSVersion
Get-Command ssh, ssh-keygen -CommandType Application
.\devops.ps1
```

You can also use `.\run.bat`; it launches Windows PowerShell and pauses on exit.
If execution policy blocks a reviewed checkout, use an organization-approved
process-only override, not a permanent bypass:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\devops.ps1
```

## Basic use

Choose **1** for [SSH Quick Setup](docs/user/ssh-quick-setup.md), or run:

```powershell
.\devops.ps1 ssh setup
```

For individual actions, choose **4 > 2** to generate a key, **2 > 2** to create
an alias, and **4 > 4** to install its public key. Choose **3 > 2** to connect.
Use **Up/Down** and **Enter**, or press an offered **1-9** shortcut without Enter.
Use arrows and Enter to select an entry in the main menu.
**Esc** and **0** return from submenus; the main menu uses
**0** to exit. The connection test checks TCP only; it does not verify login.
Choose **5**, select a saved SSH profile, and press Enter after the system information
display to return to the main menu. See the [remote system information guide](docs/user/getting-started.md#remote-system-information-t14)
and [remote function reference](docs/developer/ssh-module.md#invoke-sshcommand).

## Documentation

- [User guide](docs/user/README.md): installation, menus, configuration, connections,
  keys, and troubleshooting.
- [Developer guide](docs/developer/README.md): architecture, function reference,
  testing, security, and contributions.
- [PowerShell learning notes](docs/POWERSHELL_LEARNING.md).
- [Historical SSH installer audit](docs/T09.4-SSH-PUBLIC-KEY-INSTALL.md).

## Tests and project status

T16 is **COMPLETE — VERIFIED**. The project owner confirmed manual acceptance
on Ubuntu. T17 Remote Process Management is
**COMPLETE — VERIFIED** following owner-confirmed Ubuntu manual acceptance on 2026-11-29. See the [T16 report](docs/T16-REMOTE-LOG-MANAGEMENT.md)
and [Remote Log Management guide](docs/user/remote-logs.md).

T15b is **IMPLEMENTED — PENDING MANUAL ACCEPTANCE**. Its 65 new tests and 118
existing feature checks pass in isolated processes; full-suite discovery still
has pre-existing failures. See the [implementation report, exact commands and
manual checklist](docs/T15b-SSH-AGENT-MANAGEMENT.md) and [roadmap](docs/ROADMAP.md).
T25 Quick Deploy has fixture coverage. See [T25 verification](docs/T25-QUICK-DEPLOY.md#verification).

From the checkout root, run the same isolated Windows suites as CI. The
Windows job uses PowerShell 5.1, Pester 3.4.0, Python 3.12 with PyYAML 6.0.3,
and Docker Compose v2. The Windows suites also use OpenSSH on `PATH` and Git
Bash from the standard Git for Windows installation.

```powershell
Get-Module -ListAvailable Pester | Where-Object Version -eq '3.4.0'
python --version
python -m pip install PyYAML==6.0.3
docker compose version
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-CIPester.ps1
```

See [testing](docs/developer/testing.md#github-actions-ci) for the Ubuntu worker
and Compose commands, the three legacy Pester files outside the CI suite, and
the live Docker checks.
T14 is **COMPLETE — VERIFIED**: the project owner reported successful manual
verification of remote command execution, system information, and menu integration
on Windows PowerShell 5.1 with Windows OpenSSH connecting to Ubuntu, including
custom identity files and passphrase prompts without requiring SSH Agent.
See the [T14 completion record](docs/developer/testing.md#t14-completion-and-verification)
for individual task status and the separate documentation checks. Codex did not
repeat the owner's live SSH tests. PowerShell 7 and live public-key installation
remain outside that verification scope. This is a development project, not a
transactional SSH administrator.

Never share private keys, passwords, or passphrases. Confirm new host fingerprints
through a trusted channel. Updates/deletion save configuration backups, but
creation has no automatic backup and local private-key ACLs are not repaired.
Do not run simultaneous writers against the same SSH files.
