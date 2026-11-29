# SSH Agent Management (T15b)

[User guide](README.md)

SSH Agent is optional. It makes loaded identities available to SSH clients so
you can normally enter a private key's passphrase once while that identity
remains available. Remote account passwords, host verification, additional
authentication requirements, and sudo passwords are separate and may still
prompt. Agent use does not make authentication risk-free.

Choose main menu **7. SSH Agent Management**:

| Choice | Action |
| --- | --- |
| 1 | Quick SSH Agent Setup |
| 2 | Check Agent Status |
| 3 | Start SSH Agent |
| 4 | Stop SSH Agent |
| 5 | List Loaded Identities |
| 6 | Add SSH Identity |
| 7 | Remove SSH Identity |
| 0 | Back |

Quick Setup starts by asking whether to use a saved SSH profile or a private
key path. Select the profile before continuing with the saved-profile option.
Quick Setup then checks accessibility, explains service changes and asks for approval
when needed. A disabled service is changed to **Manual** startup, then started.
There is no automatic-startup option. Existing startup configuration is retained
unless the service is disabled. If administrator rights are needed, Windows UAC
elevates only the service operation; the CLI and key loading stay under your
current account. Cancelling UAC or failing startup leaves standard SSH available.

Once accessible, the selected profile supplies its configured identities. In
private-key path mode, enter a path or press Enter to skip loading. Confirm loading.
OpenSSH requests the passphrase through the terminal. Final status is displayed.
Individual Start, Stop, Add and Remove actions use the same underlying functions.
Stopping explains the effect on other applications and requires confirmation.
Removal asks for a key file (prefer its public `.pub` partner), identifies its
fingerprint and requires confirmation; it never clears all loaded identities.

## Preparation across SSH features

Interactive connections, standalone public-key installation, Remote System
Information, and all Remote Service Management actions offer the same preparation.
Quick SSH Setup offers it at final key verification, after bootstrap login and
public-key installation. Its verification also works with native passphrase
input if agent setup is declined. TCP connection testing, SSH configuration
management, key listing/validation/generation, and other local actions do not
offer agent setup.

An unavailable agent is offered setup once per CLI session. Loading offers are
tracked separately by identity path, including declined or failed loads. An
ambiguous identity selection can be skipped. Use Quick SSH Agent Setup or Add
SSH Identity to retry explicitly. State and fingerprints are checked again on
later operations; loaded state is never assumed to last indefinitely. If a key
loaded through an earlier offer is removed externally, the automatic offer stays
suppressed; explicitly add it again or use normal SSH authentication.

Effective host configuration is read through `ssh -G`: aliases, multiple custom
IdentityFile values, spaces, relative paths, `~/` and common identity tokens are
supported. Already loaded configured identities avoid further loading prompts.
Multiple existing private files require selection of one; the application never
loads every key in `.ssh`. Missing files, public-only identities, unsupported
tokens, disabled public-key authentication, explicit IdentityAgent overrides and
SSH_AUTH_SOCK overrides are left to standard SSH. IdentitiesOnly is retained.
No SSH configuration is edited by agent management.

Loaded identities may remain available after the CLI exits, depending on Windows
OpenSSH and agent configuration. Authorized local processes can use available
identities. The CLI neither stops the agent nor unloads identities on exit.
Use the individual management actions deliberately. Passphrases are never read,
stored or replayed by the application. Agent forwarding and host verification
settings are not changed.

## Troubleshooting

- **SSHMissing / SSHAddMissing:** install Windows OpenSSH Client or correct PATH.
  Check `Get-Command ssh, ssh-add, ssh-keygen -CommandType Application`; use tools
  from the same Windows OpenSSH installation.
- **ServiceMissing:** the Windows `ssh-agent` service is absent. Repair/install
  the Windows OpenSSH component; this task does not install Windows capabilities.
- **Disabled / Stopped:** use Quick Setup or Start and approve the explained
  change. Denied UAC or organizational restrictions may prevent startup.
- **Inaccessible:** a running service is insufficient. Check status in the CLI;
  inspect custom agent configuration/environment and tool installation. The CLI
  does not replace custom endpoints or grant agent access permissions.
- **Empty:** agent communication works, but no identities are loaded. Select
  a relevant host or provide the intended private key path and approve loading.
- **Loading fails:** check the selected file, its permissions and passphrase.
  Loading is verified by SHA256 fingerprint. A missing/unreadable fingerprint
  cannot be confidently verified; use native SSH and inspect the key pair.
- **Still prompted:** check remote authentication policy, selected IdentityFile,
  IdentitiesOnly, agent overrides and whether the identity was unloaded. Password,
  sudo, host trust and additional authentication prompts are expected separately.
- **UnsupportedPlatform:** Windows is the supported lifecycle target. Other
  platforms continue with native SSH; no Linux/macOS/WSL agent lifecycle is added.

Follow the [manual acceptance checklist](../T15b-SSH-AGENT-MANAGEMENT.md#manual-acceptance-checklist)
before treating this feature as verified on a real Windows/Ubuntu environment.
