"""Plan and apply a fresh Docker installation through Ubuntu APT."""

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile


REPO = "https://download.docker.com/linux/ubuntu"
FINGERPRINT = "9DC858229FC7DD38854AE2D88D81803C0EBFCD88"
RELEASES = {"22.04": "jammy", "24.04": "noble", "26.04": "resolute", "26.10": "stonking"}
ARCHITECTURES = {"amd64", "arm64", "armhf", "s390x", "ppc64el"}
PACKAGES = ("docker-ce", "docker-ce-cli", "containerd.io", "docker-buildx-plugin", "docker-compose-plugin")
RELATED = set(PACKAGES) | {
    "docker", "docker.io", "docker-compose", "docker-compose-v2", "docker-doc", "docker-buildx",
    "podman-docker", "containerd", "runc", "docker-ce-rootless-extras", "docker-desktop", "moby-engine",
    "moby-cli", "moby-containerd", "moby-runc", "moby-compose", "moby-buildx",
}
APT = Path("/etc/apt")
SOURCES = APT / "sources.list.d"
SOURCE = SOURCES / "docker.sources"
KEY = APT / "keyrings/docker.asc"
APT_OPTIONS = [
    "-o", "Dir::Cache::pkgcache=", "-o", "Dir::Cache::srcpkgcache=",
    "-o", "APT::Get::AllowUnauthenticated=false", "-o", "Acquire::AllowInsecureRepositories=false",
    "-o", "Acquire::AllowWeakRepositories=false", "-o", "Acquire::AllowDowngradeToInsecureRepositories=false",
    "-o", "Acquire::https::Verify-Peer=true", "-o", "Acquire::https::Verify-Host=true",
    "-o", "Acquire::https::download.docker.com::Verify-Peer=true",
    "-o", "Acquire::https::download.docker.com::Verify-Host=true",
]
INSTALL_OPTIONS = ["--no-remove", "--no-upgrade", "--no-install-recommends"]
PACKAGE_LINE = re.compile(r"Inst ([a-z0-9.+-]+)(?::[a-z0-9-]+)? \(([0-9A-Za-z.+:~_-]+) (.+) \[([a-z0-9-]+)\]\)")


class SetupError(Exception):
    pass


class PrecheckError(SetupError):
    pass


def command(tool, *args, stage, timeout=None):
    env = {k: v for k, v in os.environ.items() if k.lower() in
           {"http_proxy", "https_proxy", "no_proxy", "home"}}
    env.update(PATH="/usr/sbin:/usr/bin:/sbin:/bin", LC_ALL="C", DEBIAN_FRONTEND="noninteractive")
    executable = tool if tool.startswith("/") else "/usr/bin/" + tool
    try:
        result = subprocess.run([executable, *args], stdin=subprocess.DEVNULL, timeout=timeout,
                                capture_output=True, encoding="utf-8", errors="replace", env=env)
    except subprocess.TimeoutExpired:
        raise PrecheckError(f"{stage} timed out. Check connectivity to Docker's HTTPS repository.") from None
    if result.returncode:
        if "Packages need to be removed" in result.stderr:
            raise SetupError(stage + " would remove existing packages.")
        if "package plan changed" in result.stderr:
            raise SetupError("APT selected a different package transaction. Rerun setup to review and approve the current plan.")
        action = " Check HTTPS access to Docker's repository and the configured APT mirrors." if (
            tool.endswith("/apt-helper") or "update" in args
        ) else ""
        raise PrecheckError(f"{stage} failed (exit {result.returncode}).{action}")
    return result.stdout


def installed_packages():
    output = command("dpkg-query", "-W", "-f=${Package}\t${db:Status-Abbrev}\t${Version}\n",
                     stage="Reading the package database")
    return [{"Name": name, "State": state.strip(), "Version": version}
            for name, state, version in (line.split("\t") for line in output.splitlines())
            if name in RELATED]


def source_text(suite, arch, key=KEY):
    return (f"Types: deb\nURIs: {REPO}\nSuites: {suite}\nComponents: stable\n"
            f"Architectures: {arch}\nSigned-By: {key} {FINGERPRINT}\n")


def source_files():
    return sorted(path for path in SOURCES.iterdir() if re.fullmatch(r"[A-Za-z0-9_.-]+\.(list|sources)", path.name))


def repository_state(expected):
    for directory in (APT, SOURCES, KEY.parent):
        if directory.is_symlink() or (directory.exists() and (
            not directory.is_dir() or directory.stat().st_uid != 0 or directory.stat().st_mode & 0o022
        )):
            raise SetupError(f"Review the ownership or layout of {directory}.")
    for path in [APT / "sources.list", *source_files()]:
        if path == SOURCE:
            continue
        if path.is_file():
            active = "\n".join(line.split("#", 1)[0] for line in path.read_text().splitlines())
            if re.search(r"docker|containerd\.io", active, re.IGNORECASE):
                raise SetupError(f"Review the existing Docker repository in {path}.")
            if re.search(r"(?:trusted|allow-(?:insecure|weak|downgrade-to-insecure))\s*[:=]\s*(?:yes|true|1)\b",
                         active, re.IGNORECASE):
                raise SetupError(f"Review the signature verification settings in {path}.")
    for path in (SOURCE, KEY):
        if path.is_symlink() or (path.exists() and (
            not path.is_file() or path.stat().st_uid != 0 or path.stat().st_mode & 0o022
            or not path.stat().st_mode & 0o004
        )):
            raise SetupError(f"Review the existing APT file {path}.")
    if SOURCE.exists():
        if not KEY.exists() or SOURCE.read_text() != expected:
            raise SetupError(f"Review the existing Docker repository in {SOURCE}.")
        return "Ready"
    return "Key only" if KEY.exists() else "New"


def inspect(target, detection):
    release = {}
    for line in Path("/etc/os-release").read_text().splitlines():
        name, sep, value = line.partition("=")
        if sep:
            release[name] = value.strip("\"'")
    target.update(Release=release.get("VERSION_ID"), Suite=release.get("VERSION_CODENAME"), OS=release.get("ID"))
    tools = ("apt-get", "apt-cache", "apt-config", "dpkg", "dpkg-query")
    target["AptAvailable"] = all(Path("/usr/bin", tool).is_file() for tool in tools)
    if not target["AptAvailable"]:
        raise SetupError("Required APT or dpkg tools are unavailable.")
    target["Architecture"] = arch = command("dpkg", "--print-architecture", stage="Reading architecture").strip()
    target["ExistingPackages"] = packages = installed_packages()
    installed = {p["Name"] for p in packages if len(p["State"]) == 2 and p["State"][1] == "i"}
    if detection == "Present" or {"docker-ce", "docker-ce-cli", "docker-compose-plugin"} <= installed or (
        "docker.io" in installed and installed.intersection({"docker-compose", "docker-compose-v2", "docker-compose-plugin"})
    ):
        return
    if target["OS"] != "ubuntu" or not target["Suite"] or RELEASES.get(target["Release"]) != target["Suite"] or arch not in ARCHITECTURES:
        raise SetupError("This Ubuntu release or APT architecture is outside the supported setup targets.")
    if detection != "Missing" or packages:
        raise SetupError("Existing or partial Docker/containerd state requires review.")
    for tool in ("docker", "docker-compose", "dockerd", "containerd", "runc"):
        if shutil.which(tool):
            raise SetupError(f"An existing {tool} executable requires review.")
    for location in (
        "/snap/docker/current", "/snap/bin/docker", "/etc/docker", "/var/lib/docker",
        "/etc/containerd", "/var/lib/containerd", "/run/docker.sock", "/etc/default/docker",
        "/etc/systemd/system/docker.service", "/etc/systemd/system/docker.service.d",
        "/etc/systemd/system/docker.socket", "/etc/systemd/system/docker.socket.d",
        "/etc/systemd/system/containerd.service", "/etc/systemd/system/containerd.service.d",
        "/lib/systemd/system/docker.service", "/lib/systemd/system/containerd.service",
    ):
        path = Path(location)
        if path.exists() or path.is_symlink():
            raise SetupError(f"Existing Docker or containerd state at {location} requires review.")
    if not Path("/usr/bin/sudo").is_file() or not Path("/run/systemd/system").is_dir():
        raise SetupError("Quick Docker Setup requires sudo and an active systemd host.")
    if command("dpkg", "--audit", stage="Checking dpkg state").strip():
        raise SetupError("dpkg has unfinished package operations.")
    layout = command("apt-config", "shell", "MAIN", "Dir::Etc::sourcelist/f", "PARTS",
                     "Dir::Etc::sourceparts/d", "LISTS", "Dir::State::lists/d",
                     "STATUS", "Dir::State::status/f", stage="Checking APT layout")
    if shlex.split(layout) != ["MAIN=/etc/apt/sources.list", "PARTS=/etc/apt/sources.list.d/",
                              "LISTS=/var/lib/apt/lists/", "STATUS=/var/lib/dpkg/status"]:
        raise SetupError("Quick Docker Setup requires the standard Ubuntu APT path layout.")
    expected = source_text(target["Suite"], arch)
    target["Repository"] = repository_state(expected)
    return expected


def download_key(scratch):
    key = scratch / "docker-key.download"
    # APT falls back between address families. urllib's socket timeout applied to each address.
    command("/usr/lib/apt/apt-helper", *APT_OPTIONS, "-o", "Acquire::https::Timeout=6",
            "-o", "Acquire::https::AllowRedirect=false", "-o", "Acquire::Retries=0",
            "download-file", REPO + "/gpg", str(key), stage="Downloading the Docker signing key", timeout=25)
    with key.open("rb") as stream:
        data = stream.read(65537)
    if len(data) > 65536 or not data.startswith(b"-----BEGIN PGP PUBLIC KEY BLOCK-----"):
        raise PrecheckError("Docker's signing key response was invalid. Check the host's HTTPS proxy or mirror.")
    return data


def refresh(options, stage):
    command("apt-get", *APT_OPTIONS, *options, "-o", "APT::Update::Error-Mode=any",
            "-o", "APT::Get::List-Cleanup=false", "update", stage=stage)


def resolve(options, suite, arch):
    output = command("apt-get", *APT_OPTIONS, *options, "--simulate", "--no-upgrade", "--no-install-recommends",
                     "install", *PACKAGES, stage="Resolving the Docker package plan")
    plan = []
    for line in output.splitlines():
        if line.startswith(("Remv ", "Purg ")):
            raise SetupError(f"APT proposed removing {line.split()[1]}.")
        if line.startswith("Inst "):
            match = PACKAGE_LINE.fullmatch(line)
            if not match:
                if re.match(r"Inst \S+ \[[^\]]+\]", line):
                    raise SetupError(f"APT proposed an upgrade to {line.split()[1]}.")
                raise PrecheckError("APT returned an unrecognized install record. Check the APT simulation output on the host.")
            name, version, origin, architecture = match.groups()
            plan.append(dict(Name=name, Version=version, Architecture=architecture, Origin=origin))
    by_name = {item["Name"]: item for item in plan}
    if len(plan) != len(by_name) or not set(PACKAGES) <= by_name.keys():
        raise PrecheckError("APT did not resolve all five Docker packages. Check that the configured sources provide their dependencies.")
    origins = command("apt-cache", *APT_OPTIONS, *options, "madison", *PACKAGES, stage="Checking Docker package origins")
    entries = [tuple(part.strip() for part in line.split("|")) for line in origins.splitlines()]
    for name in PACKAGES:
        version = by_name[name]["Version"]
        selected = {parts[2] for parts in entries if len(parts) == 3 and parts[:2] == (name, version)}
        if selected != {f"{REPO} {suite}/stable {arch} Packages"}:
            raise PrecheckError(f"APT cannot establish {name} comes exclusively from Docker's signed repository. Review the configured package sources.")
    return sorted(plan, key=lambda item: item["Name"])


def preview(scratch, key, suite, arch):
    temp_key = scratch / "docker.asc"
    temp_key.write_bytes(key)
    temp_key.chmod(0o644)
    sources = scratch / "sources"
    sources.mkdir(mode=0o700)
    source = sources / SOURCE.name
    source.write_text(source_text(suite, arch, temp_key))
    for path in source_files():
        if path != SOURCE:
            shutil.copyfile(path, sources / path.name)
    lists = scratch / "lists"
    lists.mkdir()
    options = ["-o", f"Dir::State::lists={lists}", "-o", f"Dir::Etc::sourcelist={APT / 'sources.list'}",
               "-o", f"Dir::Etc::sourceparts={sources}"]
    config = scratch / "preview.conf"
    config.write_text("".join(f"#clear APT::Update::{hook};\n" for hook in
                              ("Pre-Invoke", "Post-Invoke", "Post-Invoke-Success")))
    emit(Stage="Refreshing temporary APT metadata")
    refresh(options + ["-c", str(config)], "Reading signed APT package metadata")
    emit(Stage="Resolving the package plan")
    return resolve(options, suite, arch)


def publish(path, data):
    # Publish a complete file without replacing another writer's configuration.
    with tempfile.NamedTemporaryFile(dir=path.parent) as staged:
        staged.write(data)
        staged.flush()
        os.fchmod(staged.fileno(), 0o644)
        os.fsync(staged.fileno())
        os.link(staged.name, path)


def install(scratch, plan):
    # APT invokes this under its dpkg lock, before the actual unpack/configure operations.
    hook = scratch / "verify-apt-plan"
    approved = {(row["Name"], row["Version"], row["Architecture"]) for row in plan}
    hook.write_text(f"""#!/usr/bin/python3 -I
import sys

approved = {approved!r}
header, _, operations = sys.stdin.read().partition("\\n\\n")
valid = header.splitlines()[:1] == ["VERSION 3"]
installs = set()
for line in operations.splitlines():
    fields = line.split(None, 8)
    if len(fields) != 9:
        valid = False
        break
    name, old, _, _, _, new, arch, _, operation = fields
    package = (name, new, arch)
    if package not in approved or old != "-":
        valid = False
        break
    if operation.startswith("/"):
        installs.add(package)
    elif operation != "**CONFIGURE**":
        valid = False
if not valid or installs != approved:
    sys.exit("APT package plan changed before dpkg.")
""")
    hook.chmod(0o700)
    versions = {item["Name"]: item["Version"] for item in plan}
    command("apt-get", *APT_OPTIONS, *INSTALL_OPTIONS, "--assume-yes",
            "-o", "Dpkg::Options::=--force-confold", "-o", "DPkg::Lock::Timeout=30",
            "-o", f"DPkg::Pre-Install-Pkgs::={hook}", "-o", f"DPkg::Tools::Options::{hook}::Version=3",
            "install", *(f"{name}={versions[name]}" for name in PACKAGES), stage="Installing the Docker packages")


def emit(**event):
    print("\nDEVOPS_DOCKER_SETUP " + json.dumps(event), flush=True)


def setup(scratch, target, detection, approved=None):
    emit(Stage="Inspecting Ubuntu and APT")
    expected = inspect(target, detection)
    if expected is None:
        if approved:
            raise SetupError("Docker appeared after approval. Start again to inspect the current state.")
        return "Existing"
    emit(Stage="Downloading the Docker signing key")
    key = download_key(scratch)
    if KEY.exists() and KEY.read_bytes() != key:
        raise SetupError(f"The existing Docker signing key differs from the published key in {KEY}.")
    host = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    suite, arch = target["Suite"], target["Architecture"]
    target["Plan"] = plan = preview(scratch, key, suite, arch)
    token = hashlib.sha256(json.dumps([host, target, hashlib.sha256(key).hexdigest()], sort_keys=True).encode()).hexdigest()
    if not approved:
        target["Token"] = token
        return "Ready"
    if token != approved:
        raise SetupError("The target, repository state, or resolved packages changed after approval. Rerun setup to review and approve the current plan.")
    if repository_state(expected) != target["Repository"] or (KEY.exists() and KEY.read_bytes() != key):
        raise SetupError("The repository configuration changed after approval.")
    if not KEY.parent.exists():
        KEY.parent.mkdir(mode=0o755)
        emit(Step="Created /etc/apt/keyrings")
        KEY.parent.chmod(0o755)
    if not KEY.exists():
        publish(KEY, key)
        emit(Step="Published Docker signing key")
    if not SOURCE.exists():
        publish(SOURCE, expected.encode())
        emit(Step="Published Docker APT source")
    print("\nDEVOPS_DOCKER_SETUP_REFRESHING", flush=True)
    refresh([], "Refreshing the system APT indexes")
    emit(Step="Refreshed the system APT indexes")
    target["Plan"] = effective = resolve([], suite, arch)
    if effective != plan:
        raise SetupError("The system APT package plan differs from the approved preview. Rerun setup to review and approve the current plan.")
    emit(Step="Starting approved package transaction")
    print("\nDEVOPS_DOCKER_SETUP_INSTALLING", flush=True)
    install(scratch, effective)
    target["ExistingPackages"] = packages = installed_packages()
    approved_versions = {(row["Name"], row["Version"]) for row in plan if row["Name"] in PACKAGES}
    if not approved_versions <= {(p["Name"], p["Version"]) for p in packages if p["State"] == "ii"}:
        raise SetupError("APT completed but the package database did not verify all five Docker packages.")
    emit(Step="Verified Docker packages in the package database")
    return "Success"


def main(detection, approved=None):
    target = {}
    try:
        with tempfile.TemporaryDirectory(prefix="devops-docker-", dir="/tmp") as temp:
            scratch = Path(temp)
            if approved:
                import fcntl
                # Serialize this action without creating a lock file on the host.
                lock = os.open("/run/lock", os.O_RDONLY | os.O_DIRECTORY)
                try:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        raise SetupError("Another Docker setup is in progress.")
                    scratch.chmod(0o755)  # Allow APT's _apt user to read the preview key.
                    status = setup(scratch, target, detection, approved)
                finally:
                    os.close(lock)
            else:
                status = setup(scratch, target, detection)
        emit(Status=status, **target)
    except SetupError as error:
        if approved:
            try:
                target["ExistingPackages"] = installed_packages()
            except (SetupError, OSError):
                pass
        emit(Status="Failed" if approved or isinstance(error, PrecheckError) else "Blocked", Message=str(error), **target)
    except (OSError, ValueError) as error:
        emit(Status="Failed", Message=f"Could not complete the setup step ({type(error).__name__}). "
             "Check that the required tools and files are available to the SSH user.", **target)


if __name__ == "__main__":
    main(*sys.argv[1:])
