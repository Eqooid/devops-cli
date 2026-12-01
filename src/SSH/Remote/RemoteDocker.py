"""Collect allowlisted Docker diagnostics under the current SSH user's permissions."""

import json
import os
import re
import shutil
import subprocess
import sys
import time


CONTAINER_ID = re.compile(r"[0-9a-f]{64}")
LIST_FORMAT = '{"Id":{{json .ID}},"Name":{{json .Names}},"Image":{{json .Image}},"State":{{json .State}}}'
HEALTH_FIELDS = (
    '"Health":{{with (index .State "Health")}}{{json (index . "Status")}}{{else}}null{{end}},'
    '"HealthConfigured":{{with (index .Config "Healthcheck")}}'
    '{{with (index . "Test")}}{{ne (index . 0) "NONE"}}{{else}}false{{end}}{{else}}false{{end}}'
)
HEALTH_FORMAT = '{"Id":{{json .Id}},' + HEALTH_FIELDS + '}'
INSPECT_FORMAT = (
    '{"Id":{{json .Id}},"Image":{{json .Config.Image}},"State":{{json .State.Status}},'
    + HEALTH_FIELDS
    + ',"Ports":{{with (index . "NetworkSettings")}}{{json (index . "Ports")}}{{else}}null{{end}}}'
)


def finding(check, status="OK", reason=None, **observations):
    return dict(Check=check, Status=status, Reason=reason, Observations=observations)


def docker_command(*args):
    try:
        completed = subprocess.run(
            ["docker", *args], capture_output=True, encoding="utf-8", errors="replace",
            timeout=5, env=dict(os.environ, LC_ALL="C", NO_COLOR="1"),
        )
    except FileNotFoundError:
        return "", "DockerMissing"
    except subprocess.TimeoutExpired:
        return "", "TimedOut"
    except OSError:
        return "", "CommandFailed"
    output = completed.stdout.strip()
    if completed.returncode == 0:
        return output, None
    diagnostic = completed.stderr.lower()
    if args[:2] == ("compose", "version") and re.search(
        r"['\x60]compose['\x60] is not a docker command|unknown command:.*docker compose", diagnostic
    ):
        return "", "ComposeMissing"
    if re.search(r"permission denied|access denied|authorization denied|\bforbidden\b|\bunauthorized\b", diagnostic):
        return output, "PermissionDenied"
    if re.search(r"cannot connect|connection refused|connection reset|dial (?:unix|tcp)|error during connect|\bis the docker daemon running\b", diagnostic):
        return output, "DaemonConnectionFailed"
    if args[:2] == ("container", "inspect") and re.search(r"no such (?:container|object)", diagnostic):
        return output, "ContainerMissing"
    return output, "CommandFailed"


def failed(check, reason, **observations):
    status = {
        "DockerMissing": "UNAVAILABLE",
        "ComposeMissing": "UNAVAILABLE",
        "DaemonConnectionFailed": "UNAVAILABLE",
        "PermissionDenied": "RESTRICTED",
        "ContainerMissing": "UNAVAILABLE",
    }.get(reason, "FAILED")
    return finding(check, status, reason, **observations)


def check_docker():
    if not shutil.which("docker"):
        return [
            failed("DockerCli", "DockerMissing", Available=False),
            finding("Compose", "SKIPPED", "DockerMissing"),
            finding("Daemon", "SKIPPED", "DockerMissing"),
        ]
    version, error = docker_command("--version")
    cli = failed("DockerCli", error, Available=True) if error else finding("DockerCli", Available=True, Version=version)
    version, error = docker_command("compose", "version")
    compose = failed("Compose", error, Available=False if error == "ComposeMissing" else None) if error else (
        finding("Compose", Available=True, Version=version)
    )
    _, error = docker_command("info", "--format", "{{.ServerVersion}}")
    daemon = failed("Daemon", error) if error else finding("Daemon", Accessible=True)
    return [cli, compose, daemon]


def health(row):
    if row["HealthConfigured"] is False:
        return "not-configured"
    if row["Health"] in ("healthy", "unhealthy", "starting"):
        return row["Health"]
    return "unavailable"


def list_containers():
    output, error = docker_command("container", "ls", "--all", "--no-trunc", "--format", LIST_FORMAT)
    if error:
        return failed("Containers", error)
    try:
        rows = [json.loads(line) for line in output.splitlines()]
        for index, row in enumerate(rows):
            if not CONTAINER_ID.fullmatch(row["Id"]) or not all(
                isinstance(row[field], str) for field in ("Name", "Image", "State")
            ):
                raise ValueError()
            rows[index] = {field: row[field] for field in ("Id", "Name", "Image", "State")}
    except (TypeError, ValueError, KeyError):
        return failed("Containers", "InvalidDockerOutput")
    if not rows:
        return finding("Containers", "EMPTY", "NoContainers", Rows=[])

    by_id = {row["Id"]: row for row in rows}
    for row in rows:
        row["Health"] = "unavailable"
    ids = list(by_id)
    deadline = time.monotonic() + 8
    for start in range(0, len(ids), 100):
        if time.monotonic() >= deadline:
            break
        batch = ids[start:start + 100]
        output, _ = docker_command("container", "inspect", "--format", HEALTH_FORMAT, "--", *batch)
        for line in output.splitlines():
            try:
                detail = json.loads(line)
                if detail["Id"] in batch:
                    by_id[detail["Id"]]["Health"] = health(detail)
            except (TypeError, ValueError, KeyError):
                continue
    if any(row["Health"] == "unavailable" for row in rows):
        return finding("Containers", "PARTIAL", "HealthUnavailable", Rows=rows)
    return finding("Containers", Rows=rows)


def inspect_container(container_id):
    output, error = docker_command("container", "inspect", "--format", INSPECT_FORMAT, "--", container_id)
    if error:
        return failed("ContainerInspection", error)
    try:
        row = json.loads(output)
        if row["Id"] != container_id or not all(isinstance(row[field], str) for field in ("Image", "State")):
            raise ValueError()
        status = health(row)
        ports = [
            dict(ContainerPort=port, HostIp=binding["HostIp"], HostPort=binding["HostPort"])
            for port, bindings in (row["Ports"] or {}).items()
            for binding in (bindings or [])
            if binding["HostPort"]
        ]
    except (AttributeError, TypeError, ValueError, KeyError):
        return failed("ContainerInspection", "InvalidDockerOutput")
    observations = dict(Image=row["Image"], State=row["State"], Health=status, PublishedPorts=ports)
    if status == "unavailable":
        return finding("ContainerInspection", "PARTIAL", "HealthUnavailable", **observations)
    return finding("ContainerInspection", **observations)


def collect(operation, container_id=None):
    if operation == "Inspect" and not CONTAINER_ID.fullmatch(container_id or ""):
        raise ValueError("Invalid container ID")
    if operation == "List":
        return [list_containers()]
    if operation == "Inspect":
        return [inspect_container(container_id)]
    checks = check_docker()
    if operation == "Quick":
        daemon = checks[-1]
        checks.append(list_containers() if daemon["Status"] == "OK" else
                      finding("Containers", "SKIPPED", "DaemonAccessRequired"))
    return checks


if __name__ == "__main__":
    print(json.dumps({"Checks": collect(*sys.argv[1:])}))
