"""Collect allowlisted Docker diagnostics, with an explicit local socket retry."""

import hashlib
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import time


CONTAINER_ID = re.compile(r"[0-9a-f]{64}")
LOCAL_SOCKET = "/var/run/docker.sock"
LOCAL_HOST = "unix://" + LOCAL_SOCKET
DAEMON_CONNECTION_ERROR = re.compile(r"cannot connect|connection refused|connection reset|dial (?:unix|tcp)|error during connect|\bis the docker daemon running\b")
IMAGE_NOT_FOUND = re.compile(r"\bno such (?:image|object)\b")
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


def socket_identity():
    try:
        metadata = os.stat(LOCAL_SOCKET)
        if stat.S_ISSOCK(metadata.st_mode):
            with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as boot:
                identity = f"{boot.read().strip()}:{metadata.st_dev}:{metadata.st_ino}:{metadata.st_ctime_ns}"
            return hashlib.sha256(identity.encode("ascii")).hexdigest()
    except OSError:
        pass
    return None


def local_socket_denied(identity, pinned):
    if not pinned:
        context, error = docker_command("context", "inspect", "--format", "{{.Name}} {{.Endpoints.docker.Host}}")
        if error or context not in (f"default {LOCAL_HOST}", "default unix:///run/docker.sock"):
            return False
        if context != f"default {LOCAL_HOST}" and os.path.realpath("/run/docker.sock") != os.path.realpath(LOCAL_SOCKET):
            return False
    # Verify the kernel's denial without relying on Docker's error wording.
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(1)
            client.connect(LOCAL_SOCKET)
    except PermissionError:
        return socket_identity() == identity
    except OSError:
        pass
    return False


def deployment_sudo_command():
    return ["/usr/bin/sudo", "-H", "-p", "DEVOPS_SUDO_PASSWORD:", "--", "/usr/bin/docker",
            "--config", "/root/.docker", "--host", LOCAL_HOST]


def docker_command(*args, sudo_socket=None, local_daemon=False, deployment=False):
    command = ["docker"]
    if local_daemon:
        command += ["--host", LOCAL_HOST]
    if sudo_socket:
        if socket_identity() != sudo_socket:
            return "", "DaemonIdentityUnverified"
        # A CLI --host flag selects the default context and overrides login defaults.
        command = ["/usr/bin/sudo", "-p", "DEVOPS_SUDO_PASSWORD:", "--",
                   "/usr/bin/docker", "--host", LOCAL_HOST]
        if deployment:
            command = deployment_sudo_command()
    daemon_read = args[0] in ("version", "container")
    identity = socket_identity() if daemon_read and not sudo_socket else None
    try:
        environment = {key: os.environ[key] for key in ('PATH', 'HOME') if key in os.environ} if deployment else dict(os.environ)
        completed = subprocess.run(
            command + list(args), capture_output=True, encoding="utf-8", errors="replace",
            timeout=45 if sudo_socket else 5, env=dict(environment, LC_ALL="C", NO_COLOR="1"),
        )
    except FileNotFoundError:
        return "", "SudoFailed" if sudo_socket else "DockerMissing"
    except subprocess.TimeoutExpired:
        return "", "TimedOut"
    except OSError:
        return "", "CommandFailed"
    if sudo_socket and socket_identity() != sudo_socket:
        return "", "DaemonIdentityUnverified"
    output = completed.stdout.strip()
    if completed.returncode == 0:
        return output, None
    diagnostic = completed.stderr.lower()
    if sudo_socket and diagnostic.startswith("sudo:"):
        return "", "SudoFailed"
    if args[:2] == ("compose", "version") and re.search(
        r"['\x60]compose['\x60] is not a docker command|unknown command:.*docker compose", diagnostic
    ):
        return "", "ComposeMissing"
    if re.search(r"permission denied|access denied|authorization denied|\bforbidden\b|\bunauthorized\b", diagnostic):
        if identity and local_socket_denied(identity, local_daemon):
            return output, ("PermissionDenied", identity)
        return output, "PermissionDenied"
    if DAEMON_CONNECTION_ERROR.search(diagnostic):
        return output, "DaemonConnectionFailed"
    if args[:2] == ("container", "inspect") and re.search(r"no such (?:container|object)", diagnostic):
        return output, "ContainerMissing"
    if deployment and args[:2] == ("image", "inspect") and IMAGE_NOT_FOUND.search(diagnostic):
        return output, "ImageUnavailable"
    return output, "CommandFailed"


def failed(check, reason, **observations):
    if isinstance(reason, tuple):
        reason, observations["SudoSocket"] = reason
    status = {
        "DockerMissing": "UNAVAILABLE",
        "ComposeMissing": "UNAVAILABLE",
        "DaemonConnectionFailed": "UNAVAILABLE",
        "PermissionDenied": "RESTRICTED",
        "ContainerMissing": "UNAVAILABLE",
    }.get(reason, "FAILED")
    return finding(check, status, reason, **observations)


def check_docker(local_daemon=False, skip_compose=False):
    if not shutil.which("docker"):
        checks = [failed("DockerCli", "DockerMissing", Available=False)]
        if not skip_compose:
            checks.append(finding("Compose", "SKIPPED", "DockerMissing"))
        return checks + [finding("Daemon", "SKIPPED", "DockerMissing")]
    version, error = docker_command("--version")
    checks = [failed("DockerCli", error, Available=True) if error else finding("DockerCli", Available=True, Version=version)]
    if not skip_compose:
        version, error = docker_command("compose", "version")
        compose = failed("Compose", error, Available=False if error == "ComposeMissing" else None) if error else (
            finding("Compose", Available=True, Version=version)
        )
        checks.append(compose)
    return checks + [check_daemon(local_daemon=local_daemon)]


def check_daemon(sudo_socket=None, local_daemon=False):
    version, error = docker_command("version", "--format", "{{.Server.Version}}", sudo_socket=sudo_socket,
                                    local_daemon=local_daemon)
    if not error and not version:
        error = "InvalidDockerOutput"
    return failed("Daemon", error) if error else finding("Daemon", Accessible=True)


def deployment_checks(sudo_socket, image, run=None):
    if run is None:
        def run(*args):
            return docker_command(*args, sudo_socket=sudo_socket, deployment=True)

    result = []
    unavailable = None
    for name, args in (('DockerCli', ('--version',)), ('Compose', ('compose', 'version')),
                       ('Daemon', ('version', '--format', '{{.Server.Version}}')),
                       ('ImageCache', ('image', 'inspect', '--format', '{{.Id}}', '--', image))):
        output, reason = ('', unavailable) if unavailable else run(*args)
        if reason in ('SudoFailed', 'DaemonIdentityUnverified', 'TimedOut'):
            unavailable = reason
        valid = re.fullmatch(r'sha256:[a-f0-9]{64}', output) if name == 'ImageCache' else bool(output)
        if reason or not valid:
            result.append(failed(name, reason or 'InvalidDockerOutput'))
        else:
            result.append(finding(name, Available=True, Accessible=True))
    return result


def health(row):
    if row["HealthConfigured"] is False:
        return "not-configured"
    if row["Health"] in ("healthy", "unhealthy", "starting"):
        return row["Health"]
    return "unavailable"


def list_containers(sudo_socket=None):
    output, error = docker_command("container", "ls", "--all", "--no-trunc", "--format", LIST_FORMAT,
                                   sudo_socket=sudo_socket)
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
        output, error = docker_command("container", "inspect", "--format", HEALTH_FORMAT, "--", *batch,
                                       sudo_socket=sudo_socket)
        if error in ("DaemonIdentityUnverified", "SudoFailed"):
            return failed("Containers", error)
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


def inspect_container(container_id, sudo_socket=None):
    output, error = docker_command("container", "inspect", "--format", INSPECT_FORMAT, "--", container_id,
                                   sudo_socket=sudo_socket)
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


def collect(operation, container_id=None, sudo_socket=None, local_daemon=False, skip_compose=False):
    if operation == "Inspect" and not CONTAINER_ID.fullmatch(container_id or ""):
        raise ValueError("Invalid container ID")
    if operation == "List":
        return [list_containers(sudo_socket)]
    if operation == "Inspect":
        return [inspect_container(container_id, sudo_socket)]
    checks = [check_daemon(sudo_socket)] if sudo_socket else check_docker(
        local_daemon=local_daemon, skip_compose=skip_compose)
    if operation == "Quick":
        daemon = checks[-1]
        checks.append(list_containers(sudo_socket) if daemon["Status"] == "OK" else
                      finding("Containers", "SKIPPED", "DaemonAccessRequired"))
    return checks


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[0] == 'DeploymentSudo':
        print("\nDEVOPS_DOCKER " + json.dumps({"Checks": deployment_checks(args[1], args[2])}))
        sys.exit(0)
    sudo_socket = args.pop(1) if args[0] == "Sudo" else None
    if sudo_socket:
        args.pop(0)
        print("\nDEVOPS_DOCKER " + json.dumps({"Checks": collect(*args, sudo_socket=sudo_socket)}))
    else:
        local_daemon = args[0] == "Local"
        if local_daemon:
            args.pop(0)
        skip_compose = args[0] == "SkipCompose"
        if skip_compose:
            args.pop(0)
        print(json.dumps({"Checks": collect(*args, local_daemon=local_daemon, skip_compose=skip_compose)}))
