"""T19 worker fixtures. No public targets or live sockets are used."""

import errno
import importlib.util
import io
import json
import socket
import subprocess
import sys
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("worker", sys.argv.pop(1))
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def output(value, code=0, stderr=b""):
    return subprocess.CompletedProcess([], code, value.encode("utf-8"), stderr)


class NetworkWorkerTests(unittest.TestCase):
    def test_ipv6_interfaces_and_multiple_default_routes(self):
        rows = worker.parse_interfaces('[{"ifname":"eth0","operstate":"UP","flags":["UP"],'
                                       '"addr_info":[{"family":"inet6","local":"2001:db8::1","prefixlen":64}]}]')
        self.assertEqual(rows[0]["Addresses"][0], {"Address": "2001:db8::1", "Family": 6, "PrefixLength": 64})
        routes = worker.parse_routes('[{"dst":"default","gateway":"fe80::1","dev":"eth0"},'
                                     '{"dst":"default","nexthops":[{"gateway":"fe80::2","dev":"eth1"}]}]', 6)
        self.assertEqual([row["Default"] for row in routes], [True, True])
        self.assertEqual(routes[1]["NextHops"][0]["Gateway"], "fe80::2")

    def test_partial_routes_distinguish_empty_from_parse_failure(self):
        with patch.object(subprocess, "run", side_effect=[output("[]"), output("[]"), output("{}")]):
            record = worker.interfaces_routes()
        self.assertEqual(record["Status"], "Partial")
        self.assertEqual(record["Observations"]["IPv4Routes"]["Observations"]["Rows"], [])
        self.assertEqual(record["Observations"]["IPv6Routes"]["Status"], "MalformedOutput")

    def test_native_missing_tool_and_permissions_are_distinct(self):
        for failure, status in ((FileNotFoundError(), "ToolUnavailable"),
                                (PermissionError(), "Restricted"),
                                (subprocess.TimeoutExpired("ip", 3), "TimedOut")):
            with self.subTest(status=status), patch.object(subprocess, "run", side_effect=failure):
                self.assertEqual(worker.interfaces_routes()["Status"], status)
        with patch.object(subprocess, "run", return_value=output("", 1, b"Operation not permitted")):
            self.assertEqual(worker.listeners(22)["Status"], "Restricted")

    def test_resolution_preserves_ipv4_ipv6_and_reports_negative_outcomes(self):
        both = output('[["::1",0,0,0],["127.0.0.1",0],["::1",0,0,0]]')
        with patch.object(subprocess, "run", return_value=both) as resolve:
            found = worker.lookup("localhost.")
        self.assertEqual(resolve.call_args[0][0][-1], "localhost.")
        self.assertEqual([item["Family"] for item in found["Observations"]["Addresses"]], [6, 4])
        for response, status in ((output("", 2), "NoResult"), (output("", 3), "ResolutionError"),
                                 (output("[]"), "NoResult"), (output("{}"), "MalformedOutput")):
            with self.subTest(status=status), patch.object(subprocess, "run", return_value=response):
                self.assertEqual(worker.lookup("fixture.test")["Status"], status)
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("resolver", 4)):
            self.assertEqual(worker.lookup("fixture.test")["Status"], "TimedOut")

    def test_one_tcp_endpoint_and_outcome_classification(self):
        cases = [(None, "OK"), (OSError(errno.ECONNREFUSED, "stub"), "Refused"),
                 (socket.timeout(), "TimedOut"), (OSError(errno.ETIMEDOUT, "stub"), "TimedOut"),
                 (OSError(errno.ENETUNREACH, "stub"), "ConnectionError")]
        for failure, status in cases:
            with self.subTest(status=status), patch.object(socket, "socket") as create:
                connection = create.return_value
                connection.connect.side_effect = failure
                obtained = worker.tcp_connect("::1", 22, True)
                self.assertEqual(obtained["Status"], status)
                self.assertEqual(obtained["Observations"]["Tested"]["Address"], "::1")
                create.assert_called_once_with(socket.AF_INET6, socket.SOCK_STREAM)
                connection.connect.assert_called_once_with(("::1", 22, 0, 0))
                connection.settimeout.assert_called_once_with(4)
        with patch.object(socket, "socket") as create:
            no_address = worker.result("NoResult", "No usable address.")
            self.assertEqual(worker.tcp_connect("fixture.test", 22, False, no_address)["Status"], "ResolutionFailed")
            create.assert_not_called()

    def test_quick_reuses_one_lookup_and_tests_only_first_address(self):
        found = worker.result("OK", None, Addresses=[
            {"Address": "::1", "Family": 6, "ScopeId": 0},
            {"Address": "127.0.0.1", "Family": 4, "ScopeId": 0},
        ])
        stream = io.StringIO()
        with patch.object(worker, "interfaces_routes", return_value=worker.result("Partial", "fixture")), \
                patch.object(worker, "lookup", return_value=found) as resolve, \
                patch.object(socket, "socket") as create, redirect_stdout(stream):
            worker.main({"Check": "Quick", "Destination": "localhost", "Port": 22, "Literal": False})
        records = [json.loads(line.split(" ", 1)[1]) for line in stream.getvalue().splitlines()]
        self.assertEqual([record["Check"] for record in records], ["Interfaces", "DNS", "TCP"])
        resolve.assert_called_once_with("localhost")
        create.return_value.connect.assert_called_once_with(("::1", 22, 0, 0))

    def test_listener_bind_types_and_no_match_require_both_families(self):
        ipv4 = "LISTEN 0 2 127.0.0.1:22 0.0.0.0:*\nLISTEN 0 2 0.0.0.0:23 0.0.0.0:*\n"
        ipv6 = "LISTEN 0 2 [::]:22 [::]:*\nLISTEN 0 2 [2001:db8::1]:22 [::]:*\n"
        with patch.object(subprocess, "run", side_effect=[output(ipv4), output(ipv6)]):
            record = worker.listeners(22)
        self.assertEqual(record["Observations"]["ProcessDetailsStatus"], "NotCollected")
        self.assertEqual(record["Observations"]["IPv4"]["Observations"]["Rows"][0]["Bind"], "Loopback")
        self.assertEqual([row["Bind"] for row in record["Observations"]["IPv6"]["Observations"]["Rows"]],
                         ["Wildcard", "Specific"])
        with patch.object(subprocess, "run", side_effect=[output(ipv4), output(ipv6)]):
            self.assertEqual(worker.listeners(2222)["Status"], "NoMatch")
        with patch.object(subprocess, "run", side_effect=[output(ipv4), output("invalid")]):
            self.assertEqual(worker.listeners(2222)["Status"], "Partial")


if __name__ == "__main__":
    unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout))
