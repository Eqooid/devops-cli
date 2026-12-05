# T23b Backup and Recovery Management

The [Backup Management guide](user/backup-recovery.md) describes the interactive
workflow and live acceptance. The Windows PowerShell 5.1 implementation uses
the saved SSH profile selector, optional SSH Agent preparation at the menu
boundary, and `Invoke-SSHCommand` with the repository's Base64 script transport.
The worker uses Ubuntu Bash and standard Linux utilities under the SSH user's
identity.

## Storage and publication

The worker validates the canonical SSH home and its ancestors for ownership and
protection from writes by other users. It requires managed directories to be
owned by the SSH user, free of symlinks, and mode `0700`. Manifest and payload
files use mode `0600` from creation. The storage and restore roots are separate
directories under the same SSH home.

The worker copies the full validated selection to a private `.stage-*`
directory inside the backup root. It compares source device, inode, mode,
size, mtime and ctime before and after collection, then publishes only a staged
tree that passes manifest and payload verification. The worker atomically
reserves the final backup ID with exclusive directory creation and renames the
verified tree to its `archive` child on the same filesystem. An ID reservation
without an `archive` is incomplete. A published archive with a broken manifest
is reported separately. Test restore uses the same reservation rule and
publishes a verified `files` child.

Handled failures remove only the operation's own staging directory and
attempt to remove its own empty reservation. The result reports locations
where cleanup could not be confirmed. A forced process exit may leave
staging data. The workflow assumes the SSH account and its storage
are trusted. It provides file-level consistency checks and atomic visibility,
without a coordinated application snapshot or a power-loss durability guarantee.

## Manifest format version 1

`<backup-id>/archive/manifest.tsv` uses UTF-8, tabs between fields and LF at the
end of each line. The header has five fields.

```text
DEVOPS_BACKUP<TAB>1<TAB>backup-id<TAB>YYYY-MM-DDTHH:MM:SSZ<TAB>application-version
```

The optional version field is empty when omitted. The backup ID is a
32-character lowercase hexadecimal identifier. Each subsequent line contains
the size in decimal bytes, a lowercase SHA-256 digest, the original canonical
absolute path, and the stored path relative to the archive. The parser accepts
manifests up to 1 MiB.

```text
size<TAB>sha256<TAB>/srv/app files/config.ini<TAB>files/srv/app files/config.ini
```

The worker validates the format version, ID, timestamp, size, digest, and
one-to-one mapping of original paths to stored paths. It rejects repeated
paths, file-versus-directory collisions and unsafe paths before opening the
payload. The manifest stores metadata only. Restoring uses validated stored
paths under the new destination. The SHA-256 comparison detects missing and
altered data against the manifest. It does not authenticate the manifest
against someone who can modify both it and the payload.

## Quick Deploy integration

Dot-source `devops.ps1` to load definitions without starting the CLI.
`Invoke-RemoteBackup` accepts an already selected alias. `Plan` validates a
selection without writes and returns a proposed ID and location. `Plan` also
checks available bytes against selected file sizes and free inodes against a
lower bound for files and the manifest. Archive overhead, quotas, and future
writes remain outside this check. `Create`
also accepts a caller-chosen ID and validates the selection again. The core
uses OpenSSH BatchMode by default. An interactive caller can prepare
authentication at its UI boundary and opt into native SSH prompting using
`-InteractiveAuthentication`.

After deployment confirmation and before modifying application files,
[Quick Deploy](T25-QUICK-DEPLOY.md) uses this creation gate, independently calls
`Verify`, and compares the archived Compose bytes with the approved previous file.

```powershell
$backupId = [guid]::NewGuid().ToString('N')
$backup = Invoke-RemoteBackup -HostAlias $selectedProfile.Alias -Operation Create `
    -BackupId $backupId -SourcePath $deploymentFilePaths -ApplicationVersion $currentVersion
if (-not $backup.Success -or -not $backup.IntegrityVerified) {
    throw "Required backup $backupId failed or is unconfirmed: $($backup.Status)."
}
```

`Create` already verifies payloads. Use `Verify` with the same alias and ID
to recheck the published backup independently. `Restore` accepts a backup ID
and optional restore ID and reports test restoration separately. If a write
returns `Unverified`, the caller can reconcile the ID using `List` and
`Verify` on the same host. An immediate missing result after SSH disconnect
does not prove the original operation has stopped.

The structured result includes `HostAlias`, `Operation`, `BackupId`,
`RestoreId`, `Location`, `BackupLocation`, `RestoreRoot`, `Status`, `Success`,
`IntegrityVerified`, `TestRestoreVerified`, `Error`, `CleanupPaths` and SSH
`ExitCode`. List entries carry their individual status and metadata. Menu
cancellation ends the action before a core write. Core failures distinguish
invalid input and manifests, access restrictions, missing backups, copy and
integrity failures, restore failures, destination conflicts, and unconfirmed
SSH outcomes.

See the [test commands](developer/testing.md#t23b-backup-and-recovery).
