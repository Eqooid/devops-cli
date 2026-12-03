import base64
import contextlib
import json
import os
import signal
import stat
import sys


INPUT = sys.stdin.buffer
OUTPUT = sys.stdout.buffer
CHUNK = 65536
LOCAL_DESTINATIONS = {"ext2", "ext3", "ext4", "xfs", "btrfs", "tmpfs", "zfs", "f2fs", "overlay"}


class TransferError(Exception):
    def __init__(self, status, code):
        self.status = status
        self.code = code


def frame(status, **details):
    OUTPUT.write(("DEVOPS_TRANSFER " + json.dumps(dict(status=status, **details)) + "\n").encode("ascii"))
    OUTPUT.flush()


def copy_bytes(source, destination, length):
    while length:
        signal.alarm(120)
        block = source.read(min(length, CHUNK))
        if not block:
            raise TransferError("TransferFailure", "IncompleteStream")
        destination.write(block)
        length -= len(block)


def file_kind(info):
    if stat.S_ISDIR(info.st_mode):
        return "Directory"
    if not stat.S_ISREG(info.st_mode):
        return "NotRegular"
    return None


def same_entry(first, second):
    return (first.st_dev, first.st_ino) == (second.st_dev, second.st_ino)


def destination_entry(directory, name):
    try:
        entry = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        return None
    except OSError:
        raise TransferError("ValidationFailure", "DestinationInaccessible")
    kind = file_kind(entry)
    if kind:
        raise TransferError("ValidationFailure", "Destination" + kind)
    return entry


def check_destination_filesystem(directory):
    # NFS can report a failed link or rename after the server has applied it.
    try:
        with open("/proc/self/fdinfo/{}".format(directory), "rb") as info:
            mount_id = next(line.split()[1] for line in info if line.startswith(b"mnt_id:"))
        with open("/proc/self/mountinfo", "rb") as mounts:
            for mount in mounts:
                if mount.split(b" ", 1)[0] == mount_id:
                    filesystem = mount.split(b" - ", 1)[1].split()[0].decode("ascii")
                    if filesystem in LOCAL_DESTINATIONS:
                        return
                    break
    except (OSError, StopIteration):
        pass
    raise TransferError("ValidationFailure", "UnsupportedDestinationFilesystem")


def upload(request):
    parent, name = os.path.split(request["path"])
    stage = ".devops-transfer-" + request["token"]
    directory = private = None
    owned = False
    staged = None
    cleanup = "None"
    status, code = "TransferFailure", "DestinationWriteFailed"
    try:
        try:
            directory = os.open(parent, os.O_PATH | os.O_DIRECTORY)
        except FileNotFoundError:
            raise TransferError("ValidationFailure", "ParentMissing")
        except NotADirectoryError:
            raise TransferError("ValidationFailure", "ParentNotDirectory")
        except OSError:
            raise TransferError("ValidationFailure", "ParentInaccessible")
        if destination_entry(directory, name) and not request["overwrite"]:
            raise TransferError("DestinationConflict", "DestinationExists")
        check_destination_filesystem(directory)
        # Wait for the client to record the candidate before creating it.
        frame("Opening")
        start = INPUT.read(1)
        # Windows PowerShell's native pipe can start with a console UTF-8 preamble.
        if start == b"\xef" and INPUT.read(2) == b"\xbb\xbf":
            start = INPUT.read(1)
        if start != b"S":
            raise TransferError("Cancelled", "StagingNotRequested")
        try:
            os.mkdir(stage, mode=0o700, dir_fd=directory)
            owned = True
            private = os.open(stage, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            if os.fstat(private).st_uid != os.geteuid():
                os.close(private)
                private = None
                raise OSError("Staging directory owner changed")
        except OSError:
            raise TransferError("ValidationFailure", "StageUnavailable")
        with os.fdopen(os.open("data", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600,
                               dir_fd=private), "wb") as output:
            staged = os.fstat(output.fileno())
            frame("Ready")
            copy_bytes(INPUT, output, request["length"])
            output.flush()
            os.fsync(output.fileno())
        frame("Staged")
        signal.alarm(120)
        if INPUT.read(1) != b"P":
            raise TransferError("Cancelled", "PublicationNotRequested")
        try:
            if not same_entry(staged, os.stat("data", dir_fd=private, follow_symlinks=False)):
                raise OSError("Staging file changed")
            if request["overwrite"]:
                destination_entry(directory, name)
                os.replace("data", name, src_dir_fd=private, dst_dir_fd=directory)
            else:
                os.link("data", name, src_dir_fd=private, dst_dir_fd=directory, follow_symlinks=False)
        except FileExistsError:
            raise TransferError("DestinationConflict", "DestinationAppeared")
        except (OSError, TransferError):
            raise TransferError("PublicationFailure", "DestinationRenameFailed")
        status, code = "Success", None
    except TransferError as error:
        status, code = error.status, error.code
    except OSError:
        pass
    finally:
        signal.alarm(0)
        if owned:
            try:
                if private is not None:
                    if staged is not None:
                        with contextlib.suppress(FileNotFoundError):
                            current = os.stat("data", dir_fd=private, follow_symlinks=False)
                            if not same_entry(current, staged):
                                raise OSError("Staging file changed")
                            os.unlink("data", dir_fd=private)
                    if not same_entry(os.fstat(private), os.stat(stage, dir_fd=directory, follow_symlinks=False)):
                        raise OSError("Staging directory changed")
                    os.rmdir(stage, dir_fd=directory)
                    cleanup = "Removed"
                else:
                    cleanup = "Failed"
            except OSError:
                cleanup = "Failed"
        if private is not None:
            os.close(private)
        if directory is not None:
            os.close(directory)
    frame(status, code=code, cleanup=cleanup)


def download(path):
    try:
        descriptor = os.open(path, os.O_PATH | os.O_NOFOLLOW)
        try:
            kind = file_kind(os.fstat(descriptor))
            if kind:
                frame("ValidationFailure", code="Source" + kind)
                return
            source = open("/proc/self/fd/{}".format(descriptor), "rb")
        finally:
            os.close(descriptor)
        with source:
            before = os.fstat(source.fileno())
            frame("Ready", length=before.st_size)
            try:
                copy_bytes(source, OUTPUT, before.st_size)
                if source.read(1):
                    raise TransferError("TransferFailure", "SourceChanged")
                after = os.fstat(source.fileno())
                if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                        after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                    raise TransferError("TransferFailure", "SourceChanged")
            except (OSError, TransferError):
                # The client may still be reading the declared number of bytes.
                # Close the stream with a nonzero exit rather than injecting a frame into file data.
                sys.exit(3)
            frame("Staged")
    except FileNotFoundError:
        frame("ValidationFailure", code="SourceMissing")
    except IsADirectoryError:
        frame("ValidationFailure", code="SourceDirectory")
    except OSError:
        frame("ValidationFailure", code="SourceInaccessible")


def interrupted(_signum, _stack):
    raise TransferError("TransferFailure", "Interrupted")


def main(request):
    for signum in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT, signal.SIGALRM):
        signal.signal(signum, interrupted)
    signal.alarm(120)
    # The client starts transfer only after recognizing this protocol.
    frame("Started")
    if request["direction"] == "Upload":
        upload(request)
    else:
        download(request["path"])


if __name__ == "__main__":
    main(json.loads(base64.b64decode(sys.argv[1])))
