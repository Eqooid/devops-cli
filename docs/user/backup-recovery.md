# Backup and recovery

## Backup Management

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
directory. Collection checks for source changes during copying. A selection
from a running application has no coordinated snapshot across files, and a
host loss can make both backups and test restores unavailable. This menu
verifies selected files. Application, database, and Docker volume recovery
require their own procedures.

If SSH loses the result of a write, keep the displayed IDs and check the same
host before retrying. A published backup can be listed and verified by ID.
An interrupted operation can leave hidden staging data or an empty reservation.
The CLI excludes these from published backups. A restore with a complete
`files/` subdirectory can be inspected in the reported test location.

## Quick Deploy backups and database recovery

For an approved update, Quick Deploy creates and verifies a host-local backup
of the active, rendered `compose.yaml` before replacing it. Under the same
backup ID, `binds/` holds the old files and directory trees for read-only bind
inputs being replaced, including empty directories. Backup Management’s
**Verify Backup** checks the Compose archive against its manifest. Quick
Deploy separately verifies the supplemental bind copies. First deployments
have no previous release to back up. The archive is limited to the rendered
configuration and the bind inputs described above.

Quick Deploy also archives each newly recorded verified release for selectable
rollback. That archive includes the active Compose file and all managed bind
inputs for that release, with exact image IDs, saved checks, and volume metadata
recorded in release history. An approved selectable rollback first backs up and
verifies the current Compose file and all its managed bind inputs. Keep the
archives and exact Docker images on the target if you intend to use release
history. Resolved Compose files and their archives can contain interpolated
environment values. Restrict access to these files and their backups.

Application rollback restores the selected Compose configuration, included
bind inputs, and exact service images. Named-volume contents stay where they
are. Quick Deploy records and checks volume identities and attachments. It
copies no volume contents and runs no database dump, restore, or migration
rollback. If a new release changes the database schema or data, check whether
the previous application can use that state. Choose manual recovery when a
release may migrate persistent data. Writable named-volume mounts block
selectable rollback. [Rollback requirements and workflow](quick-deploy.md#roll-back-to-a-selected-release)

## PostgreSQL logical backup and restore

The recorded exercise verified logical backup and restore of one database into
a fresh, isolated database. The compatible-update check separately verified
that a row stayed readable from the same named volume after deployment.
[PostgreSQL verification evidence](../developer/testing.md#v100-release-verification)

1. On a trusted host with PostgreSQL client tools, choose compatible source and
   restore versions. For a rehearsal, use the source server’s major version
   for both the client tools and a separate restore instance. Mount fresh
   storage if that instance runs in a container. Use a source role that can
   dump the database and a restore role that can create the test database and
   restore its objects. Set up required roles and extensions on the isolated
   instance before restoring. Supply passwords through prompts or a protected
   PostgreSQL password file. [PostgreSQL pg_dump reference](https://www.postgresql.org/docs/current/app-pgdump.html)
2. Run the Bash example below. Replace the example hosts, ports, role names,
   and database names. Verify that the restore host and port reach the isolated
   instance and choose a fresh database name there. Save the archive path.
   `createdb` uses `template0` to create an empty database and stops the
   procedure if the destination already exists. `pg_restore` applies the archive
   in one transaction and stops on the first error. [createdb reference](https://www.postgresql.org/docs/current/app-createdb.html) · [pg_restore reference](https://www.postgresql.org/docs/current/app-pgrestore.html)

   ```bash
   (
     set -eu
     umask 077
     source_host='source-db.example.invalid'
     source_port='5432'
     source_user='source_backup_role'
     source_db='application_db'
     restore_host='isolated-db.example.invalid'
     restore_port='5432'
     restore_user='isolated_restore_role'
     restore_db='application_restore_check'

     backup_dir=$(mktemp -d)
     archive="$backup_dir/application.dump"
     printf 'Archive path: %s\n' "$archive"
     pg_dump -Fc --host="$source_host" --port="$source_port" \
       --username="$source_user" --dbname="$source_db" --file="$archive"

     createdb --host="$restore_host" --port="$restore_port" \
       --username="$restore_user" --template=template0 "$restore_db"
     pg_restore --exit-on-error --single-transaction \
       --host="$restore_host" --port="$restore_port" --username="$restore_user" \
       --dbname="$restore_db" "$archive"
   )
   ```

3. Connect to the restored database and check its schema and rows. Replace the
   illustrative table, columns, and row IDs below with known values from the
   source at backup time. Compare the returned column names and data types with
   the expected schema. Compare the returned IDs and values with the expected
   rows before treating the restore as verified.

   ```bash
   psql -X --set=ON_ERROR_STOP=1 --host=isolated-db.example.invalid --port=5432 \
     --username=isolated_restore_role --dbname=application_restore_check <<'SQL'
   SELECT column_name, data_type
   FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'example_table'
   ORDER BY ordinal_position;

   SELECT id, value
   FROM public.example_table
   WHERE id IN (1, 2)
   ORDER BY id;
   SQL
   ```

This exercise covers schema and rows from one database. Cluster-wide roles
and tablespaces, point-in-time recovery, migration reversal, and live
database cutover are outside the tested scope.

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
