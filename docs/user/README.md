# User guide

Start with [Installation](installation.md) for Windows PowerShell and Ubuntu
SSH requirements, then use [SSH Quick Setup](ssh-quick-setup.md) to save an
alias and verify login. [Getting started](getting-started.md) covers keyboard
navigation and the first connection. The examples use the illustrative alias
`ubuntu-dev`, account `alice`, and documentation address `192.0.2.10`. Replace
them with your own values and run PowerShell commands from the checkout root.

## Deploy and recover

- **16 — Deployment Management** includes [Quick Deploy](quick-deploy.md),
  [Rollback Deployment](quick-deploy.md#roll-back-to-a-selected-release),
  [Deployment Readiness](deployment-readiness.md), and local deployment
  configuration validation.
- **15 — Backup Management** creates, verifies, and test-restores
  [selected-file backups](backup-recovery.md) on Ubuntu. See
  [PostgreSQL logical backup and restore](backup-recovery.md#postgresql-logical-backup-and-restore)
  for the operator procedure.
- **14 — Docker Management** includes [Docker and container checks](remote-docker.md)
  and [Quick Docker Setup](remote-docker.md#quick-docker-setup) on eligible Ubuntu hosts.

## Connect and operate

- **2 — SSH Configuration** saves and manages [server aliases](ssh-configuration.md).
- **3 — SSH Connection** [tests reachability and opens SSH sessions](ssh-connection.md).
- **4 — SSH Key Management** [generates, validates, and installs keys](ssh-key-management.md).
- **5 — Remote System Information** [shows Ubuntu system details](getting-started.md#remote-system-information-t14).
- **7 — SSH Agent Management** covers [optional agent setup and identity caching](ssh-agent-management.md).
- **8 — Remote Log Management** [scans errors and inspects Ubuntu journals](remote-logs.md).
- **9 — Process Management** [lists, inspects, and sends confirmed SIGTERM to a process](remote-processes.md).
- **10 — Server Health** shows [CPU, memory, filesystem, and inode usage](server-health.md).
- **11 — Network Diagnostics** checks [interfaces, routes, name resolution, TCP reachability, and listeners](network-diagnostics.md).
- **12 — Server Security Audit** reviews [firewall, SSH, and deployment permissions](server-security-audit.md).
- **13 — File Transfer** [uploads or downloads one file](file-transfer.md) between Windows and Ubuntu.

Confirm the SSH host fingerprint before first use. Keep private keys and
passphrases secret. The SSH config `IdentityFile` points to the private key.
Installing a public key uses the matching `.pub` file.

[Troubleshooting](troubleshooting.md) · [Project overview](../../README.md) ·
[Release verification](../developer/testing.md#v100-release-verification)
