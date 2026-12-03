# Project structure

[Developer guide](README.md)

This tree highlights source and test locations.

```text
devops-cli/
  devops.ps1
  run.bat
  README.md
  LICENSE
  src/
    UI/
      Show-Menu.ps1
      Write-DevOpsUI.ps1
    Common/
      Input.ps1
      Validation.ps1
    SSH/
      Agent/
        SSHAgent.ps1
        Show-SSHAgentMenu.ps1
      Setup/
        Start-SSHQuickSetup.ps1
      Config/
        New-SSHConfig.ps1
        Get-SSHConfig.ps1
        Set-SSHConfig.ps1
        Remove-SSHConfig.ps1
      Remote/
        Invoke-SSHCommand.ps1
        Get-RemoteSystemInfo.ps1
        Show-RemoteSystemInfo.ps1
        Get-RemoteService.ps1
        Get-RemoteServiceStatus.ps1
        Invoke-RemoteServiceAction.ps1
        Invoke-RemoteBackup.ps1
        Show-RemoteBackupMenu.ps1
        Backup/
          RemoteBackup.sh
        Docker/
          RemoteDocker.py
          RemoteDockerSetup.py
        FileTransfer/
          FileTransfer.Windows.cs
          RemoteFileTransfer.py
        Logs/
          RemoteLogInspection.sh
        NetworkDiagnostics/
          RemoteNetworkDiagnostics.py
        Processes/
          RemoteProcess.py
        ServerHealth/
          RemoteServerHealth.py
        ServerSecurity/
          RemoteServerSecurity.py
      Connection/
        Test-SSHConnection.ps1
        Connect-SSH.ps1
      Key/
        Get-SSHKey.ps1
        New-SSHKey.ps1
        Test-SSHKey.ps1
        Install-SSHPublicKey.ps1
  tests/
    UI/
      Menu.Tests.ps1
    Common/
      Common.Tests.ps1
      Structure.Tests.ps1
    SSH/
      SSH.Tests.ps1
      Agent/
        SSHAgent.Tests.ps1
        SSHAuthentication.Integration.Tests.ps1
      RemoteInstall.Tests.ps1
      Remote/
        Test-SSHCommand.ps1.ps1
        Test-RemoteSystemInfo.ps1
        Show-RemoteSystemInfo.ps1
      InstallPublicKey.Tests.ps1
      Setup/
        SSHQuickSetup.Tests.ps1
      Config/
        SSHConfig.Tests.ps1
        SSHConfig.Integration.Tests.ps1
      Key/
        SSHKey.Tests.ps1
  docs/
    user/
    developer/
    POWERSHELL_LEARNING.md
    T09.4-SSH-PUBLIC-KEY-INSTALL.md
```

## Source responsibilities

| Path | Responsibility |
| --- | --- |
| `devops.ps1` | Explicit function loading, menu dispatch, prompts, action error wrapper |
| `src/SSH/Agent` | Windows agent status, approved service lifecycle, identities, shared preparation and management menu |
| `src/UI/Show-Menu.ps1` | Console rendering and pure keyboard selection mapping |
| `src/UI/Write-DevOpsUI.ps1` | Section headers, colored feedback, configuration display |
| `src/SSH/Setup/Start-SSHQuickSetup.ps1` | Shared confirmed setup workflow and constrained key verification |
| `run.bat` | Windows PowerShell launcher and pause |
| `src/Common/Input.ps1` | Legacy `Read-SSHSetupInput`, returns Server/Username/Alias hashtable; unused by current menus |
| `src/Common/Validation.ps1` | Legacy `Test-SSHSetupInput`, validates that setup hashtable; unused by current menus |
| `src/SSH/Config/New-SSHConfig.ps1` | Validate and append a simple alias block |
| `src/SSH/Config/Get-SSHConfig.ps1` | Read simple Host blocks into objects |
| `src/SSH/Config/Set-SSHConfig.ps1` | Update supplied directives with backup and native config checks |
| `src/SSH/Config/Remove-SSHConfig.ps1` | Confirm/preview and remove one block with backup/checks |
| `src/SSH/Connection/Test-SSHConnection.ps1` | Read effective config, then attempt direct TCP connection |
| `src/SSH/Connection/Connect-SSH.ps1` | Validate config and run interactive SSH |
| `src/SSH/Key/Get-SSHKey.ps1` | Enumerate public files and fingerprint metadata |
| `src/SSH/Key/New-SSHKey.ps1` | Generate a fresh ED25519 pair with interactive passphrase prompt |
| `src/SSH/Key/Test-SSHKey.ps1` | Derive public material locally and compare a pair |
| `src/SSH/Key/Install-SSHPublicKey.ps1` | Validate public material and append remotely through an alias |
| `src/SSH/Remote/Invoke-SSHCommand.ps1` | Execute a remote command with captured output and exit status |
| `src/SSH/Remote/Get-RemoteSystemInfo.ps1` | Collect and parse system information through one SSH execution |
| `src/SSH/Remote/Show-RemoteSystemInfo.ps1` | Display system, memory, root disk, uptime, and retrieval errors |

## Tests and documentation

Windows PowerShell loads the remote helper files relative to their calling
scripts. OpenSSH sends the Bash and standard-library Python 3 workers to Ubuntu
for execution. Windows downloads compile the File Transfer C# helper at runtime
with Windows PowerShell's `Add-Type` and .NET Framework.

The remote worker fixtures live alongside their Pester suites in
`tests/SSH/Remote`. The key regression suite lives in `tests/SSH/Key`.
The test tree also contains legacy tests referencing deleted flat SSH files.
See [testing](testing.md) for isolated commands and measured results.

The old flat files `src/SSH/SSHConfig.ps1`, `SSHConnection.ps1`,
`SSHDetection.ps1`, `SSHKey.ps1`, and `SSHKeyInstall.ps1` are absent in the
current working tree. Do not use their old parameter lists as the API reference.

The [user guide](../user/README.md) explains operation; this developer guide
owns architecture and API details. [Learning notes](../POWERSHELL_LEARNING.md)
reuse current code for PowerShell explanations. The
[T09.4 audit](../T09.4-SSH-PUBLIC-KEY-INSTALL.md) preserves historical findings
and manual SSH acceptance commands; its original test snapshot is not today's
full-suite status. No application configuration manifest, module manifest, CI
workflow, or dependency lockfile is present in the audited tree.
