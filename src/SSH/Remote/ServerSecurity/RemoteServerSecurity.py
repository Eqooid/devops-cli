import base64
import ctypes
import errno
import grp
import ipaddress
import json
import os
import pwd
import re
import shutil
import stat
import subprocess
import sys


def finding(status, reason, **observed):
    return {"Status": status, "Reason": reason, "Observations": observed}


def run(args):
    return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          encoding="utf-8", errors="replace", timeout=45 if args[0] == "/usr/bin/sudo" else 5,
                          env=dict(os.environ, LC_ALL="C"))


def audit_command(args, privileged):
    if privileged:
        args = ["/usr/bin/sudo", "-p", "DEVOPS_SUDO_PASSWORD:", "--"] + args
    return run(args)


def read_failure(output):
    if re.search(r"permission denied|operation not permitted|access denied|"
                 r"must be root|need to be root|requires root|not in the sudoers|not allowed to execute|"
                 r"a password is required|incorrect password|no password was provided|"
                 r"a terminal is required|authentication failure|password attempts", output.stderr, re.I):
        return "RESTRICTED", "The SSH account lacks permission for this read."
    return "UNAVAILABLE", "The read failed (exit {}).".format(output.returncode)


def firewall(privileged=False):
    observed = {"Backend": "UFW", "Scope": "UFW status and configured host inbound rules; "
                "other host and upstream filtering are outside this query."}
    tool = shutil.which("ufw", path=os.defpath + ":/usr/sbin:/sbin")
    if not tool:
        return finding("UNAVAILABLE", "UFW tooling is unavailable; check which firewall backend is in use.",
                       **observed)
    output = audit_command([tool, "status", "verbose"], privileged)
    if output.returncode:
        status, reason = read_failure(output)
        return finding(status, reason + " Ask an authorized operator to verify UFW status and rules.", **observed)
    active = re.search(r"^Status:\s+(active|inactive)\s*$", output.stdout, re.M)
    if not active:
        return finding("UNAVAILABLE", "UFW did not report a recognizable status.", **observed)
    observed["State"] = active.group(1)
    if observed["State"] == "inactive":
        return finding("WARN", "UFW reports inactive. Verify which host or upstream filtering applies.",
                       **observed)
    policy = re.search(r"^Default: +([a-z]+) +\(incoming\)", output.stdout, re.M)
    lines = output.stdout.splitlines()
    header = next((i for i, line in enumerate(lines) if re.fullmatch(r"To\s+Action\s+From\s*", line)), None)
    rules = []
    unknown = False
    table = lines[header + 2:] if header is not None else []
    for line in table:
        if not line.strip():
            continue
        row = re.search(r"\s{2,}(ALLOW|DENY|REJECT|LIMIT) (IN|OUT|FWD)\s{2,}", line)
        if not row:
            unknown = True
        elif row.group(2) == "IN":
            rules.append(line.strip())
    observed.update(InboundPolicy=policy.group(1) if policy else None, InboundRules=rules[:300])
    if policy is None or unknown or len(rules) > 300 or (header is None and any(
            re.search(r"\b(?:IN|OUT|FWD)\b", line) for line in lines)):
        return finding("PARTIAL", "Some UFW policy or rule evidence could not be verified or exceeded the display limit.",
                       **observed)
    if policy.group(1) not in ("deny", "reject"):
        return finding("WARN", "The default UFW inbound policy is permissive or unfamiliar. Review the inbound policy.",
                       **observed)
    return finding("PASS", "UFW is active with a deny or reject inbound default. Review the listed exceptions.",
                   **observed)


def ssh_settings(text):
    boolean = ("yes", "no")
    fields = {
        "passwordauthentication": ("PasswordAuthentication", boolean),
        "kbdinteractiveauthentication": ("KbdInteractiveAuthentication", boolean),
        "challengeresponseauthentication": ("KbdInteractiveAuthentication", boolean),
        "usedns": ("UseDNS", boolean),
        "permitrootlogin": ("PermitRootLogin", boolean + ("prohibit-password", "without-password", "forced-commands-only")),
    }
    settings = {}
    for line in text.splitlines():
        key, _, value = line.partition(" ")
        if key in fields and value in fields[key][1]:
            settings[fields[key][0]] = value
    return settings


ROOT_MODES = {
    "yes": "PermitRootLogin permits root login subject to the remaining authentication policy.",
    "prohibit-password": "Root password and keyboard-interactive login are disabled; other methods can remain.",
    "without-password": "Root password and keyboard-interactive login are disabled; other methods can remain.",
    "forced-commands-only": "Root public-key login can be allowed for keys configured with a forced command.",
    "no": "PermitRootLogin disables root login in the scope of this setting.",
}


def ssh_context(account):
    connection = os.environ.get("SSH_CONNECTION", "").split()
    if len(connection) != 4 or not re.fullmatch(r"[^,\s=]+", account):
        return None
    peer, _, local, port = connection
    try:
        ipaddress.ip_address(peer)
        ipaddress.ip_address(local)
        if not re.fullmatch(r"[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
            return None
    except ValueError:
        return None
    return "user={},host={},addr={},laddr={},lport={}".format(account, peer, peer, local, port)


def ssh_configuration(privileged=False):
    tool = shutil.which("sshd", path=os.defpath + ":/usr/sbin:/sbin")
    if not tool:
        return finding("UNAVAILABLE", "sshd tooling is unavailable.")
    mode = "-G"
    output = audit_command([tool, mode], privileged)
    if re.search(r"(unknown|illegal|invalid) option\s+--\s+['\"]?G\b", output.stderr, re.I):
        mode = "-T"
        output = audit_command([tool, mode], privileged)
    observed = {"Source": "sshd " + mode + " against the on-disk default configuration",
                "Scope": "Daemon startup overrides and whether the running daemon loaded these values are unverified."}
    if output.returncode:
        status, reason = read_failure(output)
        if "no hostkeys available" in output.stderr.lower() and status == "UNAVAILABLE":
            reason = "sshd could not find usable host keys; key access or availability could not be verified."
            observed["PrivilegedReadMayHelp"] = not privileged
        return finding(status, reason + " Ask an authorized operator to verify the daemon configuration.", **observed)
    settings = ssh_settings(output.stdout)
    if not settings:
        return finding("UNAVAILABLE", "sshd returned no usable authentication settings.", **observed)
    observed["Global"] = settings
    try:
        account = pwd.getpwuid(os.geteuid()).pw_name
        context = ssh_context(account)
    except KeyError:
        context = None
    if settings.get("UseDNS") != "no" or not context:
        root_mode = settings.get("PermitRootLogin")
        if root_mode in ROOT_MODES:
            observed["GlobalRootInterpretation"] = ROOT_MODES[root_mode]
        return finding("PARTIAL", "Only global values were verified. The account, connection addresses or "
                       "resolved client hostname could not be established for Match evaluation.", **observed)
    observed["Scope"] += " Match evaluation uses this SSH connection's addresses and local port; routing domain is unverified."
    for label, user in (("SSHUser", account), ("Root", "root")):
        try:
            contextual = audit_command([tool, mode, "-C", ssh_context(user)], privileged)
        except subprocess.TimeoutExpired:
            observed[label + "ContextIssue"] = "The contextual read timed out."
            continue
        if contextual.returncode:
            status, observed[label + "ContextIssue"] = read_failure(contextual)
            if status == "RESTRICTED":
                observed["PrivilegedReadMayHelp"] = not privileged
        else:
            observed[label] = ssh_settings(contextual.stdout)
    user = observed.get("SSHUser", {})
    root = observed.get("Root", {}).get("PermitRootLogin")
    password = user.get("PasswordAuthentication")
    keyboard = user.get("KbdInteractiveAuthentication")
    if root in ROOT_MODES:
        observed["RootInterpretation"] = ROOT_MODES[root]
    if password == "yes" or keyboard == "yes":
        observed["PasswordLikeMethods"] = ("Password or keyboard-interactive authentication is enabled. "
                                          "Authentication methods and PAM determine what can actually succeed.")
    if password not in ("yes", "no") or keyboard not in ("yes", "no") or root not in ROOT_MODES:
        return finding("PARTIAL", "Some contextual authentication settings remain unverified. Review the daemon "
                       "configuration for the intended account and connection.", **observed)
    if password == keyboard == root == "no":
        return finding("PASS", "The on-disk configuration disables password and keyboard-interactive authentication "
                       "for this account context, and disables root login in the evaluated root context.", **observed)
    return finding("WARN", "The evaluated settings allow an authentication method worth reviewing. Check the "
                   "daemon settings and authentication policy for the intended account and connection.", **observed)


def account_name(number, lookup, field):
    try:
        return getattr(lookup(number), field)
    except KeyError:
        return str(number)


def identity():
    uid, gid = os.geteuid(), os.getegid()
    return finding("PASS", "Effective SSH identity and groups were read. Group membership alone does not establish "
                   "authorization for privileged operations.", User=account_name(uid, pwd.getpwuid, "pw_name"), UID=uid,
                   PrimaryGroup=account_name(gid, grp.getgrgid, "gr_name"), GID=gid,
                   Groups=[account_name(group, grp.getgrgid, "gr_name") for group in sorted(set(os.getgroups()) | {gid})])


def effective_access(path, mode):
    # On older Ubuntu kernels, flags=0 also avoids libc's AT_EACCESS ACL emulation.
    at_fdcwd, at_eaccess = -100, 0x200
    flags = 0 if os.getuid() == os.geteuid() and os.getgid() == os.getegid() else at_eaccess
    access = ctypes.CDLL(None, use_errno=True).faccessat
    access.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_int)
    if access(at_fdcwd, os.fsencode(path), mode, flags) == 0:
        return 0
    return ctypes.get_errno()


def directory(path):
    observed = {"Path": path}
    try:
        metadata = os.stat(path)
    except OSError as error:
        reason = "{}.".format(error.strerror.rstrip("."))
        if error.errno in (errno.EACCES, errno.EPERM):
            observed["PathState"] = "Inaccessible"
            return finding("RESTRICTED", reason + " Check search access to the parent directories.", **observed)
        if error.errno in (errno.ENOENT, errno.ENOTDIR):
            observed["PathState"] = "Absent" if error.errno == errno.ENOENT else "NonDirectoryAncestor"
            return finding("WARN", reason + " Verify the intended path and whether the deployment will create it.",
                           **observed)
        observed["PathState"] = "Unknown"
        return finding("UNAVAILABLE", reason, **observed)
    observed.update(PathState="Present", Type=stat.filemode(metadata.st_mode)[0],
                    UID=metadata.st_uid, GID=metadata.st_gid, Mode=format(stat.S_IMODE(metadata.st_mode), "04o"),
                    Owner=account_name(metadata.st_uid, pwd.getpwuid, "pw_name"),
                    Group=account_name(metadata.st_gid, grp.getgrgid, "gr_name"))
    if not stat.S_ISDIR(metadata.st_mode):
        return finding("WARN", "The supplied path exists and resolves to a non-directory. Verify the intended path.",
                       **observed)
    observed["Type"] = "Directory"
    denied = (errno.EACCES, errno.EPERM, errno.EROFS)
    incomplete = False
    for name, mode in (("CanTraverse", os.X_OK), ("CanWrite", os.W_OK)):
        error = effective_access(path, mode)
        observed[name] = not error if not error or error in denied else None
        if error:
            observed[name + "Reason"] = os.strerror(error)
            incomplete |= error not in denied
    try:
        current = os.stat(path)
    except OSError as error:
        return finding("PARTIAL", "The path could not be rechecked after the access probe ({}).".format(
            error.strerror), **observed)
    if (current.st_dev, current.st_ino) != (metadata.st_dev, metadata.st_ino):
        return finding("PARTIAL", "The path changed during inspection.", **observed)
    if incomplete:
        return finding("PARTIAL", "Metadata was read, but traversal or write access could not be established.", **observed)
    if not (observed["CanTraverse"] and observed["CanWrite"]):
        return finding("FAIL", "The effective SSH account did not pass the write and traversal checks. "
                       "Verify the destination and its access requirements.", **observed)
    return finding("PASS", "The effective SSH account passed the write and traversal checks at inspection time.",
                   **observed)


def main(options):
    privileged = options.get("Privileged", False)
    checks = {"Firewall": lambda: firewall(privileged), "SSHConfiguration": lambda: ssh_configuration(privileged),
              "Identity": identity,
              "DeploymentDirectory": lambda: directory(options["Directory"])}
    for name in options["Checks"]:
        try:
            record = checks[name]()
        except subprocess.TimeoutExpired:
            record = finding("UNAVAILABLE", "The read reached its time limit.")
        except (OSError, KeyError, ValueError):
            record = finding("UNAVAILABLE", "The read could not produce usable evidence.")
        body = base64.b64encode(json.dumps(record, allow_nan=False).encode("ascii")).decode("ascii")
        print("DEVOPS_LOG {} OK 0 {}".format(name, body), flush=True)


if __name__ == "__main__":
    main(json.loads(base64.b64decode(sys.argv[1]).decode("utf-8")))
