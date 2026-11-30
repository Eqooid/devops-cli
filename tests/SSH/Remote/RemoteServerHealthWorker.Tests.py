"""Exercise Linux data interpretation without reading or changing a real host."""

import importlib.util
import io
import os
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import mock_open, patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("health_worker", sys.argv.pop(1))
health = importlib.util.module_from_spec(spec)
spec.loader.exec_module(health)


def stats(**overrides):
    fields = dict(f_frsize=4096, f_blocks=100, f_bfree=40, f_bavail=30,
                  f_files=1000, f_ffree=800, f_favail=790)
    fields.update(overrides)
    return SimpleNamespace(**fields)


class HealthWorkerTests(unittest.TestCase):
    def test_cpu_uses_deltas_and_excludes_guest_idle_and_wait(self):
        before = io.StringIO("cpu 10 0 0 50 10 0 0 0 400 0\n")
        after = io.StringIO("cpu 30 0 10 100 30 0 0 0 410 0\n")
        with patch("builtins.open", side_effect=[before, after]), \
                patch.object(health.time, "sleep") as sleep, \
                patch.object(health.time, "monotonic", side_effect=[1.0, 2.1]):
            result = health.cpu_sample()
        sleep.assert_called_once_with(1)
        self.assertEqual(result["UtilizationPercent"], 30.0)
        self.assertAlmostEqual(result["SampleSeconds"], 1.1)

    def test_bad_cpu_sample_keeps_load_and_count(self):
        before = (20, 0, 0, 0, 0, 0, 0, 0)
        after = (10, 0, 0, 90, 0, 0, 0, 0)
        issues = []
        with patch.dict(os.environ, {"DEVOPS_HEALTH_CPU_COUNT": "4"}), \
                patch("builtins.open", mock_open(read_data="0.31 0.45 0.52 1/221 100\n")), \
                patch.object(health, "cpu_counters", side_effect=[before, after]), \
                patch.object(health.time, "sleep"), \
                patch.object(health.time, "monotonic", side_effect=[1, 2]):
            values = health.cpu(issues)
        self.assertEqual(values["LogicalCPUs"], 4)
        self.assertEqual(values["Load15Minutes"], 0.52)
        self.assertNotIn("UtilizationPercent", values)
        self.assertRegex(issues[0], "CPU utilization sample")

    def test_no_swap_requires_both_valid_zero_readings(self):
        ram = "MemTotal: 2048 kB\nMemAvailable: 1024 kB\nSwapTotal: 0 kB\n"
        issues = []
        with patch("builtins.open", mock_open(read_data=ram + "SwapFree: 0 kB\n")):
            values = health.memory(issues)
        self.assertEqual(issues, [])
        self.assertEqual(values["MemoryAvailableBytes"], 1024 * 1024)
        self.assertEqual(values["SwapStatus"], "NoSwap")
        self.assertEqual(values["SwapUsedBytes"], 0)
        with patch("builtins.open", mock_open(read_data=ram)):
            partial = health.memory(issues)
        self.assertEqual(partial["SwapStatus"], "Unavailable")
        self.assertNotIn("SwapUsedBytes", partial)
        self.assertRegex(issues[0], "SwapFree")

    def test_configured_swap_and_malformed_available_ram(self):
        fixture = "MemTotal: 2048 kB\nMemAvailable: invalid\nSwapTotal: 1024 kB\nSwapFree: 512 kB\n"
        issues = []
        with patch("builtins.open", mock_open(read_data=fixture)):
            values = health.memory(issues)
        self.assertEqual(values["SwapStatus"], "Configured")
        self.assertEqual(values["SwapUsedBytes"], 512 * 1024)
        self.assertNotIn("MemoryAvailableBytes", values)
        self.assertRegex(issues[0], "MemAvailable")

    def test_mount_paths_and_inode_capability(self):
        mountinfo = (
            "20 19 8:1 / / rw - ext4 /dev/sda1 rw\n"
            "21 20 8:2 /sub /data\\040disk\\134040 rw - btrfs /dev/sda2 rw\n"
            "22 20 0:20 / /network rw - nfs lab:/storage rw\n"
        )
        with patch("builtins.open", mock_open(read_data=mountinfo)):
            known = health.mounts()
        issues = []
        with patch.object(health, "mounts", return_value=known), \
                patch.object(os, "O_PATH", 0, create=True), \
                patch.object(os, "open", side_effect=[10, 11]) as open_path, \
                patch.object(health, "mounted_filesystem", side_effect=[known[20], known[21]]), \
                patch.object(os, "fstatvfs", side_effect=[stats(), stats(f_files=0, f_ffree=0, f_favail=0)],
                             create=True), \
                patch.object(os, "close"):
            root, data = health.storage(issues)["Filesystems"]
        self.assertEqual([call[0][0] for call in open_path.call_args_list], ["/", "/data disk\\040"])
        self.assertEqual(root["TotalBytes"], 409600)
        self.assertEqual(root["UsagePercent"], 67)
        self.assertEqual(root["AvailableInodes"], 790)
        self.assertEqual(data["MountId"], 21)
        self.assertEqual(data["FilesystemRoot"], "/sub")
        self.assertEqual(data["Source"], "/dev/sda2")
        self.assertEqual(data["InodeStatus"], "Unsupported")
        self.assertNotIn("TotalInodes", data)
        self.assertRegex(issues[0], "does not report")

    def test_malformed_blocks_do_not_fabricate_zero_and_valid_inodes_survive(self):
        row, issues = {}, []
        health.filesystem_counts(stats(f_bfree=101), row, issues, "Root filesystem")
        self.assertNotIn("TotalBytes", row)
        self.assertEqual(row["TotalInodes"], 1000)
        self.assertRegex(issues[0], "invalid block counts")


if __name__ == "__main__":
    unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout))
