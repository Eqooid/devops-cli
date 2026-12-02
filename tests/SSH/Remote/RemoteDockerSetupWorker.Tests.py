import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("setup", sys.argv.pop(1))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def plan():
    return [dict(Name=name, Version="1.2-3", Architecture="amd64", Origin="Docker CE:noble")
            for name in sorted(worker.PACKAGES)]


class DockerSetupWorkerTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for name in ("apt-get", "apt-cache", "apt-config", "dpkg-query", "dpkg", "sudo"):
            self.path("/usr/bin", name).parent.mkdir(parents=True, exist_ok=True)
            self.path("/usr/bin", name).touch()
        self.path("/run/systemd/system").mkdir(parents=True)
        self.path("/etc/os-release").parent.mkdir(parents=True)
        self.path("/etc/os-release").write_text('ID=ubuntu\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n')
        self.path("/proc/sys/kernel/random/boot_id").parent.mkdir(parents=True)
        self.path("/proc/sys/kernel/random/boot_id").write_text("fixture")

    def path(self, *parts):
        return self.root.joinpath(str(parts[0]).lstrip("/"), *parts[1:])

    def test_prechecks_stop_for_unsupported_existing_and_conflicting_targets(self):
        for arch, packages, expected in [
            ("i386", [], "outside the supported"),
            ("amd64", [{"Name": name, "State": "ii", "Version": "1"}
                       for name in ("docker-ce", "docker-ce-cli", "docker-compose-plugin")], "Existing"),
            ("amd64", [{"Name": "containerd", "State": "ii", "Version": "1"}], "requires review"),
        ]:
            with self.subTest(expected=expected), patch.object(worker, "Path", self.path), patch.object(
                worker, "installed_packages", return_value=packages
            ), patch.object(worker, "command", return_value=arch), patch.object(worker, "download_key") as download:
                if expected == "Existing":
                    self.assertEqual(worker.setup(self.root, {}, "Missing"), expected)
                else:
                    with self.assertRaisesRegex(worker.SetupError, expected):
                        worker.setup(self.root, {}, "Missing")
                download.assert_not_called()

    def test_precheck_reports_an_unmanaged_docker_source(self):
        apt = self.path("/etc/apt")
        sources = apt / "sources.list.d"
        sources.mkdir(parents=True)
        (sources / "vendor.list").write_text("deb https://download.docker.com/linux/ubuntu noble stable\n")
        with patch.multiple(worker, APT=apt, SOURCES=sources, SOURCE=sources / "docker.sources",
                            KEY=apt / "keyrings/docker.asc"):
            # On Windows the host ownership/mode check is represented by Ubuntu metadata.
            original = Path.stat
            def stat(path, *args, **kwargs):
                if path in (apt, sources):
                    return type("Metadata", (), {"st_uid": 0, "st_mode": 0o40755})()
                return original(path, *args, **kwargs)
            with patch.object(type(apt), "stat", stat):
                with self.assertRaisesRegex(worker.SetupError, "vendor.list"):
                    worker.repository_state("fixture expected")

    def test_key_download_uses_apt_transport_with_one_overall_deadline(self):
        key_data = b"-----BEGIN PGP PUBLIC KEY BLOCK-----\nfixture"

        def download(args, **options):
            self.assertEqual(args[0], "/usr/lib/apt/apt-helper")
            self.assertEqual(args[-3:-1], ["download-file", worker.REPO + "/gpg"])
            self.assertIn("Acquire::https::AllowRedirect=false", args)
            self.assertEqual(options["timeout"], 25)
            Path(args[-1]).write_bytes(key_data)
            return subprocess.CompletedProcess(args, 0, stdout="", stderr="")

        with patch.object(worker.subprocess, "run", side_effect=download):
            self.assertEqual(worker.download_key(self.root), key_data)
        with patch.object(worker.subprocess, "run", side_effect=subprocess.TimeoutExpired("apt-helper", 25)):
            with self.assertRaisesRegex(worker.PrecheckError, "Downloading the Docker signing key timed out"):
                worker.download_key(self.root)

    def test_signed_preview_rejects_package_removals_upgrades_and_other_origins(self):
        rows = "\n".join(f"Inst {row['Name']} ({row['Version']} Docker CE:noble [amd64])" for row in plan())
        origins = "\n".join(f"{row['Name']} | {row['Version']} | {worker.REPO} noble/stable amd64 Packages"
                            for row in plan())
        for apt, sources, reason in [
            (rows + "\nRemv important [1.0]", origins, "removing important"),
            (rows + "\nInst important [1.0] (2.0 Ubuntu:noble [amd64])", origins, "upgrade"),
            (rows, origins.replace(worker.REPO, "https://mirror.invalid"), "exclusively"),
        ]:
            with self.subTest(reason=reason), patch.object(worker, "command", side_effect=[apt, sources]):
                with self.assertRaisesRegex(worker.SetupError, reason):
                    worker.resolve([], "noble", "amd64")
        with patch.object(worker, "command", side_effect=[rows, origins]):
            self.assertEqual(worker.resolve([], "noble", "amd64"), plan())

    def test_preview_keeps_indexes_and_docker_source_in_scratch(self):
        apt = self.path("/etc/apt")
        sources = apt / "sources.list.d"
        sources.mkdir(parents=True)
        ubuntu = sources / "ubuntu.sources"
        ubuntu.write_text("fixture Ubuntu repository")
        scratch = self.root / "scratch"
        scratch.mkdir()
        with patch.multiple(worker, APT=apt, SOURCES=sources, SOURCE=sources / "docker.sources"), \
                patch.object(worker, "refresh") as refresh, patch.object(worker, "resolve", return_value=plan()) as resolve:
            self.assertEqual(worker.preview(scratch, b"fixture key", "noble", "amd64"), plan())
        self.assertFalse((sources / "docker.sources").exists())
        self.assertEqual((scratch / "sources/ubuntu.sources").read_text(), ubuntu.read_text())
        source = (scratch / "sources/docker.sources").read_text()
        self.assertIn(f"Signed-By: {scratch / 'docker.asc'} {worker.FINGERPRINT}", source)
        self.assertIn(f"Dir::State::lists={scratch / 'lists'}", refresh.call_args.args[0])
        self.assertIn(f"Dir::State::lists={scratch / 'lists'}", resolve.call_args.args[0])
        self.assertIn("#clear APT::Update::Post-Invoke-Success;", (scratch / "preview.conf").read_text())

    def test_approval_drift_stops_before_publishing(self):
        self.exercise_setup(drift=True)

    def test_failed_refresh_reports_published_files_and_rerun_reuses_them(self):
        self.exercise_setup(drift=False)

    def test_system_plan_drift_stops_before_install(self):
        self.exercise_setup(drift="system")

    def exercise_setup(self, drift):
        apt = self.path("/etc/apt")
        key = apt / "keyrings/docker.asc"
        source = apt / "sources.list.d/docker.sources"
        source.parent.mkdir(parents=True)
        events = []

        def repo_state(_):
            return "Ready" if source.exists() else "Key only" if key.exists() else "New"

        def inspect(target, _):
            target.update(Suite="noble", Architecture="amd64", Repository=repo_state(None))
            return "fixture Docker source"

        def publish(path, data):
            with path.open("xb") as destination:
                destination.write(data)

        with patch.multiple(worker, KEY=key, SOURCE=source, Path=self.path, inspect=inspect,
                            repository_state=repo_state, publish=publish, emit=lambda **event: events.append(event)), \
                patch.object(worker, "download_key", return_value=b"fixture key"), \
                patch.object(worker, "preview", return_value=plan()) as preview, \
                patch.object(worker, "refresh", side_effect=[None] if drift == "system" else [
                    worker.SetupError("refresh failed"), None
                ]), patch.object(worker, "resolve", return_value=plan()) as resolve, \
                patch.object(worker, "install") as install, \
                patch.object(worker, "installed_packages", return_value=[
                    {"Name": name, "Version": "1.2-3", "State": "ii"} for name in worker.PACKAGES
                ]):
            target = {}
            self.assertEqual(worker.setup(self.root, target, "Missing"), "Ready")
            self.assertFalse(key.exists() or source.exists())
            if drift == "system":
                resolve.return_value = [dict(row, Version="1.3") for row in plan()]
                applied = {}
                with self.assertRaisesRegex(worker.SetupError, "differs from the approved preview"):
                    worker.setup(self.root, applied, "Missing", target["Token"])
                self.assertTrue(key.exists() and source.exists())
                self.assertEqual(applied["Plan"], resolve.return_value)
                install.assert_not_called()
                return
            if drift:
                preview.return_value = [dict(row, Version="1.3") for row in plan()]
                with self.assertRaisesRegex(worker.SetupError, "changed after approval"):
                    worker.setup(self.root, {}, "Missing", target["Token"])
                self.assertFalse(key.exists() or source.exists())
                install.assert_not_called()
                return
            with self.assertRaisesRegex(worker.SetupError, "refresh failed"):
                worker.setup(self.root, {}, "Missing", target["Token"])
            self.assertEqual([event["Step"] for event in events if "Step" in event], [
                "Created /etc/apt/keyrings", "Published Docker signing key", "Published Docker APT source",
            ])
            install.assert_not_called()
            target = {}
            events.clear()
            self.assertEqual(worker.setup(self.root, target, "Missing"), "Ready")
            self.assertEqual(target["Repository"], "Ready")
            self.assertEqual(worker.setup(self.root, {}, "Missing", target["Token"]), "Success")
            self.assertEqual(source.read_text(), "fixture Docker source")
            self.assertNotIn("Published Docker APT source", [event["Step"] for event in events if "Step" in event])
            install.assert_called_once()

    def test_apt_hook_checks_actual_dpkg_transaction_before_unpack(self):
        approved = plan()
        with patch.object(worker, "command") as apt:
            worker.install(self.root, approved)
        command = apt.call_args.args
        self.assertIn("--no-remove", command)
        self.assertIn("docker-ce=1.2-3", command)
        self.assertTrue(any(arg.endswith("::Version=3") for arg in command))
        hook = self.root / "verify-apt-plan"
        actions = "".join(f"{row['Name']} - - none < {row['Version']} amd64 none /fixture.deb\n"
                          for row in approved)
        for version, transaction, expected in [
            (3, actions + "docker-ce - - none < 1.2-3 amd64 none **CONFIGURE**\n", 0),
            (3, actions.replace("docker-ce ", "unapproved ", 1), 1),
            (3, actions.replace(" - - none < ", " 1.0 amd64 none < ", 1), 1),
            (3, actions + "other 1 amd64 none > - - none **REMOVE**\n", 1),
            (2, actions, 1),
        ]:
            with self.subTest(transaction=transaction, version=version):
                result = subprocess.run([sys.executable, str(hook)], input=f"VERSION {version}\nX=Y\n\n{transaction}",
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, expected, result.stderr)


if __name__ == "__main__":
    unittest.main()
