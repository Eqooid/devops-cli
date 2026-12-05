# User guide

Use main menu **16** for [Quick Deploy](quick-deploy.md), [Deployment
Readiness](deployment-readiness.md), and local deployment configuration validation.

Use main menu **15** for [Backup Management](backup-recovery.md) on a saved Ubuntu
host. It creates and verifies selected-file backups and restores them to a test
directory.

Use main menu **14** for read-only [Docker Management](remote-docker.md) on the
selected Ubuntu server.

Use main menu **13** for [File Transfer](file-transfer.md) between Windows and
the selected Ubuntu server.

Use main menu **11** for [Network Diagnostics](network-diagnostics.md) from the
selected Ubuntu server.

Use main menu **12** for the
[Server Security Audit](server-security-audit.md).

Use main menu **10** for [Server Health](server-health.md). It collects
on-demand CPU, memory, and filesystem measurements from Ubuntu.

Use main menu **9** for [Process Management](remote-processes.md): quick checks,
process listing, literal name search, inspection and confirmed SIGTERM.

Use main menu **8** for [Remote Log Management](remote-logs.md), including
Quick Error Log Scan and individual journal inspection.

DevOps CLI provides keyboard-driven numbered menus for working with SSH. SSH lets you connect
securely to another computer, such as an Ubuntu server. The CLI does not create
the server or the Ubuntu account.

Read these pages in order for your first connection:

Start with [SSH Quick Setup](ssh-quick-setup.md) for the guided one-command workflow.

1. [Installation](installation.md): client tools and Ubuntu prerequisites.
2. [Getting started](getting-started.md): menus and a first-use walkthrough.
3. [SSH configuration](ssh-configuration.md): save a server under an alias.
4. [SSH connection](ssh-connection.md): test reachability and log in.
5. [SSH key management](ssh-key-management.md): generate, validate, and install keys.
6. [Troubleshooting](troubleshooting.md): common errors and safe checks.

[SSH Agent Management](ssh-agent-management.md) covers optional setup, identity
loading, persistence, security and standard SSH fallback (main menu **7**).

For T14, choose main menu **5** and follow
[Remote System Information](getting-started.md#remote-system-information-t14).

Examples use the illustrative alias `ubuntu-dev`, account `alice`, and documentation
address `192.0.2.10`. Replace them with your own details. That example address is
not a reachable demo server. Run PowerShell examples from the repository root.
Commands that create configurations, keys, or remote authorized keys are labeled
in context; reading a guide does not execute them.

Keep private keys secret. A private key has no `.pub` suffix; its public partner
can be installed on the server. The configuration's `IdentityFile` points to the
private file, while public-key installation requires the `.pub` file.

The verified client is Windows PowerShell 5.1. The project owner manually verified
T14 against Ubuntu, including custom identity files and interactive passphrases
without requiring SSH Agent. Linux clients and PowerShell 7 remain unverified.
[Developer verification results](../developer/testing.md#t14-completion-and-verification)
separate that owner verification from documentation checks and older test limits.

[Project overview](../../README.md) | [Developer guide](../developer/README.md)
