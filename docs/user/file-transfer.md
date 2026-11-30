# File Transfer

Open **13 — File Transfer** from the main menu using the arrows and Enter.
Choose **Quick File Transfer** to pick a saved server and then a direction, or
choose **Upload File** or **Download File** to start with a direction. Every
action uses the same saved-profile picker and transfer operation. Use **Esc**
or **0** to go back at a menu, or press Enter on a blank path prompt to cancel.

Enter two explicit file paths without surrounding quotes. The Ubuntu path
starts with `/`. The Windows path can be drive-letter absolute or relative to
the current PowerShell filesystem location. Spaces and literal brackets are
supported. For example, upload `C:\Work Files\release [1].zip` to
`/home/alice/releases/release [1].zip`. The destination directory must exist.
File Transfer accepts regular files and rejects control characters, Windows
device paths and alternate data streams. Downloads require a fixed local NTFS
destination, with ordinary directories along the destination path.

Review the direction, server alias and both paths before confirming. If a file
already occupies the destination, confirm replacement separately. The default
answer to either prompt is no. A file that appears while a no-overwrite transfer
is running is preserved and reported as a destination conflict.

The transfer uses the selected account with strict host-key checking, configured
identities and port, and the CLI's optional SSH Agent preparation. Use a
terminal for native OpenSSH passphrase or password prompts. The Ubuntu server
needs SSH command execution, a shell, Python 3.6 or newer and Linux `/proc`.
File data streams over a binary OpenSSH command channel with the remote terminal
disabled. This transport uses the same protocol for every transfer.
[OpenSSH client manual](https://man.openbsd.org/man1/ssh.1)

Transfers stage data privately on the destination filesystem. Ubuntu publishes
by linking the staged file for a new destination or renaming it for an approved
replacement. Upload destinations are limited to ext2/3/4, XFS, Btrfs, tmpfs,
ZFS, F2FS and OverlayFS. A network mount can report failure after its server
has already performed the operation. Windows uses a same-volume NTFS handle
rename. Filesystems that reject a publication operation produce a publication
failure. A successful replacement
publishes the staged file's metadata along with its contents. An Ubuntu upload
starts with mode `0600`. Local downloads use permissions inherited from the
destination directory.
[Windows file rename API](https://learn.microsoft.com/en-us/windows/win32/api/winbase/ns-winbase-file_rename_info)
[Linux rename API](https://man7.org/linux/man-pages/man2/rename.2.html)

If a failure leaves cleanup unconfirmed, the result reports the temporary path
to check. If SSH drops after an upload publication request, the server may have
published the complete file. Check the destination before retrying.

## Live acceptance

Use a disposable local file containing known data. On the selected Ubuntu
server, run `mktemp -d` and use the returned directory for all test destinations.
Use Quick File Transfer to upload the file, then use Download File to retrieve
it to a different disposable Windows path. Give both files names with spaces.
Compare `Get-FileHash -LiteralPath <path> -Algorithm SHA256` on Windows with
`sha256sum -- '<path>'` on Ubuntu. Try uploading different contents to the same
disposable Ubuntu destination, decline replacement, and compare its hash again.
Remove only the test files and their disposable directories when finished.
