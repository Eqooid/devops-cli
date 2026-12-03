# Backup Management

In the main menu, use the arrows and Enter to choose **15 — Backup Management**.
Each action asks you to select one saved Ubuntu SSH profile. Use **Esc** or
**0** to go back. Quick Backup and test restore start with a preview and
require an explicit yes at the confirmation prompt.

| Action | What it does |
| --- | --- |
| **Quick Backup** | Validates the whole file selection, shows the host and exact destination, then creates and verifies a backup after approval. |
| **List Backups** | Shows published IDs, UTC creation times, locations and optional application versions. Invalid manifests appear with an error. |
| **Verify Backup** | Checks the manifest and compares the size and SHA-256 of every expected payload file. |
| **Restore to Test Directory** | Verifies the selected backup, previews a new destination, then restores and checks every file there after approval. |

Enter one path per prompt, without surrounding quotes. Press Enter on a blank
line to finish a populated selection or cancel an empty one. Use canonical,
absolute paths to readable regular files. Paths with spaces and identical
basenames in different directories are supported. The transported inputs must
be UTF-8 without control characters, Unicode formatting characters, or line
and paragraph separators. Select smaller batches if the combined selection
exceeds the SSH command size limit.

The SSH user stores backups in `~/.devops-cli-backups/<backup-id>` and test
restores in `~/.devops-cli-test-restores/<backup-id>-<restore-id>` on the
selected host. New directories and files use modes `0700` and `0600`. The CLI
uses the selected account's existing permissions. An unsafe home or storage
location, an inaccessible source, a symbolic link, or a source inside either
managed directory causes the operation to stop.

A backup holds file contents and the original path hierarchy. It does not
preserve original ownership, permissions, timestamps, ACLs or extended
attributes. Each restored file appears under the destination's `files/`
directory, with the leading slash of the saved path omitted. The CLI never
overwrites an existing backup or test destination.

Integrity verification confirms the stored bytes match the manifest. Test
restore also confirms those bytes can be copied and verified in an isolated
directory. These checks do not start an application or prove service recovery.
Collection checks for source changes during copying. A selection from a running
application has no coordinated snapshot across files. A host loss can make both
the backups and test restores unavailable. Database and Docker volume backups,
off-server copies, retention, in-place restore, and rollback are outside this workflow.

If SSH loses the result of a write, keep the displayed IDs and check the same
host before retrying. A published backup can be listed and verified by ID.
An interrupted operation can leave hidden staging data or an empty reservation.
The CLI excludes these from published backups. A restore with a complete
`files/` subdirectory can be inspected in the reported test location.

## Live acceptance

Use two disposable, readable Ubuntu files in different directories with the
same basename containing spaces. Compute their source SHA-256 values with
`sha256sum -- <quoted-path>`. Open Backup Management, preview both files, and
decline. Repeat and approve, then list and verify the new backup. Run test
restore, decline once, then repeat and approve. Compare source, backup
(`archive/files/`) and restored (`files/`) hashes and verify the declined
previews left no data at their proposed destinations. To check overwrite
protection, create the exact restore destination with a sentinel file after
the preview and before approval. Confirm the CLI reports a conflict and the
sentinel is unchanged.

See the [T23b implementation notes](../T23b-BACKUP-RECOVERY.md) for the manifest
format and Quick Deploy integration.
