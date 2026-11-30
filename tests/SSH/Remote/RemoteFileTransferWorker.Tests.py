import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid


WORKER = sys.argv.pop(1)


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name, "a [*] ' ; name.bin")
        self.data = bytes(range(256)) * 400
        self.token = uuid.uuid4().hex

    def start(self, direction, overwrite=False):
        request = dict(direction=direction, path=str(self.path), token=self.token,
                       length=len(self.data), overwrite=overwrite)
        encoded = base64.b64encode(json.dumps(request).encode()).decode()
        worker = base64.b64encode(Path(WORKER).read_bytes()).decode()
        process = subprocess.Popen([sys.executable, "-I", "-c",
                                    "import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))",
                                    worker, encoded], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.stdin.close)
        self.addCleanup(self.stop, process)
        self.assertEqual(self.frame(process)["status"], "Started")
        return process

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)

    def frame(self, process):
        line = process.stdout.readline()
        self.assertTrue(line.startswith(b"DEVOPS_TRANSFER "), line)
        return json.loads(line[16:])

    def open_stage(self, process, request=b"S"):
        self.assertEqual(self.frame(process)["status"], "Opening")
        process.stdin.write(request)
        process.stdin.flush()
        self.assertEqual(self.frame(process)["status"], "Ready")

    def stage(self, process, request=b"S"):
        self.open_stage(process, request)
        process.stdin.write(self.data)
        process.stdin.flush()
        self.assertEqual(self.frame(process)["status"], "Staged")

    def finish(self, process, publish=True):
        if publish:
            process.stdin.write(b"P")
        process.stdin.close()
        final = self.frame(process)
        self.assertEqual(process.wait(timeout=5), 0)
        return final

    def test_upload_download_literal_binary_round_trip(self):
        process = self.start("Upload")
        self.stage(process, request=b"\xef\xbb\xbfS")
        self.assertFalse(self.path.exists())
        self.assertEqual(self.finish(process), dict(status="Success", code=None, cleanup="Removed"))
        process = self.start("Download")
        self.assertEqual(self.frame(process), dict(status="Ready", length=len(self.data)))
        received = process.stdout.read(len(self.data))
        self.assertEqual(hashlib.sha256(received).digest(), hashlib.sha256(self.data).digest())
        self.assertEqual(self.frame(process)["status"], "Staged")
        self.assertEqual(process.wait(timeout=5), 0)

    def test_existing_file_requires_replace_and_approved_replace_is_staged(self):
        self.path.write_bytes(b"original")
        process = self.start("Upload")
        self.assertEqual(self.finish(process, publish=False)["code"], "DestinationExists")
        process = self.start("Upload", overwrite=True)
        self.stage(process)
        self.assertEqual(self.path.read_bytes(), b"original")
        self.assertEqual(self.finish(process)["status"], "Success")
        self.assertEqual(self.path.read_bytes(), self.data)

    def test_destination_appearing_after_staging_is_preserved(self):
        process = self.start("Upload")
        self.stage(process)
        self.path.write_bytes(b"concurrent")
        self.assertEqual(self.finish(process), dict(status="DestinationConflict",
                                                     code="DestinationAppeared", cleanup="Removed"))
        self.assertEqual(self.path.read_bytes(), b"concurrent")

    def test_interruption_and_cancellation_keep_original_and_remove_stage(self):
        self.path.write_bytes(b"original")
        process = self.start("Upload", overwrite=True)
        self.open_stage(process)
        process.stdin.write(b"incomplete")
        self.assertEqual(self.finish(process, publish=False), dict(status="TransferFailure",
                                                                   code="IncompleteStream", cleanup="Removed"))
        process = self.start("Upload", overwrite=True)
        self.stage(process)
        self.assertEqual(self.finish(process, publish=False), dict(status="Cancelled",
                                                                   code="PublicationNotRequested", cleanup="Removed"))
        self.assertEqual(self.path.read_bytes(), b"original")
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_publication_failure_preserves_directory_and_cleans_stage(self):
        process = self.start("Upload", overwrite=True)
        self.stage(process)
        self.path.mkdir()
        self.assertEqual(self.finish(process), dict(status="PublicationFailure",
                                                     code="DestinationRenameFailed", cleanup="Removed"))
        self.assertTrue(self.path.is_dir())

    def test_missing_source_and_nonregular_paths_are_distinct(self):
        process = self.start("Download")
        self.assertEqual(self.frame(process)["code"], "SourceMissing")
        self.assertEqual(process.wait(timeout=5), 0)
        self.path.mkdir()
        process = self.start("Download")
        self.assertEqual(self.frame(process)["code"], "SourceDirectory")
        self.assertEqual(process.wait(timeout=5), 0)
        self.path = self.path / "fifo"
        os.mkfifo(self.path)
        process = self.start("Download")
        self.assertEqual(self.frame(process)["code"], "SourceNotRegular")
        self.assertEqual(process.wait(timeout=5), 0)

    def test_cleanup_failure_reports_stage_and_leaves_unowned_file(self):
        process = self.start("Upload")
        self.stage(process)
        stage = self.path.parent / (".devops-transfer-" + self.token)
        unrelated = stage / "unowned"
        unrelated.write_bytes(b"keep")
        self.assertEqual(self.finish(process), dict(status="Success", code=None, cleanup="Failed"))
        self.assertEqual(unrelated.read_bytes(), b"keep")
        self.assertFalse((stage / "data").exists())


if __name__ == "__main__":
    unittest.main()
