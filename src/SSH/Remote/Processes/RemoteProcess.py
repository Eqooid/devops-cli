"""Fixed T17 worker. Receives only an operation, validated PID and identity marker."""
import errno
import json
import os
import select
import signal
import subprocess
import sys


def identity(pid):
    # The final ')' permits spaces and parentheses in Linux comm names.
    try:
        with open('/proc/%s/stat' % pid) as stream:
            ticks = stream.read().rsplit(')', 1)[1].split()[19]
        with open('/proc/sys/kernel/random/boot_id') as stream:
            boot = stream.read().strip()
        if not ticks.isdigit() or not boot:
            raise ValueError('Invalid identity')
        return boot + ':' + ticks
    except FileNotFoundError:
        if not os.path.exists('/proc/%s' % pid):
            return None
        raise


def rows(pid=None):
    command = ['ps', '-ww', '-o', 'pid=,ppid=,user:64=,pcpu=,pmem=,stat=,etimes=,lstart=,comm=']
    command += ['-p', str(pid)] if pid else ['-e']
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            universal_newlines=True, encoding='utf-8', errors='replace', timeout=8,
                            env=dict(os.environ, LC_ALL='C'))
    if result.returncode != 0:
        if pid and result.returncode == 1 and not result.stdout.strip() and identity(pid) is None:
            return []
        raise RuntimeError('ps failed')
    data = []
    for line in result.stdout.splitlines():
        fields = line.split(None, 12)
        if len(fields) != 13:
            raise ValueError('Malformed ps output')
        data.append(dict(PID=int(fields[0]), ParentPID=int(fields[1]), Owner=fields[2],
                         CPU=float(fields[3]), Memory=float(fields[4]), State=fields[5],
                         ElapsedSeconds=int(fields[6]), StartTime=' '.join(fields[7:12]), Name=fields[12]))
    return data


def stop(pid, expected):
    # A pidfd pins the kernel process, closing the check-to-signal PID reuse race.
    if not hasattr(os, 'pidfd_open') or not hasattr(signal, 'pidfd_send_signal'):
        return dict(Status='Unavailable', Message='Safe stop requires Python pidfd support and Linux 5.3+. No signal sent.')
    try:
        descriptor = os.pidfd_open(pid)
    except ProcessLookupError:
        return dict(Status='Missing', Message='Process disappeared. No signal sent.')
    except OSError as error:
        if error.errno in (errno.ENOSYS, errno.EINVAL, errno.ENODEV):
            return dict(Status='Unavailable', Message='Kernel pidfd support is unavailable. No signal sent.')
        raise
    try:
        current = identity(pid)
        if current is None:
            return dict(Status='Missing', Message='Process disappeared. No signal sent.')
        if current != expected:
            return dict(Status='IdentityChanged', Message='PID identity changed. No signal sent.')
        signal.pidfd_send_signal(descriptor, signal.SIGTERM)
        try:
            poller = select.poll()
            poller.register(descriptor, select.POLLIN)
            exited = poller.poll(3000)
        except Exception:
            return dict(Status='Unknown', SignalDelivered=True, Message='SIGTERM delivered; exit could not be verified.')
        if exited and not any(fd == descriptor and events & select.POLLIN for fd, events in exited):
            return dict(Status='Unknown', SignalDelivered=True, Message='SIGTERM delivered; exit could not be verified.')
        if exited:
            return dict(Status='Exited', SignalDelivered=True, Message='SIGTERM delivered; original process exit verified.')
        return dict(Status='StillRunning', SignalDelivered=True,
                    Message='SIGTERM delivered; original process still running after 3 seconds. No escalation.')
    finally:
        os.close(descriptor)


def main():
    operation = sys.argv[1]
    pid = int(sys.argv[2]) if len(sys.argv) > 2 else None
    try:
        if operation == 'Stop':
            if pid is None or pid <= 1 or len(sys.argv) != 4:
                raise ValueError('Invalid stop arguments')
            return stop(pid, sys.argv[3])
        if operation == 'Inspect':
            before = identity(pid)
            if before is None:
                return dict(Status='Missing', Message='Process not found.')
            data = rows(pid)
            after = identity(pid)
            if not data or before != after:
                return dict(Status='IdentityChanged', Message='Process disappeared or changed during inspection. Retry inspection.')
            return dict(Status='OK', Rows=data, Identity=before)
        if operation != 'List':
            raise ValueError('Invalid operation')
        return dict(Status='OK', Rows=rows())
    except PermissionError:
        return dict(Status='PermissionDenied', Message='Permission denied reading identity or signaling process. No privilege escalation attempted.')
    except ProcessLookupError:
        return dict(Status='Missing', Message='Process disappeared before signal delivery.')
    except FileNotFoundError:
        return dict(Status='Unavailable', Message='Required ps tool or proc identity source is unavailable. Stop outcome is unverified.')
    except Exception:
        return dict(Status='Unknown', Message='Remote inspection or stop verification failed. Stop outcome is unverified.')


if __name__ == '__main__':
    print(json.dumps(main(), ensure_ascii=True))
