import errno
import importlib.util
import os
import stat
import subprocess
import sys
import types
import unittest
from unittest.mock import patch


sys.dont_write_bytecode = True
# Windows fixtures replace the Unix NSS and effective-ID calls.
for name, method in (("pwd", "getpwuid"), ("grp", "getgrgid")):
    try:
        __import__(name)
    except ImportError:
        sys.modules[name] = types.SimpleNamespace(**{method: None})
spec = importlib.util.spec_from_file_location("security", sys.argv.pop(1))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def command(stdout="", stderr="", code=0):
    return subprocess.CompletedProcess([], code, stdout, stderr)


class FirewallTests(unittest.TestCase):
    def test_privilege_wraps_the_fixed_read_and_classifies_sudo_denial(self):
        with patch.object(worker.shutil, "which", return_value="/usr/sbin/ufw"), \
                patch.object(worker, "run", return_value=command(stderr="sudo: 3 incorrect password attempts", code=1)) as invoke:
            self.assertEqual(worker.firewall(privileged=True)["Status"], "RESTRICTED")
        invoke.assert_called_once_with(["/usr/bin/sudo", "-p", "DEVOPS_SUDO_PASSWORD:", "--",
                                       "/usr/sbin/ufw", "status", "verbose"])

    def test_missing_tool_and_permission_denial_are_distinct(self):
        with patch.object(worker.shutil, "which", return_value=None):
            self.assertEqual(worker.firewall()["Status"], "UNAVAILABLE")
        with patch.object(worker.shutil, "which", return_value="/usr/sbin/ufw"), \
                patch.object(worker, "run", return_value=command(stderr="ERROR: You need to be root", code=1)):
            self.assertEqual(worker.firewall()["Status"], "RESTRICTED")

    @patch.object(worker.shutil, "which", return_value="/usr/sbin/ufw")
    def test_inactive_and_active_inbound_rules(self, _):
        with patch.object(worker, "run", return_value=command("Status: inactive\n")):
            self.assertEqual(worker.firewall()["Status"], "WARN")
        active = ("Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n\n"
                  "To                         Action      From\n"
                  "--                         ------      ----\n"
                  "22/tcp                     LIMIT IN    Anywhere\n"
                  "443/tcp (v6)               ALLOW IN    Anywhere (v6)\n"
                  "53                         ALLOW OUT   Anywhere\n")
        with patch.object(worker, "run", return_value=command(active)) as invoke:
            result = worker.firewall()
            self.assertEqual(result["Status"], "PASS")
            self.assertEqual(result["Observations"]["InboundPolicy"], "deny")
            self.assertEqual(len(result["Observations"]["InboundRules"]), 2)
            self.assertIn("(v6)", result["Observations"]["InboundRules"][1])
            invoke.assert_called_once_with(["/usr/sbin/ufw", "status", "verbose"])
        with patch.object(worker, "run", return_value=command(active + "unrecognized rule row\n")):
            self.assertEqual(worker.firewall()["Status"], "PARTIAL")


class SSHTests(unittest.TestCase):
    def setUp(self):
        for target, name, options in (
            (worker.shutil, "which", {"return_value": "/usr/sbin/sshd"}),
            (worker.os, "geteuid", {"return_value": 1000, "create": True}),
            (worker.pwd, "getpwuid", {"return_value": types.SimpleNamespace(pw_name="fixture")}),
        ):
            mock = patch.object(target, name, **options)
            mock.start()
            self.addCleanup(mock.stop)

    def test_unknown_match_context_preserves_global_values(self):
        global_config = "usedns yes\npasswordauthentication yes\npermitrootlogin prohibit-password\n"
        with patch.object(worker, "run", return_value=command(global_config)) as invoke:
            result = worker.ssh_configuration()
        self.assertEqual(result["Status"], "PARTIAL")
        self.assertEqual(result["Observations"]["Global"]["PermitRootLogin"], "prohibit-password")
        self.assertNotIn("SSHUser", result["Observations"])
        invoke.assert_called_once_with(["/usr/sbin/sshd", "-G"])

    def test_contextual_settings_and_root_modes(self):
        global_config = command("usedns no\npasswordauthentication yes\npermitrootlogin no\n")
        account = command("passwordauthentication no\nkbdinteractiveauthentication yes\npermitrootlogin no\n")
        root = command("permitrootlogin prohibit-password\n")
        with patch.dict(os.environ, {"SSH_CONNECTION": "192.0.2.2 1000 192.0.2.3 22"}), \
                patch.object(worker, "run", side_effect=[global_config, account, root]) as invoke:
            result = worker.ssh_configuration()
        self.assertEqual(result["Status"], "WARN")
        self.assertIn("other methods can remain", result["Observations"]["RootInterpretation"])
        self.assertIn("PAM", result["Observations"]["PasswordLikeMethods"])
        self.assertIn("user=fixture,host=192.0.2.2,addr=192.0.2.2,laddr=192.0.2.3,lport=22",
                      invoke.call_args_list[1][0][0])
        self.assertTrue(invoke.call_args_list[2][0][0][-1].startswith("user=root,"))
        self.assertNotIn("192.0.2.2", str(result))

    def test_context_permission_error_keeps_completed_evidence(self):
        defaults = command("usedns no\npasswordauthentication no\n")
        denied = command(stderr="Permission denied", code=1)
        with patch.dict(os.environ, {"SSH_CONNECTION": "192.0.2.2 1000 192.0.2.3 22"}), \
                patch.object(worker, "run", side_effect=[defaults, defaults, denied]):
            result = worker.ssh_configuration()
        self.assertEqual(result["Status"], "PARTIAL")
        self.assertEqual(result["Observations"]["SSHUser"]["PasswordAuthentication"], "no")
        self.assertIn("permission", result["Observations"]["RootContextIssue"])

    def test_old_sshd_falls_back_to_test_mode_and_reports_restriction(self):
        with patch.object(worker, "run", side_effect=[
            command(stderr="unknown option -- G", code=1), command(stderr="Permission denied", code=1)
        ]) as invoke:
            result = worker.ssh_configuration()
        self.assertEqual(result["Status"], "RESTRICTED")
        self.assertEqual(invoke.call_args_list[-1][0][0], ["/usr/sbin/sshd", "-T"])


class DirectoryTests(unittest.TestCase):
    path = "-literal space; $(example) & '"

    def test_stat_distinguishes_missing_inaccessible_and_unknown(self):
        for error, expected in ((errno.ENOENT, ("WARN", "Absent")),
                                (errno.EACCES, ("RESTRICTED", "Inaccessible")),
                                (errno.EIO, ("UNAVAILABLE", "Unknown"))):
            with patch.object(worker.os, "stat", side_effect=OSError(error, os.strerror(error))):
                result = worker.directory(self.path)
            self.assertEqual((result["Status"], result["Observations"]["PathState"]), expected)
            self.assertIn(os.strerror(error), result["Reason"])

    def test_access_read_preserves_paths_and_reports_errno(self):
        metadata = types.SimpleNamespace(st_mode=stat.S_IFDIR | 0o750, st_uid=42, st_gid=43, st_dev=1, st_ino=2)
        with patch.object(worker.os, "stat", return_value=metadata) as inspect, \
                patch.object(worker, "account_name", side_effect=["owner", "group"]), \
                patch.object(worker, "effective_access", side_effect=[0, errno.EROFS]) as access:
            result = worker.directory(self.path)
        self.assertEqual(result["Status"], "FAIL")
        self.assertTrue(result["Observations"]["CanTraverse"])
        self.assertFalse(result["Observations"]["CanWrite"])
        self.assertEqual(result["Observations"]["CanWriteReason"], os.strerror(errno.EROFS))
        self.assertEqual(result["Observations"]["Mode"], "0750")
        self.assertEqual([call[0][0] for call in inspect.call_args_list], [self.path, self.path])
        self.assertEqual([call[0][0] for call in access.call_args_list], [self.path, self.path])


if __name__ == "__main__":
    unittest.main()
