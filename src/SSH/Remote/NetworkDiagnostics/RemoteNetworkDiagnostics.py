"""Collect network snapshots and test one explicitly supplied TCP endpoint."""

import base64
import errno
import ipaddress
import json
import os
import socket
import subprocess
import sys


def result(status, reason, **observations):
    return {"Status": status, "Reason": reason, "Observations": observations}


def query(command, parse):
    try:
        output = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=3, env=dict(os.environ, LC_ALL="C"))
    except FileNotFoundError:
        return result("ToolUnavailable", "Ubuntu tool {} is unavailable. Check the remote PATH and tooling.".format(command[0]))
    except subprocess.TimeoutExpired:
        return result("TimedOut", "{} did not finish within 3 seconds.".format(command[0]))
    except PermissionError:
        return result("Restricted", "Permission denied when starting {}.".format(command[0]))
    except OSError:
        return result("ExecutionError", "Could not start {}.".format(command[0]))
    if output.returncode != 0:
        if b"Permission denied" in output.stderr or b"Operation not permitted" in output.stderr:
            return result("Restricted", "The current account cannot read this snapshot.")
        return result("ExecutionError", "{} exited with status {}.".format(command[0], output.returncode))
    try:
        return result("OK", None, Rows=parse(output.stdout.decode("utf-8")))
    except (KeyError, TypeError, ValueError):
        return result("MalformedOutput", "{} returned an unrecognized snapshot.".format(command[0]))


def ip_rows(text):
    rows = json.loads(text)
    if not isinstance(rows, list) or any(not isinstance(row, dict) for row in rows):
        raise ValueError()
    return rows


def ip_value(value):
    if not isinstance(value, str):
        raise ValueError()
    return ipaddress.ip_address(value)


def parse_interfaces(text):
    rows = []
    for item in ip_rows(text):
        name = item["ifname"]
        if not isinstance(name, str) or not name:
            raise ValueError()
        state, flags, address_info = item.get("operstate"), item.get("flags", []), item.get("addr_info", [])
        if (state is not None and not isinstance(state, str)) or not isinstance(flags, list) or not isinstance(address_info, list):
            raise ValueError()
        addresses = []
        for addr in address_info:
            if addr["family"] not in ("inet", "inet6"):
                continue
            address = ip_value(addr["local"])
            prefix = addr.get("prefixlen")
            if prefix is not None and (type(prefix) is not int or not 0 <= prefix <= address.max_prefixlen):
                raise ValueError()
            if address.version != (4 if addr["family"] == "inet" else 6):
                raise ValueError()
            addresses.append({"Address": str(address), "Family": address.version, "PrefixLength": prefix})
        rows.append({"Name": name, "State": state, "Up": "UP" in flags,
                     "Addresses": addresses})
    return rows


def parse_routes(text, family):
    rows = []
    for item in ip_rows(text):
        destination = item["dst"]
        if not isinstance(destination, str) or (destination != "default" and
                                               ipaddress.ip_network(destination, strict=False).version != family):
            raise ValueError()
        hops = []
        for hop in item.get("nexthops", [item]):
            gateway = hop.get("gateway")
            if gateway is None and "via" in hop:
                gateway = hop["via"]["host"]
            if gateway is not None:
                ip_value(gateway)
            hops.append({"Gateway": gateway, "Interface": hop.get("dev")})
        rows.append({"Family": family, "Destination": destination, "NextHops": hops,
                     "Default": destination in ("default", "0.0.0.0/0", "::/0"),
                     "Table": item.get("table", "main"), "Type": item.get("type", "unicast"),
                     "Metric": item.get("metric")})
    return rows


def snapshot(queries):
    passed = sum(value["Status"] == "OK" for value in queries.values())
    if passed == len(queries):
        return result("OK", None, **queries)
    failures = [name for name, value in queries.items() if value["Status"] != "OK"]
    if passed:
        return result("Partial", "Incomplete snapshot: " + ", ".join(failures) + ".", **queries)
    statuses = {value["Status"] for value in queries.values()}
    return result(statuses.pop() if len(statuses) == 1 else "Unavailable",
                  "No requested snapshot could be verified.", **queries)


def interfaces_routes():
    return snapshot({
        "Interfaces": query(["ip", "-j", "address", "show"], parse_interfaces),
        "IPv4Routes": query(["ip", "-j", "-4", "route", "show", "table", "all"],
                            lambda text: parse_routes(text, 4)),
        "IPv6Routes": query(["ip", "-j", "-6", "route", "show", "table", "all"],
                            lambda text: parse_routes(text, 6)),
    })


# Isolate the system resolver in a child so even a blocked NSS module has a deadline.
RESOLVE = """
import json, socket, sys
try:
    rows = socket.getaddrinfo(sys.argv[1], None, socket.AF_UNSPEC, socket.SOCK_STREAM)
    print(json.dumps([sockaddr for family, _, _, _, sockaddr in rows
                      if family in (socket.AF_INET, socket.AF_INET6)]))
except socket.gaierror as error:
    if error.errno in (socket.EAI_NONAME, getattr(socket, "EAI_NODATA", socket.EAI_NONAME)):
        sys.exit(2)
    sys.exit(3)
"""


def lookup(host):
    try:
        response = subprocess.run([sys.executable, "-I", "-B", "-c", RESOLVE, host],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=4)
    except subprocess.TimeoutExpired:
        return result("TimedOut", "System hostname resolution exceeded 4 seconds.")
    except OSError:
        return result("ToolUnavailable", "Could not start the Python system resolver.")
    if response.returncode == 2:
        return result("NoResult", "The system resolver returned no usable IPv4 or IPv6 address.")
    if response.returncode == 3:
        return result("ResolutionError", "Check the Ubuntu system resolver configuration or try again.")
    if response.returncode != 0:
        return result("ExecutionError", "The system resolver could not complete.")
    try:
        rows = []
        seen = set()
        data = json.loads(response.stdout.decode("utf-8"))
        if not isinstance(data, list):
            raise ValueError()
        for item in data:
            if not isinstance(item, list) or len(item) not in (2, 4):
                raise ValueError()
            address = ip_value(item[0].split("%", 1)[0]) if isinstance(item[0], str) else ip_value(item[0])
            if len(item) != (4 if address.version == 6 else 2):
                raise ValueError()
            scope = item[3] if address.version == 6 else 0
            if type(scope) is not int or not 0 <= scope <= 2**32 - 1:
                raise ValueError()
            key = (str(address), scope)
            if key not in seen:
                seen.add(key)
                rows.append({"Address": key[0], "Family": address.version, "ScopeId": scope})
    except (IndexError, KeyError, TypeError, ValueError):
        return result("MalformedOutput", "The system resolver returned invalid address data.")
    if not rows:
        return result("NoResult", "The system resolver returned no usable IPv4 or IPv6 address.")
    return result("OK", None, Addresses=rows)


def tcp_connect(host, port, literal, resolution=None):
    if literal:
        ip = ip_value(host)
        address, family, scope = str(ip), ip.version, 0
    else:
        resolved = resolution if resolution is not None else lookup(host)
        if resolved["Status"] != "OK":
            status = {"NoResult": "ResolutionFailed", "ResolutionError": "ResolutionFailed"}.get(
                resolved["Status"], resolved["Status"])
            return result(status, "TCP address resolution did not complete. " + resolved["Reason"],
                          ResolutionStatus=resolved["Status"])
        first = resolved["Observations"]["Addresses"][0]
        address, family, scope = first["Address"], first["Family"], first["ScopeId"]
    tested = {"Address": address, "Family": family, "ScopeId": scope, "Port": port}
    endpoint = (address, port) if family == 4 else (address, port, 0, scope)
    try:
        connection = socket.socket(socket.AF_INET if family == 4 else socket.AF_INET6, socket.SOCK_STREAM)
    except OSError:
        return result("ExecutionError", "Ubuntu could not open a socket for this address family.", Tested=tested)
    with connection:
        connection.settimeout(4)
        try:
            connection.connect(endpoint)
        except socket.timeout:
            return result("TimedOut", "The TCP connection exceeded 4 seconds.", Tested=tested)
        except OSError as error:
            if error.errno == errno.ECONNREFUSED:
                return result("Refused", "The tested endpoint refused the connection.", Tested=tested)
            if error.errno == errno.ETIMEDOUT:
                return result("TimedOut", "The TCP connection timed out.", Tested=tested)
            return result("ConnectionError", "Check the route and endpoint. Ubuntu reported a connection error.",
                          Tested=tested, Errno=error.errno)
    return result("OK", None, Tested=tested)


def parse_listeners(text, family, port):
    rows = []
    for line in text.splitlines():
        if not line.strip():
            continue
        fields = line.split()
        if len(fields) < 5 or fields[0] != "LISTEN":
            raise ValueError()
        address, separator, service = fields[3].rpartition(":")
        if not separator or not service or any(not "0" <= char <= "9" for char in service) or not 1 <= int(service) <= 65535:
            raise ValueError()
        if address.startswith("[") and address.endswith("]"):
            address = address[1:-1]
        ip = None if address == "*" else ip_value(address.split("%", 1)[0])
        if ip is not None and ip.version != family:
            raise ValueError()
        if int(service) == port:
            bind = ("Wildcard" if ip is None or ip.is_unspecified else
                    "Loopback" if ip.is_loopback or (family == 6 and ip.ipv4_mapped and ip.ipv4_mapped.is_loopback)
                    else "Specific")
            rows.append({"Address": address, "Family": family, "Port": port, "Bind": bind})
    return rows


def listeners(port):
    evidence = snapshot({
        "IPv4": query(["ss", "-H", "-ltn4"], lambda text: parse_listeners(text, 4, port)),
        "IPv6": query(["ss", "-H", "-ltn6"], lambda text: parse_listeners(text, 6, port)),
    })
    readings = evidence["Observations"]
    readings["ProcessDetailsStatus"] = "NotCollected"
    if evidence["Status"] == "OK" and not (readings["IPv4"]["Observations"]["Rows"] or
                                          readings["IPv6"]["Observations"]["Rows"]):
        evidence.update(Status="NoMatch", Reason="No matching TCP listener observed")
    return evidence


def emit(check, evidence):
    print("DEVOPS_NET " + json.dumps(dict(evidence, Check=check), allow_nan=False), flush=True)


def main(options):
    check, host, port, literal = (options[key] for key in ("Check", "Destination", "Port", "Literal"))
    if check in ("Quick", "Interfaces"):
        emit("Interfaces", interfaces_routes())
    resolved = None
    if check == "DNS" or (check == "Quick" and host and not literal):
        resolved = lookup(host)
        emit("DNS", resolved)
    if check == "TCP" or (check == "Quick" and port is not None):
        emit("TCP", tcp_connect(host, port, literal, resolved))
    if check == "Listeners":
        emit("Listeners", listeners(port))


if __name__ == "__main__":
    main(json.loads(base64.b64decode(sys.argv[1]).decode("utf-8")))
