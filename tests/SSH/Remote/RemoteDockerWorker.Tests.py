import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("worker", sys.argv.pop(1))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class DockerWorkerTests(unittest.TestCase):
    def setUp(self):
        self.which = patch.object(worker.shutil, "which", return_value="/usr/bin/docker").start()
        self.run = patch.object(worker.subprocess, "run").start()
        # Model socket presence explicitly in the tests that exercise the sudo retry.
        patch.object(worker, "socket_identity", return_value=None).start()
        self.addCleanup(patch.stopall)
        self.cli = self.output("Docker version 27.5.1")
        self.compose = self.output("Docker Compose version v2.35.1")
        self.daemon = self.output("27.5.1")
        self.container_id = "a" * 64

    def output(self, text="", error=""):
        return subprocess.CompletedProcess([], int(bool(error)), text, error)

    def test_missing_docker_skips_dependent_checks(self):
        self.which.return_value = None
        cli, compose, daemon, containers = worker.collect("Quick")
        self.assertEqual((cli["Status"], cli["Reason"]), ("UNAVAILABLE", "DockerMissing"))
        self.assertEqual((compose["Status"], daemon["Status"]), ("SKIPPED", "SKIPPED"))
        self.assertEqual(containers["Reason"], "DaemonAccessRequired")
        self.run.assert_not_called()

    def test_local_check_without_compose_only_queries_cli_and_daemon(self):
        self.run.side_effect = [self.cli, self.daemon]
        cli, daemon = worker.collect("Check", local_daemon=True, skip_compose=True)
        self.assertEqual((cli["Check"], daemon["Check"]), ("DockerCli", "Daemon"))
        self.assertTrue(daemon["Observations"]["Accessible"])
        self.assertEqual([call.args[0][:4] for call in self.run.call_args_list], [
            ["docker", "--version"],
            ["docker", "--host", "unix:///var/run/docker.sock", "version"],
        ])

    def test_missing_compose_keeps_daemon_and_empty_list_findings(self):
        self.run.side_effect = [
            self.cli, self.output(error="docker: 'compose' is not a docker command."), self.daemon, self.output(),
        ]
        cli, compose, daemon, containers = worker.collect("Quick")
        self.assertEqual(cli["Observations"]["Version"], self.cli.stdout)
        self.assertEqual((compose["Status"], compose["Reason"]), ("UNAVAILABLE", "ComposeMissing"))
        self.assertTrue(daemon["Observations"]["Accessible"])
        self.assertEqual((containers["Status"], containers["Reason"]), ("EMPTY", "NoContainers"))
        self.assertEqual(containers["Observations"]["Rows"], [])
        self.assertEqual(self.run.call_args.args[0][:5], ["docker", "container", "ls", "--all", "--no-trunc"])

    def test_daemon_failures_preserve_versions_and_skip_list(self):
        for diagnostic, status, reason in [
            ("error during connect: dial unix: connect: permission denied", "RESTRICTED", "PermissionDenied"),
            ("Cannot connect to the Docker daemon", "UNAVAILABLE", "DaemonConnectionFailed"),
            ("invalid client configuration", "FAILED", "CommandFailed"),
        ]:
            with self.subTest(reason=reason):
                self.run.reset_mock()
                self.run.side_effect = [self.cli, self.compose, self.output(error=diagnostic)]
                cli, compose, daemon, containers = worker.collect("Quick")
                self.assertEqual(cli["Observations"]["Version"], self.cli.stdout)
                self.assertEqual(compose["Observations"]["Version"], self.compose.stdout)
                self.assertEqual((daemon["Status"], daemon["Reason"]), (status, reason))
                self.assertEqual(containers["Status"], "SKIPPED")
                self.assertEqual(self.run.call_count, 3)

    def test_list_failure_is_distinct_from_empty(self):
        for failure, status, reason in [
            (self.output(error="permission denied"), "RESTRICTED", "PermissionDenied"),
            (FileNotFoundError(), "UNAVAILABLE", "DockerMissing"),
            (subprocess.TimeoutExpired("docker", 5), "FAILED", "TimedOut"),
        ]:
            self.run.side_effect = [failure]
            result, = worker.collect("List")
            self.assertEqual((result["Status"], result["Reason"]), (status, reason))

    def test_quick_retry_uses_actual_socket_denial_and_effective_context(self):
        socket_id = "b" * 64
        for context, connect_error, observed in [
            ("default unix:///var/run/docker.sock", PermissionError, {"SudoSocket": socket_id}),
            ("custom unix:///var/run/docker.sock", PermissionError, {}),
            ("default unix:///run/user/1000/docker.sock", PermissionError, {}),
            ("default tcp://127.0.0.1:2375", PermissionError, {}),
            ("default unix:///var/run/docker.sock", ConnectionRefusedError, {}),
            ("default unix:///var/run/docker.sock", None, {}),
        ]:
            with self.subTest(context=context, connect_error=connect_error), patch.object(
                worker, "socket_identity", return_value=socket_id
            ), patch.object(worker.socket, "AF_UNIX", 1, create=True), patch.object(worker.socket, "socket") as socket_factory:
                self.run.reset_mock()
                socket_factory.return_value.__enter__.return_value.connect.side_effect = connect_error
                error = "permission denied while trying to connect to the docker API at unix:///var/run/docker.sock"
                self.run.side_effect = [self.cli, self.compose, self.output(error=error), self.output(context)]
                _, _, result, containers = worker.collect("Quick")
                self.assertEqual((result["Status"], result["Reason"]), ("RESTRICTED", "PermissionDenied"))
                self.assertEqual(result["Observations"], observed)
                self.assertEqual(containers["Status"], "SKIPPED")
                self.assertEqual(self.run.call_args_list[2].args[0],
                                 ["docker", "version", "--format", "{{.Server.Version}}"])

    def test_privileged_quick_pins_socket_and_runs_only_daemon_and_list(self):
        socket_id = "b" * 64
        with patch.object(worker, "socket_identity", return_value=socket_id):
            self.run.side_effect = [self.daemon, self.output()]
            daemon, containers = worker.collect("Quick", sudo_socket=socket_id)
        self.assertEqual((daemon["Status"], containers["Status"]), ("OK", "EMPTY"))
        commands = [call.args[0] for call in self.run.call_args_list]
        prefix = ["/usr/bin/sudo", "-p", "DEVOPS_SUDO_PASSWORD:", "--",
                  "/usr/bin/docker", "--host", "unix:///var/run/docker.sock"]
        self.assertEqual([command[:len(prefix)] for command in commands], [prefix, prefix])
        self.assertEqual([command[len(prefix)] for command in commands], ["version", "container"])

    def test_privileged_read_with_replaced_or_missing_socket_does_not_confirm_daemon(self):
        socket_id = "b" * 64
        for identity, calls in [([None], 0), (["c" * 64], 0), ([socket_id, "c" * 64], 1)]:
            with self.subTest(identity=identity), patch.object(worker, "socket_identity", side_effect=identity):
                self.run.reset_mock()
                self.run.return_value = self.daemon
                result, = worker.collect("Check", sudo_socket=socket_id)
                self.assertEqual(result["Reason"], "DaemonIdentityUnverified")
                self.assertEqual(self.run.call_count, calls)

    def test_failed_sudo_prevents_dependent_container_read(self):
        socket_id = "b" * 64
        with patch.object(worker, "socket_identity", return_value=socket_id):
            self.run.return_value = self.output(error="sudo: a password is required")
            daemon, containers = worker.collect("Quick", sudo_socket=socket_id)
        self.assertEqual((daemon["Reason"], containers["Status"]), ("SudoFailed", "SKIPPED"))
        self.run.assert_called_once()

    def test_list_keeps_rows_if_health_is_partial(self):
        ids = [char * 64 for char in "abcd"]
        rows = [
            dict(Id=container_id, Image="example", Name="sample", State=state, Env="secret")
            for container_id, state in zip(ids, ["running", "exited", "exited", "running"])
        ]
        details = [
            dict(Id=ids[0], Health="healthy", HealthConfigured=True),
            dict(Id=ids[1], Health=None, HealthConfigured=False),
            dict(Id=ids[2], Health=None, HealthConfigured=True),
        ]
        self.run.side_effect = [
            self.output("\n".join(map(json.dumps, rows))),
            self.output("\n".join(map(json.dumps, details)), error="No such container"),
        ]
        result, = worker.collect("List")
        self.assertEqual((result["Status"], result["Reason"]), ("PARTIAL", "HealthUnavailable"))
        result_rows = result["Observations"]["Rows"]
        self.assertEqual([row["Health"] for row in result_rows],
                         ["healthy", "not-configured", "unavailable", "unavailable"])
        self.assertEqual([row["State"] for row in result_rows], [row["State"] for row in rows])
        self.assertNotIn("secret", json.dumps(result))

    def test_inspect_returns_only_requested_fields_and_published_ports(self):
        data = dict(Id=self.container_id, Image="example", State="running", Health="unhealthy",
                    HealthConfigured=True, Env=["TOKEN=secret"],
                    Ports={"80/tcp": [{"HostIp": "::", "HostPort": "8080"}], "443/tcp": None})
        self.run.return_value = self.output(json.dumps(data))
        result, = worker.collect("Inspect", self.container_id)
        self.assertEqual(result["Observations"], dict(Image="example", State="running", Health="unhealthy",
                         PublishedPorts=[dict(ContainerPort="80/tcp", HostIp="::", HostPort="8080")]))
        argv = self.run.call_args.args[0]
        self.assertEqual(argv[:4], ["docker", "container", "inspect", "--format"])
        self.assertEqual(argv[-2:], ["--", self.container_id])
        self.assertNotIn(".Env", argv[4])

    def test_inspect_disappearance_and_validation(self):
        with self.assertRaises(ValueError):
            worker.collect("Inspect", "a" * 12)
        self.run.assert_not_called()
        self.run.return_value = self.output(error="Error: No such container: " + self.container_id)
        result, = worker.collect("Inspect", self.container_id)
        self.assertEqual((result["Status"], result["Reason"]), ("UNAVAILABLE", "ContainerMissing"))


@unittest.skipUnless(os.environ.get("DEVOPS_T23_NATIVE_DOCKER") == "1", "requires Docker CLI and loopback")
class NativeDockerTemplateTests(unittest.TestCase):
    def test_formats_with_optional_health_and_network_keys_omitted(self):
        container_id = "a" * 64
        detail = {
            "Id": container_id, "Config": {"Image": "example:v1", "Env": ["TOKEN=fixture-secret"]},
            "State": {"Status": "exited"},
        }

        class EngineFixture(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self):
                self.send_response(200)
                self.send_header("API-Version", "1.51")
                self.end_headers()

            def do_GET(self):
                path = self.path.split("?")[0]
                if path.endswith("/containers/json"):
                    data = [{"Id": container_id, "Names": ["/fixture"], "Image": "example:v1", "State": "exited"}]
                elif path.endswith("/containers/" + container_id + "/json"):
                    data = detail
                elif path.endswith("/version"):
                    data = {"Version": "27.5.1", "ApiVersion": "1.51"}
                else:
                    self.send_error(404)
                    return
                body = json.dumps(data).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        with tempfile.TemporaryDirectory() as config, http.server.ThreadingHTTPServer(("127.0.0.1", 0), EngineFixture) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with patch.dict(os.environ, {
                    "DOCKER_CONFIG": config, "DOCKER_CONTEXT": "", "DOCKER_HOST": f"tcp://127.0.0.1:{server.server_port}",
                    "DOCKER_TLS_VERIFY": "", "DOCKER_TLS": "", "DOCKER_API_VERSION": "", "NO_PROXY": "127.0.0.1",
                }):
                    self.assertTrue(worker.check_daemon()["Observations"]["Accessible"])
                    context, error = worker.docker_command("context", "inspect", "--format", "{{.Name}} {{.Endpoints.docker.Host}}")
                    self.assertIsNone(error)
                    self.assertEqual(context, f"default tcp://127.0.0.1:{server.server_port}")
                    listed, = worker.collect("List")
                    self.assertEqual(listed["Status"], "OK", listed)
                    self.assertEqual(listed["Observations"]["Rows"][0]["Health"], "not-configured")
                    inspected, = worker.collect("Inspect", container_id)
                    self.assertEqual(inspected["Observations"], dict(
                        Image="example:v1", State="exited", Health="not-configured", PublishedPorts=[],
                    ))
                    detail["Config"]["Healthcheck"] = {"Test": ["CMD", "fixture-health-secret"]}
                    detail["State"] = {"Status": "running", "Health": {"Status": "healthy"}}
                    detail["NetworkSettings"] = {"Ports": {
                        "80/tcp": [{"HostIp": "::", "HostPort": "8080"}], "443/tcp": None,
                    }}
                    inspected, = worker.collect("Inspect", container_id)
                    self.assertEqual(inspected["Observations"], dict(
                        Image="example:v1", State="running", Health="healthy",
                        PublishedPorts=[dict(ContainerPort="80/tcp", HostIp="::", HostPort="8080")],
                    ))
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    unittest.main()
