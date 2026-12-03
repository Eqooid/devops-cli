"""Read-only Ubuntu health measurements emitted as independent JSON records."""

import json
import math
import os
import re
import sys
import time


def measure(issues, label, read):
    try:
        return read()
    except FileNotFoundError:
        issues.append(label + ": source is missing.")
    except PermissionError:
        issues.append(label + ": permission denied.")
    except OSError:
        issues.append(label + ": read failed.")
    except (ValueError, OverflowError):
        issues.append(label + ": missing or invalid data.")
    return None


def positive_count(value):
    count = int(value)
    if count <= 0:
        raise ValueError()
    return count


def identity(issues):
    values = {}
    for field in ("Hostname", "OS", "Uptime"):
        value = os.environ.get("DEVOPS_HEALTH_" + field.upper(), "").strip()
        if value:
            values[field] = value
        else:
            issues.append(field + ": system query failed or returned no value.")
    return values


def cpu_counters():
    with open("/proc/stat", encoding="ascii") as source:
        parts = source.readline().split()
    if len(parts) < 9 or parts[0] != "cpu":
        raise ValueError()
    values = tuple(int(value) for value in parts[1:9])
    if min(values) < 0:
        raise ValueError()
    return values


def cpu_sample():
    start = time.monotonic()
    before = cpu_counters()
    time.sleep(1)
    after = cpu_counters()
    interval = time.monotonic() - start
    deltas = [end - begin for begin, end in zip(before, after)]
    total = sum(deltas)
    if not 0.9 <= interval <= 3 or min(deltas) < 0 or total <= 0:
        raise ValueError()
    # Guest time is already included in user/nice; idle and iowait are not busy.
    busy = total - deltas[3] - deltas[4]
    return {"UtilizationPercent": 100 * busy / total, "SampleSeconds": interval}


def load_averages():
    with open("/proc/loadavg", encoding="ascii") as source:
        values = [float(value) for value in source.readline().split()[:3]]
    if len(values) != 3 or any(not math.isfinite(value) or value < 0 for value in values):
        raise ValueError()
    return dict(zip(("Load1Minute", "Load5Minutes", "Load15Minutes"), values))


def cpu(issues):
    values = {}
    count = measure(issues, "Logical CPU count (nproc)",
                    lambda: positive_count(os.environ.get("DEVOPS_HEALTH_CPU_COUNT", "")))
    if count is not None:
        values["LogicalCPUs"] = count
    values.update(measure(issues, "Load averages", load_averages) or {})
    values.update(measure(issues, "CPU utilization sample", cpu_sample) or {})
    return values


def memory(issues):
    def read_meminfo():
        with open("/proc/meminfo", encoding="ascii") as source:
            return dict(line.rstrip().split(":", 1) for line in source if ":" in line)

    fields = measure(issues, "RAM and swap (/proc/meminfo)", read_meminfo)
    if fields is None:
        return {"SwapStatus": "Unavailable"}

    def read_bytes(key):
        match = re.fullmatch(r"\s*([0-9]+)\s+kB", fields.get(key, ""))
        if not match:
            raise ValueError()
        return int(match[1]) * 1024

    values = {}
    inputs = (("MemTotal", "MemoryTotalBytes"), ("MemAvailable", "MemoryAvailableBytes"),
              ("SwapTotal", "SwapTotalBytes"), ("SwapFree", "SwapFreeBytes"))
    for key, field in inputs:
        value = measure(issues, key, lambda: read_bytes(key))
        if value is not None:
            values[field] = value

    total = values.get("MemoryTotalBytes")
    available = values.get("MemoryAvailableBytes")
    if total == 0:
        issues.append("MemTotal: zero is invalid.")
        values.pop("MemoryTotalBytes")
    if total is not None and available is not None and available > total:
        issues.append("MemAvailable: exceeds total RAM.")
        values.pop("MemoryAvailableBytes")

    total = values.get("SwapTotalBytes")
    free = values.get("SwapFreeBytes")
    values["SwapStatus"] = "Unavailable"
    if total is not None and free is not None:
        if free > total:
            issues.append("SwapFree: exceeds total swap.")
            values.pop("SwapFreeBytes")
        else:
            values["SwapUsedBytes"] = total - free
            values["SwapStatus"] = "NoSwap" if total == 0 else "Configured"
    return values


def mount_field(value):
    # Decode one layer so a literal backslash followed by digits stays literal.
    return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), value)


def mounts():
    result = {}
    with open("/proc/self/mountinfo", encoding="utf-8", errors="surrogateescape") as source:
        for line in source:
            head, tail = line.rstrip("\n").split(" - ", 1)
            fields, fs = head.split(" "), tail.split(" ")
            if len(fields) < 6 or len(fs) < 3:
                raise ValueError()
            result[int(fields[0])] = {
                "MountId": int(fields[0]), "Device": fields[2],
                "FilesystemRoot": mount_field(fields[3]), "MountPoint": mount_field(fields[4]),
                "FilesystemType": fs[0], "Source": mount_field(fs[1]),
            }
    if not result:
        raise ValueError()
    return result


def mounted_filesystem(descriptor, known):
    with open("/proc/self/fdinfo/{}".format(descriptor), encoding="ascii") as source:
        for line in source:
            if line.startswith("mnt_id:"):
                match = known.get(int(line.split()[1]))
                if match:
                    return match
    raise ValueError()


def filesystem_counts(stats, row, issues, label):
    if 0 < stats.f_frsize and 0 <= stats.f_bavail <= stats.f_bfree <= stats.f_blocks:
        used = stats.f_blocks - stats.f_bfree
        denominator = used + stats.f_bavail
        row.update(TotalBytes=stats.f_blocks * stats.f_frsize, UsedBytes=used * stats.f_frsize,
                   AvailableBytes=stats.f_bavail * stats.f_frsize)
        if denominator:
            row["UsagePercent"] = (100 * used + denominator - 1) // denominator
        else:
            issues.append(label + " space percentage: no usable blocks.")
    else:
        issues.append(label + " space: invalid block counts.")

    if stats.f_files in (0, -1, (1 << 64) - 1) and stats.f_ffree == stats.f_favail == stats.f_files:
        row["InodeStatus"] = "Unsupported"
        issues.append(label + " inodes: filesystem does not report inode counts.")
    elif 0 <= stats.f_favail <= stats.f_ffree <= stats.f_files and stats.f_files > 0:
        row.update(InodeStatus="OK", TotalInodes=stats.f_files, UsedInodes=stats.f_files - stats.f_ffree,
                   AvailableInodes=stats.f_favail)
    else:
        row["InodeStatus"] = "Unavailable"
        issues.append(label + " inodes: invalid inode counts.")


def storage(issues):
    known = measure(issues, "Mount identity (/proc/self/mountinfo)", mounts) or {}
    targets = {row["MountPoint"] for row in known.values() if row["Source"].startswith("/dev/")}
    rows = []
    for target in ["/"] + sorted(targets - {"/"}):
        label = "Root filesystem" if target == "/" else "Filesystem " + target
        descriptor = measure(issues, label, lambda: os.open(target, os.O_PATH))
        if descriptor is None:
            rows.append({"MountPoint": target, "InodeStatus": "Unavailable"})
            continue
        try:
            row = {"MountPoint": target, "InodeStatus": "Unavailable"}
            if known:
                identity_data = measure(issues, label + " mount identity", lambda: mounted_filesystem(descriptor, known))
                if identity_data:
                    if target != "/" and (identity_data["MountPoint"] != target or
                                          not identity_data["Source"].startswith("/dev/")):
                        continue
                    row.update(identity_data)
            stats = measure(issues, label + " capacity", lambda: os.fstatvfs(descriptor))
            if stats is not None:
                filesystem_counts(stats, row, issues, label)
            rows.append(row)
        finally:
            os.close(descriptor)
    return {"Filesystems": rows}


def main(check):
    checks = {"Identity": identity, "CPU": cpu, "Memory": memory, "Storage": storage}
    selected = ("Identity", "CPU", "Memory", "Storage") if check == "Quick" else (check,)
    for name in selected:
        issues = []
        measurements = checks[name](issues)
        available = any(key != "SwapStatus" for key in measurements)
        if name == "Storage":
            available = any("TotalBytes" in row or row["InodeStatus"] == "OK"
                            for row in measurements["Filesystems"])
        status = ("Partial" if issues else "OK") if available else "Unavailable"
        record = dict(Check=name, Status=status, Measurements=measurements, Issues=issues)
        print("DEVOPS_HEALTH " + json.dumps(record, allow_nan=False), flush=True)


if __name__ == "__main__":
    main(sys.argv[1])
