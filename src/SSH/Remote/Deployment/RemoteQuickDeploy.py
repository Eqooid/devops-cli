"""Validate, deploy and verify a local-image Compose project on Ubuntu."""

import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import time
import uuid


MAX_FILE = 65536
MAX_RECOVERY_RECORD = 1024 * 1024
MAX_BIND_BYTES = 128 * 1024 * 1024
MAX_BIND_ENTRIES = 4096
IMAGE_ID = r"sha256:[0-9a-f]{64}"
IMAGE_REF = r"[A-Za-z0-9_./:\[\]-]{1,384}(?:@sha256:[0-9a-f]{64})?"
SUDO_ERRORS = ('SudoFailed', 'SudoAuthenticationRequired', 'SudoCommandFailed', 'DaemonIdentityUnverified')
HEALTH_FAILURES = ('DockerHealthFailed', 'HttpHealthFailed')


class Rejected(Exception):
    def __init__(self, code, changed=None, socket_id=None):
        super().__init__(code)
        self.changed = changed
        self.socket_id = socket_id


def require(condition, code):
    if not condition:
        raise Rejected(code)


def digest(value):
    return hashlib.sha256(value).hexdigest()


def serialized(value):
    return json.dumps(value, sort_keys=True).encode("ascii")


def bind_path(source):
    require(isinstance(source, str), 'UnsafeBindPath')
    source = source.removeprefix('./')
    parts = source.split('/')
    require(len(source) <= 240 and all(
        re.fullmatch(r'[A-Za-z0-9_.()+ -]+', part) and part == part.strip()
        and not part.endswith('.') and not part.lower().startswith('.devops-')
        for part in parts) and parts[0].lower() != 'compose.yaml', 'UnsafeBindPath')
    return source


def mountpoints():
    # ismount() misses Linux bind mounts on the same filesystem.
    return {Path(os.fsdecode(re.sub(rb'\\([0-7]{3})', lambda match: bytes([int(match[1], 8)]), line.split()[4])))
            for line in Path('/proc/self/mountinfo').read_bytes().splitlines()}


def volume_definitions(volumes, project=None):
    require(isinstance(volumes, dict), 'UnsupportedVolumeDefinition')
    for key, opts in volumes.items():
        opts = {} if opts is None else opts
        valid_name = isinstance(key, str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,62}', key)
        if not (valid_name and isinstance(opts, dict) and set(opts) <= ({'driver', 'name'} if project else {'driver'}) and
                opts.get('driver', 'local') == 'local' and (not project or opts.get('name') == f'{project}_{key}')):
            raise Rejected('UnsupportedVolumeDefinition', [key] if valid_name else None)
    return {key: f'{project}_{key}' for key in sorted(volumes)} if project else {}


def storage_model(model, project, local=False):
    volumes = volume_definitions(model.get('volumes', {}), project)
    used, sources, rows = set(), {}, {}
    for service, settings in sorted(model['services'].items()):
        mounts = []
        for item in settings.get('volumes', []):
            target, source = item.get('target', ''), item.get('source')
            try:
                require(isinstance(target, str) and target.startswith('/') and all(
                    part and part not in ('.', '..') and part.isprintable() for part in target[1:].split('/')) and
                    target not in {mount['Target'] for mount in mounts}, 'UnsupportedMount')
                read_only = item.get('read_only', False)
                require(isinstance(read_only, bool), 'UnsupportedMount')
                fields = {'type', 'source', 'target', 'read_only'}
                if item.get('type') == 'bind':
                    options = item.get('bind', {})
                    require(read_only and set(item) <= fields | {'bind'} and isinstance(options, dict) and
                            set(options) <= {'create_host_path'} and (local or options.get('create_host_path', False) is False),
                            'UnsupportedBindMount')
                    source = bind_path(source)
                    for key, existing in sources.items():
                        folded = source.lower()
                        require(existing == source or not (folded == key or folded.startswith(key + '/') or
                                key.startswith(folded + '/')), 'ConflictingBindPaths')
                    sources[source.lower()] = source
                    if local:
                        item.update(source='./' + source, bind={'create_host_path': False})
                    mounts.append(dict(Type='bind', Source=source, Target=target, ReadOnly=True))
                else:
                    options = item.get('volume', {})
                    require(item.get('type') == 'volume' and set(item) <= fields | {'volume'} and
                            (not options or (not local and options == {'nocopy': True} and options['nocopy'] is True)) and
                            isinstance(source, str) and source in volumes, 'UnsupportedVolumeMount')
                    used.add(source)
                    mounts.append(dict(Type='volume', Source=volumes[source], Target=target, ReadOnly=read_only))
            except Rejected as failure:
                hint = target if isinstance(target, str) and target.isprintable() else '(invalid target)'
                raise Rejected(str(failure), [service, hint]) from None
        rows[service] = sorted(mounts, key=lambda mount: mount['Target'])
    require(used == set(volumes), 'UnusedVolumeDefinition')
    return volumes, rows


def bind_tree(root, source, uid=None, emit=None, stamps=False):
    """Fingerprint a portable tree, optionally copying exactly the inspected entries."""
    checksum, identity = hashlib.sha256(), hashlib.sha256()
    count = size = 0
    mounted = mountpoints() if uid is not None else set()

    def stamp(value):
        return (value.st_dev, value.st_ino, value.st_mode, value.st_size, value.st_mtime_ns,
                value.st_ctime_ns if os.name != 'nt' else None)

    def metadata(path):
        meta = path.lstat()
        require(not getattr(meta, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT and
                (stat.S_ISDIR(meta.st_mode) or stat.S_ISREG(meta.st_mode)) and
                (uid is None or (meta.st_uid == uid and not meta.st_mode & 0o022 and path not in mounted)),
                'UnsafeBindPath')
        require(not stat.S_ISREG(meta.st_mode) or meta.st_nlink == 1, 'UnsafeBindPath')
        return meta

    def visit(path, name):
        nonlocal count, size
        bind_path(name)
        meta = metadata(path)
        count += 1
        require(count <= MAX_BIND_ENTRIES, 'BindInputsTooLarge')
        if stat.S_ISDIR(meta.st_mode):
            kind = 'Directory'
            checksum.update(serialized([name, kind]))
            if emit:
                emit(name, None, meta)
            children = sorted(path.iterdir(), key=lambda child: child.name)
            require(len({child.name.lower() for child in children}) == len(children), 'ConflictingBindPaths')
            for child in children:
                visit(child, name + '/' + child.name)
        else:
            kind = 'File'
            size += meta.st_size
            require(size <= MAX_BIND_BYTES, 'BindInputsTooLarge')
            flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0) | getattr(os, 'O_BINARY', 0)
            with os.fdopen(os.open(path, flags), 'rb') as stream:
                require(stamp(os.fstat(stream.fileno())) == stamp(meta), 'BindStateChanged')
                content = hashlib.sha256()
                remaining = meta.st_size

                class ReviewedReader:
                    def read(self, length):
                        nonlocal remaining
                        chunk = stream.read(min(remaining, length))
                        content.update(chunk)
                        remaining -= len(chunk)
                        return chunk

                reader = ReviewedReader()
                if emit:
                    emit(name, reader, meta)
                else:
                    while reader.read(1024 * 1024):
                        pass
                require(not remaining and not stream.read(1), 'BindStateChanged')
                checksum.update(serialized([name, kind, meta.st_size, content.hexdigest()]))
                require(stamp(os.fstat(stream.fileno())) == stamp(meta), 'BindStateChanged')
        current = metadata(path)
        require(stamp(current) == stamp(meta), 'BindStateChanged')
        identity.update(serialized([name, stamp(meta)]))
        return kind

    parts = bind_path(source).split('/')
    for index in range(1, len(parts)):
        require(stat.S_ISDIR(metadata(root.joinpath(*parts[:index])).st_mode), 'UnsafeBindPath')
    kind = visit(root / source, source)
    result = dict(Kind=kind, Hash=checksum.hexdigest(), Bytes=size, Entries=count)
    if stamps:
        result['Identity'] = identity.hexdigest()
    return result


def validate_source(data, project=False):
    require(0 < len(data) <= MAX_FILE, 'InvalidCompose')
    if data.startswith(b'{'):
        # Local Compose discovery freezes one self-contained service as JSON (valid YAML).
        parsed = json.loads(data)
        require('services' in parsed and set(parsed) <= ({'services', 'volumes'} if project else {'services'}) and
                isinstance(parsed['services'], dict) and
                parsed['services'] and (project or len(parsed['services']) == 1), 'UnsupportedComposeSource')
        volume_definitions(parsed.get('volumes', {}))
        for name, service in parsed['services'].items():
            require(re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}', name) and isinstance(service, dict)
                    and set(service) <= RUNTIME_FIELDS | ({'depends_on', 'volumes'} if project else set()), 'UnsupportedComposeSource')
        if project:
            for settings in parsed['services'].values():
                for item in settings.get('volumes', []):
                    require(isinstance(item, dict) and (item.get('type') != 'bind' or
                            (str(item.get('source', '')).startswith('./') and isinstance(item.get('bind'), dict) and
                             item['bind'].get('create_host_path') is False)), 'UnsupportedComposeSource')
            parsed_volumes = {key: {'name': 'validation_' + key, **(opts or {})}
                              for key, opts in parsed.get('volumes', {}).items()}
            storage_model({**parsed, 'volumes': parsed_volumes}, 'validation')
        return
    # Restrict the YAML syntax before Compose can resolve includes, extends or external files.
    scalar = r'''(?:"[^"\\]*"|'[^']*'|[A-Za-z0-9_./:@$+{}?=, -]+)'''
    suffix = r"(?: +#.*)? *"
    patterns = (r"services:", r"name: +" + scalar, r"  [a-zA-Z0-9][a-zA-Z0-9_-]*:",
                r"    (?:image|restart|pull_policy): +" + scalar, r"    (?:ports|environment):",
                r"      - +" + scalar, r"      [A-Za-z_][A-Za-z0-9_]*: +" + scalar)
    try:
        lines = data.decode('utf-8-sig').split('\n')
    except UnicodeDecodeError:
        raise Rejected('InvalidCompose')
    for line in lines:
        if line.endswith('\r'):
            line = line[:-1]
        require(not re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029\ufeff]", line), 'UnsupportedComposeSource')
        if re.fullmatch(r" *(?:#.*)?", line):
            continue
        require(any(re.fullmatch(pattern + suffix, line) for pattern in patterns), 'UnsupportedComposeSource')


RUNTIME_FIELDS = {'image', 'ports', 'environment', 'restart', 'pull_policy', 'command', 'entrypoint',
                  'working_dir', 'healthcheck', 'container_name', 'shm_size'}


def container_settings(settings):
    details = {}
    if 'container_name' in settings:
        name = settings['container_name']
        if not isinstance(name, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]+', name):
            raise Rejected('UnsupportedContainerSetting', ['container_name'])
        details['ContainerName'] = name
    if 'shm_size' in settings:
        size = str(settings['shm_size'])
        if not re.fullmatch(r'[0-9]{1,19}', size) or not 0 < int(size) <= 2**63 - 1:
            raise Rejected('UnsupportedContainerSetting', ['shm_size'])
        details['ShmSize'] = int(size)
    return details


def has_healthcheck(settings):
    health = settings.get('healthcheck', {})
    test = health.get('test')
    return bool(test and test[0] != 'NONE' and not health.get('disable'))


def validate_model(model, project, service, image=None, probe_port=None, project_mode=False):
    services = model.get('services', {})
    networks = model.get('networks', {})
    network = networks.get('default', {})
    require(model.get('name') == project and (project_mode or set(services) == {service}) and
            set(model) <= {'name', 'services', 'networks'} | ({'volumes'} if project_mode else set()) and
            set(networks) == {'default'} and network.get('name') == project + '_default' and
            set(network) <= {'name', 'ipam'} and not network.get('ipam'), 'UnsupportedComposeModel')
    settings = services[service]
    require(set(settings) <= RUNTIME_FIELDS | {'networks'} | ({'depends_on', 'volumes'} if project_mode else set()) and
            settings.get('networks') == {'default': None} and
            settings.get('pull_policy', 'never') == 'never', 'UnsupportedComposeModel')
    reference = settings.get('image', '')
    require(re.fullmatch(IMAGE_REF, reference), 'InvalidImageReference')
    require(image is None or image == reference, 'ImageReferenceMismatch')
    ports = settings.get('ports', [])
    require(ports or project_mode, 'UnsupportedPortBinding')
    bindings = [port_binding(port) for port in ports]
    require(len({b['Port'] for b in bindings}) == len(bindings), 'UnsupportedPortBinding')
    selected = next((b for b in bindings if not probe_port or str(b['Port']) == str(probe_port)), None)
    require(selected or (project_mode and not ports and not probe_port), 'UnsupportedPortBinding')
    return dict(**(selected or {}), **container_settings(settings), Image=reference, Bindings=bindings,
                ModelHash=digest(serialized(model)))


def port_binding(port):
    require(set(port) <= {'target', 'published', 'protocol', 'mode', 'host_ip'} and
            port.get('mode', 'ingress') == 'ingress' and port.get('protocol', 'tcp') == 'tcp', 'UnsupportedPortBinding')
    host = port.get('host_ip', '0.0.0.0')
    published, target = str(port.get('published')), str(port.get('target'))
    require(host in ('0.0.0.0', '127.0.0.1') and all(
            re.fullmatch(r"[0-9]{1,5}", num) and 1 <= int(num) <= 65535 for num in (published, target)),
            'UnsupportedPortBinding')
    return dict(HostIP=host, Port=int(published), ContainerPort=int(target))


def probe(path, port, expected=None):
    def deadline(_number, _frame):
        raise TimeoutError()

    # Socket timeouts alone allow a slow response to keep each read alive indefinitely.
    if hasattr(signal, 'SIGALRM'):
        signal.signal(signal.SIGALRM, deadline)
    mismatch = None
    for attempt in range(1, 6):
        connection = http.client.HTTPConnection('127.0.0.1', port, timeout=3)
        status, matches = None, None
        try:
            if hasattr(signal, 'SIGALRM'):
                signal.setitimer(signal.ITIMER_REAL, 3)
            connection.request('GET', path, headers={'Connection': 'close', 'Accept-Encoding': 'identity'})
            response = connection.getresponse()
            status = response.status
            if 200 <= status < 300 and expected is not None:
                body = response.read(MAX_FILE + 1)
                matches = len(body) <= MAX_FILE and digest(body.rstrip(b'\r\n')) == expected
                if not matches:
                    mismatch = status
            if 200 <= status < 300 and matches is not False:
                return dict(Status='PASS', Attempts=attempt, HttpStatus=status, ResponseMatched=matches)
        except (OSError, http.client.HTTPException):
            pass
        finally:
            if hasattr(signal, 'SIGALRM'):
                signal.setitimer(signal.ITIMER_REAL, 0)
            connection.close()
        if attempt < 5:
            time.sleep(1)
    return dict(Status='FAIL', Attempts=attempt, HttpStatus=mismatch if mismatch else status,
                ResponseMatched=False if mismatch else matches)


class Deployment:
    def __init__(self, request, prompt_for_sudo=False):
        self.request = request
        self.directory = Path(request['Directory'])
        self.active = self.directory / 'compose.yaml'
        self.stage = self.directory / ('.devops-quick-' + request['Token'])
        self.staged = self.stage / 'compose.yaml'
        self.pending = self.directory / '.devops-quick-storage-pending'
        self.release = self.directory / '.devops-quick-release.json'
        self.project = request['Project']
        self.service = request['Service']
        self.network = self.project + '_default'
        self.uid = os.geteuid()
        self.sudo_socket = request.get('SudoSocket')
        self.prompt_for_sudo = prompt_for_sudo
        self.env = {key: os.environ[key] for key in ('PATH', 'HOME', 'DOCKER_CONFIG') if key in os.environ}
        if self.sudo_socket:
            self.env.pop('DOCKER_CONFIG', None)
            self.env['PATH'] = '/usr/sbin:/usr/bin:/sbin:/bin'
        self.env.update(LC_ALL='C', COMPOSE_DISABLE_ENV_FILE='1')
        self.published = False
        self.compose_published = False
        self.locked = False
        self.runtime_model = None
        self.retained_pins = {}
        self.ordinary_access = 'UNVERIFIED'
        self.sudo_access = 'UNVERIFIED'

    def docker(self, *args, code='DockerStateUnavailable', data=None, stdin=None, seconds=6):
        command = ['docker', '--host', 'unix:///var/run/docker.sock']
        input_bytes = data if data is not None else b''
        if self.sudo_socket:
            require(docker_diagnostics.socket_identity() == self.sudo_socket, 'DaemonIdentityUnverified')
            command = docker_diagnostics.deployment_sudo_command()
            prompting = self.prompt_for_sudo
            self.prompt_for_sudo = False
            if prompting:
                command[command.index('-p') + 1] = 'Ubuntu sudo password: '
                seconds = max(seconds, 45)
            else:
                command.insert(1, '-n')
        try:
            if self.sudo_socket:
                # All sudo calls are direct children of the same worker for tty and ppid timestamp policies.
                with subprocess.Popen([*command, *args], stdin=stdin or subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, env=self.env) as process:
                    try:
                        stdout, stderr = process.communicate(None if stdin else input_bytes, timeout=seconds)
                    except subprocess.TimeoutExpired:
                        try:
                            process.terminate()
                            process.communicate(timeout=2)
                        except subprocess.TimeoutExpired:
                            process.kill()
                        raise
                    result = subprocess.CompletedProcess(command, process.returncode, stdout, stderr)
            else:
                command = ['/usr/bin/timeout', '--kill-after=2s', f'{seconds}s', *command, *args]
                input_options = {'stdin': stdin} if stdin else {'input': input_bytes}
                result = subprocess.run(command, **input_options, capture_output=True, timeout=seconds + 4, env=self.env)
        except subprocess.TimeoutExpired:
            raise Rejected({'ComposeUpFailed': 'ComposeUnconfirmed', 'ImageBuildFailed': 'BuildTimedOut'}.get(code, 'TimedOut'))
        except OSError:
            raise Rejected('ComposeUnconfirmed' if code == 'ComposeUpFailed' else ('SudoCommandFailed' if self.sudo_socket else code))
        if self.sudo_socket:
            require(docker_diagnostics.socket_identity() == self.sudo_socket, 'DaemonIdentityUnverified')
        if result.returncode:
            diagnostic = result.stderr.decode('utf-8', errors='replace').lower()
            if self.sudo_socket and re.search(r'(?m)^sudo:', diagnostic):
                if not prompting and ('a password is required' in diagnostic or 'a terminal is required' in diagnostic):
                    raise Rejected('SudoAuthenticationRequired')
                if re.search(r'(?m)^sudo: (?:unable to execute|error executing)', diagnostic):
                    raise Rejected('SudoCommandFailed')
                raise Rejected('SudoFailed')
            if docker_diagnostics.DAEMON_CONNECTION_ERROR.search(diagnostic):
                raise Rejected('ComposeUnconfirmed' if code == 'ComposeUpFailed' else 'DaemonConnectionFailed')
            if code == 'ImageLookupFailed':
                if re.search(r'permission denied|access denied|authorization denied|forbidden|unauthorized', diagnostic):
                    raise Rejected('ImageAccessDenied')
                if (args[:2] == ('image', 'inspect') and result.returncode == 1 and result.stdout in (b'', b'\n') and
                        re.fullmatch(r'(?:error response from daemon: |error: )?no such (?:image|object): ' +
                                     re.escape(args[-1].lower()), diagnostic.strip())):
                    raise Rejected('ImageUnavailable')
            if code == 'ImageBuildFailed':
                for pattern, reason in (
                    ('no space left on device|disk quota exceeded', 'BuildOutOfSpace'),
                    ('ambiguous dockerfile source|failed to peek context header from stdin|invalid tar header',
                     'BuildContextFormatRejected'),
                    ('dockerfile parse error|unknown instruction|failed to read dockerfile', 'BuildDockerfileError'),
                    ('failed to resolve source metadata|pull access denied|manifest unknown', 'BuildBaseImageUnavailable'),
                    ('buildx component is missing|buildkit is enabled but|unknown command.*build|unknown flag: --metadata-file',
                     'BuildToolUnavailable'),
                ):
                    if re.search(pattern, diagnostic):
                        raise Rejected(reason)
        if result.returncode in (124, 137, -9, -15):
            raise Rejected({'ComposeUpFailed': 'ComposeUnconfirmed', 'ImageBuildFailed': 'BuildTimedOut'}.get(code, 'TimedOut'))
        if code == 'ComposeUpFailed' and (result.returncode < 0 or result.returncode >= 125):
            raise Rejected('ComposeUnconfirmed')
        require(result.returncode == 0, code)
        return result.stdout

    def progress(self, message):
        if self.request.get('ShowProgress') is True:
            # Console feedback must never change the deployment result.
            try:
                print(f'  {message}', file=sys.stderr, flush=True)
            except OSError:
                pass

    def compose(self, source, *args, **options):
        command = ('compose', '--env-file', '/dev/null', '--project-directory', str(self.directory),
                   '--project-name', self.project, '--file', str(source), *args)
        journal = self.stage / 'pending.json'
        if options.get('code') != 'ComposeUpFailed' or not journal.exists():
            return self.docker(*command, **options)
        receipt = self.stage / 'compose-operation'
        self.atomic_bytes(receipt, b'unknown')

        def run():
            try:
                self.docker(*command, **options)
                status = 'OK'
            except Rejected as failure:
                status = str(failure)
            if status in ('OK', 'ComposeUpFailed', 'SudoAuthenticationRequired', 'SudoCommandFailed'):
                self.atomic_bytes(receipt, b'finished')
            return status

        if self.sudo_socket:
            # Keep sudo a direct child of the authenticated terminal worker.
            previous_handler = signal.signal(signal.SIGHUP, signal.SIG_IGN)
            try:
                status = run()
            finally:
                signal.signal(signal.SIGHUP, previous_handler)
        else:
            # The supervisor inherits both project locks and outlives SSH and the caller's timeout.
            read_fd, write_fd = os.pipe()
            try:
                pid = os.fork()
            except OSError:
                os.close(read_fd)
                os.close(write_fd)
                raise
            if pid == 0:
                try:
                    os.close(read_fd)
                    os.setsid()
                    signal.signal(signal.SIGHUP, signal.SIG_IGN)
                    null = os.open(os.devnull, os.O_RDWR)
                    for fd in (0, 1, 2):
                        os.dup2(null, fd)
                    os.close(null)
                    os.write(write_fd, run().encode('ascii'))
                finally:
                    os._exit(0)
            os.close(write_fd)
            with os.fdopen(read_fd, 'rb') as stream:
                status = stream.read(128).decode('ascii') or 'ComposeUnconfirmed'
            os.waitpid(pid, 0)
        require(status == 'OK', status)
        return b''

    def config(self, data, image=None):
        validate_source(data)
        output = self.compose('-', 'config', '--format', 'json', data=data, code='InvalidCompose')
        model = validate_model(json.loads(output), self.project, self.service, image,
                               self.request.get('ProbePort') if image else None)
        config_hash = self.compose('-', 'config', '--hash', self.service, data=data, code='ConfigHashUnverified')
        match = re.fullmatch(re.escape(self.service) + r" ([a-f0-9]{64})\s*", config_hash.decode('ascii'))
        require(match, 'ConfigHashUnverified')
        model['ServiceHash'] = match[1]
        model['FileHash'] = digest(data)
        return model

    def file_bytes(self, path, limit=MAX_FILE):
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            meta = os.fstat(stream.fileno())
            require(stat.S_ISREG(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022,
                    'UnsafeComposeFile')
            data = stream.read(limit + 1)
            require(len(data) <= limit, 'InvalidCompose')
            return data

    def directory_checks(self):
        for path in (*reversed(self.directory.parents), self.directory):
            try:
                meta = path.lstat()
            except FileNotFoundError:
                return
            require(stat.S_ISDIR(meta.st_mode) and meta.st_uid in (0, self.uid) and
                    (not meta.st_mode & 0o022 or (path != self.directory and meta.st_mode & stat.S_ISVTX)),
                    'UnsafeDeploymentDirectory')
            if path == self.directory:
                require(meta.st_uid == self.uid, 'UnsafeDeploymentDirectory')

    @contextlib.contextmanager
    def lock(self, project_only=False):
        import fcntl

        if self.locked:
            yield
            return
        fd = None
        if not project_only:
            self.directory_checks()
            fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as guard:
                try:
                    if fd is not None:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    guard.bind('\0devops-quick-' + self.project)
                except OSError:
                    raise Rejected('DeploymentBusy')
                self.locked = True
                try:
                    yield
                finally:
                    self.locked = False
        finally:
            if fd is not None:
                os.close(fd)

    def identity(self):
        daemon = self.docker('info', '--format', '{{.ID}}').decode('ascii').strip()
        require(re.fullmatch(r"[A-Za-z0-9:-]{1,128}", daemon), 'InvalidDockerOutput')
        return dict(Uid=self.uid, Daemon=daemon)

    def local_image(self, image, covered_volumes=()):
        try:
            fields = self.docker('image', 'inspect', '--format', '{{json .}}', '--', image, code='ImageLookupFailed')
        except Rejected as failure:
            if str(failure) == 'ImageUnavailable':
                # Only an explicit miss corroborated by a successful daemon query can authorize a build.
                rows = self.docker('image', 'ls', '--no-trunc', '--format', '{{.ID}}',
                                   '--filter', 'reference=' + image, code='ImageLookupFailed')
                require(rows == b'', 'ImageLookupFailed')
            raise
        try:
            obj = json.loads(fields)
        except ValueError:
            raise Rejected('InvalidImageOutput')
        require(isinstance(obj, dict) and isinstance(obj.get('Config'), dict) and
                isinstance(obj.get('Id'), str) and re.fullmatch(IMAGE_ID, obj['Id']), 'InvalidImageOutput')
        declared = obj['Config'].get('Volumes')
        require(not declared or (isinstance(declared, dict) and set(declared) <= set(covered_volumes)), 'ImageDeclaresVolumes')
        return obj['Id']

    def image_for_model(self, image, model, reference=None):
        consumers = [row for row in model.get('Services', []) if row['Image'] == image]
        covered = set.intersection(*({mount['Target'] for mount in row.get('Mounts', []) if mount['Type'] == 'volume'}
                                     for row in consumers)) if consumers else set()
        if covered:
            return self.local_image(reference or image, covered)
        return self.local_image(reference or image)

    def preflight(self):
        require(self.identity()['Daemon'] == self.request['ExpectedDaemon'], 'TargetIdentityChanged')

        def run(*args):
            code = {'compose': 'ComposeMissing', 'image': 'ImageLookupFailed'}.get(args[0], 'DockerStateUnavailable')
            try:
                if args[0] == 'image':
                    return self.image_for_model(args[-1], self.request.get('Approved', {}).get('Model', {})), None
                return self.docker(*args, code=code).decode('utf-8').strip(), None
            except Rejected as failure:
                if str(failure) in SUDO_ERRORS:
                    raise
                return '', str(failure)
            except UnicodeError:
                return '', 'InvalidDockerOutput'

        checks = docker_diagnostics.deployment_checks(self.sudo_socket, self.request['Image'], run=run)
        require(self.identity()['Daemon'] == self.request['ExpectedDaemon'], 'TargetIdentityChanged')
        return dict(Checks=checks)

    def container(self):
        ids = self.docker('container', 'ls', '-aq', '--no-trunc', '--filter',
                          'label=com.docker.compose.project=' + self.project).split()
        if not ids:
            return None
        require(all(re.fullmatch(rb"[0-9a-f]{64}", cid) for cid in ids), 'InvalidDockerOutput')
        if len(ids) != 1:
            names = self.docker('container', 'inspect', '--format',
                                '{{index .Config.Labels "com.docker.compose.service"}}',
                                *(cid.decode() for cid in ids)).decode().splitlines()
            removed = sorted(set(names) - {self.service})
            raise Rejected('ServiceRemovalBlocked' if removed else 'ProjectConflict', removed)
        cid = ids[0].decode('ascii')
        try:
            container = json.loads(self.docker('container', 'inspect', '--format', '{{json .}}', cid))
        except ValueError:
            raise Rejected('InvalidDockerOutput')
        require(isinstance(container, dict) and container.get('Id') == cid, 'InvalidDockerOutput')
        labels = container.get('Config', {}).get('Labels') or {}
        old_name = labels.get('com.docker.compose.service')
        if labels.get('com.docker.compose.project') == self.project and old_name and old_name != self.service:
            raise Rejected('ServiceRemovalBlocked', [old_name])
        return container

    def running(self, container, model, image_id=None, allow_stopped=False, match_release=True):
        require(container is not None, 'ServiceNotRunning')
        labels = container['Config']['Labels']
        expected = {'project': self.project, 'service': model.get('Service', self.service), 'oneoff': 'False',
                    'project.working_dir': str(self.directory)}
        require(all(labels.get('com.docker.compose.' + key) == value for key, value in expected.items()), 'ProjectConflict')
        require(labels.get('com.docker.compose.project.config_files') in (str(self.active), '-'), 'ProjectConflict')
        if model.get('ContainerName'):
            require(container.get('Name') == '/' + model['ContainerName'], 'ContainerNameConflict')
        if 'ShmSize' in model:
            require(container.get('HostConfig', {}).get('ShmSize') == model['ShmSize'], 'RunningConfigurationMismatch')
        state = container.get('State')
        status = state.get('Status') if isinstance(state, dict) else None
        require(status in ('created', 'restarting', 'running', 'removing', 'paused', 'exited', 'dead'), 'InvalidDockerOutput')
        require(status == 'running' or (allow_stopped and status in ('exited', 'created', 'dead', 'restarting')),
                'ServiceNotRunning')
        if match_release:
            require(labels.get('com.docker.compose.config-hash') == model['ServiceHash'], 'RunningConfigHashMismatch')
        actual = container['Image']
        require(re.fullmatch(IMAGE_ID, actual) and (not match_release or
                ((image_id is None or actual == image_id) and container['Config']['Image'] == model['Image'])),
                'RunningImageMismatch')
        net = container['NetworkSettings']
        allowed = set()
        ports = net['Ports'] if status == 'running' else container['HostConfig']['PortBindings']
        observed = {(key, item['HostIp'], item['HostPort']) for key, entries in (ports or {}).items() for item in entries or []}
        for binding in model.get('Bindings', [model]):
            key = f"{binding['ContainerPort']}/tcp"
            expected = (key, binding['HostIP'], str(binding['Port']))
            require(expected in observed, 'RunningConfigurationMismatch')
            allowed.add(expected)
            if binding['HostIP'] == '0.0.0.0':
                allowed.add((key, '::', str(binding['Port'])))
        require(observed <= allowed and set(net['Networks']) == {self.network}, 'RunningConfigurationMismatch')
        self.check_mounts(container, model)
        result = dict(Container=container['Id'], StartedAt=container['State']['StartedAt'], ImageId=actual)
        if status != 'running':
            result['State'] = status
        return result

    def check_mounts(self, container, model):
        expected_mounts = {(mount['Type'], str(self.directory / mount['Source']) if mount['Type'] == 'bind' else mount['Source'],
                            mount['Target'], not mount['ReadOnly']) for mount in model.get('Mounts', [])}
        actual_mounts = {(mount['Type'], mount.get('Name') if mount['Type'] == 'volume' else mount.get('Source'),
                          mount['Destination'], mount['RW']) for mount in container['Mounts']}
        require(actual_mounts == expected_mounts and len(container['Mounts']) == len(expected_mounts),
                'RunningConfigurationMismatch')

    def snapshot(self, ignore_stage=False, allow_pending=False, rollback=False, rollback_journal=None):
        self.directory_checks()
        pending = None
        if not allow_pending and os.path.lexists(self.pending):
            require(self.request.get('Recovery') and self.locked, 'StorageRecoveryRequired')
            pending = self.finished_operation()
        entries = set(self.directory.iterdir()) if self.directory.exists() else set()
        if ignore_stage:
            entries.discard(self.stage)
        container = self.container()
        volumes = self.docker('volume', 'ls', '-q', '--filter', 'label=com.docker.compose.project=' + self.project)
        labelled = volumes.decode('utf-8').splitlines()
        project_mode = bool(self.request.get('ProjectServices'))
        if not project_mode:
            require(not labelled, 'VolumeTopologyChanged')
        networks = self.docker('network', 'ls', '--format', '{{.Name}}').decode().splitlines()
        project_networks = self.docker('network', 'ls', '--filter', 'label=com.docker.compose.project=' + self.project,
                                       '--format', '{{.Name}}').decode().splitlines()
        if self.request.get('Recovery') and self.locked and container is None and not pending:
            for entry in list(entries):
                if re.fullmatch(r'\.devops-quick-[a-f0-9]{32}', entry.name):
                    meta = entry.lstat()
                    if stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and stat.S_IMODE(meta.st_mode) == 0o700:
                        entries.discard(entry)
        if not entries and container is None:
            require(self.network not in networks and not project_networks, 'ProjectConflict')
            require(not labelled, 'UnexpectedVolume')
            return dict(Type='First')
        require(self.active in entries, 'ProjectConflict')
        require(container is not None, 'ServiceNotRunning')
        require(networks.count(self.network) == 1 and
                project_networks == [self.network], 'ProjectConflict')
        network_labels = json.loads(self.docker('network', 'inspect', '--format', '{{json .Labels}}', self.network))
        require(network_labels and network_labels.get('com.docker.compose.project') == self.project and
                network_labels.get('com.docker.compose.network') == 'default', 'ProjectConflict')
        try:
            data = self.file_bytes(self.active)
            model = self.config(data)
        except Rejected as failure:
            if self.request.get('ProjectServices') or str(failure) in (*SUDO_ERRORS, 'DaemonConnectionFailed', 'TimedOut'):
                raise
            raise Rejected('PreviousComposeUnverified')
        except OSError:
            raise Rejected('PreviousComposeUnverified')
        state = dict(Type='Update', Model=model)
        if project_mode:
            state.update(self.storage_snapshot(model, container, labelled))
        runtime_model = model
        if self.request.get('Recovery') and os.path.lexists(self.release):
            record = json.loads(self.file_bytes(self.release, MAX_RECOVERY_RECORD))
            if (record['FileHash'] == model['FileHash'] and record['Project'] == self.project and
                    record['Directory'] == str(self.directory)):
                state['Release'] = record
                if record['Pins']:
                    runtime_model = self.pinned_config(data, model, record['Pins'])[1]
        try:
            if pending or rollback_journal:
                self.inspect_finished_state(pending or rollback_journal, data, state, container,
                                            check_previous_backup=not rollback_journal)
                state.pop('Release', None)
            elif self.request.get('Recovery') and state.get('Release'):
                record = state['Release']
                require(record['Identity'] == self.identity(), 'TargetIdentityChanged')
                state['Runtime'] = self.running(container, runtime_model, allow_stopped=True)
                require(all(self.service_runtime(state, name)['ImageId'] == image for name, image in record['Images'].items()),
                        'RunningImageMismatch')
            else:
                state['Runtime'] = self.running(container, runtime_model, allow_stopped=rollback)
        except Rejected as failure:
            if not rollback or str(failure) not in ('RunningConfigHashMismatch', 'RunningImageMismatch',
                                                    'RecoveryStateAmbiguous', 'BindStateChanged'):
                raise
            # A partially applied config can still identify the project's containers, ports, and mounts.
            state['Runtime'] = self.running(container, model, allow_stopped=True, match_release=False)
            state.pop('Release', None)
            if rollback_journal:
                state['Compatibility'] = rollback_journal.get('Compatibility') or rollback_journal['Token']
        return state

    def inspect_finished_state(self, pending, data, state, containers, check_previous_backup=True):
        approved = pending['Approved']
        require(approved['Identity'] == self.identity(), 'TargetIdentityChanged')
        previous, target = approved['Previous'], approved['Model']
        old = previous.get('Model', {})
        project_mode = bool(self.request.get('ProjectServices'))
        if check_previous_backup and previous['Type'] == 'Update':
            backup = type(self)(dict(self.request, BackupId=pending['Inputs']['BackupId']))
            folder, archived = backup.verified_archive(previous)
            backup.verify_archive_manifest(folder, archived)
            if project_mode:
                backup.verify_bind_backup(target, previous)

        model = state['Model']

        def inspect_runtime(pins, images):
            runtime_model = self.pinned_config(data, model, pins)[1]
            runtime = self.running(containers, runtime_model, allow_stopped=True)
            observed = runtime if project_mode else {self.service: runtime}
            require({name: row['ImageId'] for name, row in observed.items()} == images, 'RunningImageMismatch')
            return runtime

        state['Pending'] = pending['Token']
        if model['FileHash'] == target['FileHash']:
            try:
                pins = pending['Pins']
                images = {row['Service']: row['ImageId'] for row in self.service_rows(target)}
                runtime = inspect_runtime(pins, images)
                if project_mode:
                    self.verify_storage(target, previous, containers)
                state.update(Runtime=runtime, Pins=pins, ActiveReleaseId=pending.get('Selected', pending['Token']),
                             Compatibility=pending.get('Compatibility') or pending['Token'])
                return
            except Rejected as failure:
                # A reused tag or a bind-only change can leave both releases with the same Compose checksum.
                if model['FileHash'] != old.get('FileHash') or str(failure) not in (
                        'RunningConfigHashMismatch', 'RunningImageMismatch', 'BindStateChanged'):
                    raise
        require(model['FileHash'] == old.get('FileHash'), 'RecoveryStateAmbiguous')
        record = previous.get('Release', {})
        pins = previous.get('Pins', record.get('Pins', {}))
        images = {row['Service']: self.service_runtime(previous, row['Service'])['ImageId']
                  for row in self.service_rows(old)}
        stage = self.directory / ('.devops-quick-' + pending['Token'])
        if not pending.get('Selected') and (stage / 'recovery-attempt').exists():
            pins = dict(pins, **{name: images[name] for name in self.affected_services(previous, target)})
        runtime = inspect_runtime(pins, images)
        self.recovery_storage(previous, {}, containers, restored=True)
        active_id = self.release_id(record) if record else previous.get('ActiveReleaseId')
        state.update(Runtime=runtime, Pins=pins, ActiveReleaseId=active_id,
                     Compatibility=pending.get('Compatibility') or pending['Token'])

    def pending_journal(self):
        marker = self.file_bytes(self.pending)
        require(re.fullmatch(rb'[a-f0-9]{32}', marker), 'RecoveryEvidenceUnavailable')
        token = marker.decode('ascii')
        stage = self.directory / ('.devops-quick-' + token)
        meta = stage.lstat() if stage.exists() else None
        require(meta and stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                stat.S_IMODE(meta.st_mode) == 0o700, 'OperationCompletionUnknown')
        try:
            journal = json.loads(self.file_bytes(stage / 'pending.json', MAX_RECOVERY_RECORD))
            require(journal['Token'] == token and journal['Tracked'] is True, 'OperationCompletionUnknown')
        except (Rejected, OSError, KeyError, ValueError, TypeError):
            raise Rejected('OperationCompletionUnknown') from None
        return journal

    def finished_operation(self, journal=None):
        journal = journal or self.pending_journal()
        receipt = self.directory / ('.devops-quick-' + journal['Token']) / 'compose-operation'
        try:
            require(self.file_bytes(receipt) in (b'not-started', b'finished'), 'OperationCompletionUnknown')
        except (Rejected, OSError):
            raise Rejected('OperationCompletionUnknown') from None
        return journal

    def inspect_access(self, check_directory=True):
        if check_directory:
            self.directory_checks()
        if self.sudo_socket:
            require(self.request['ExpectedUid'] == self.uid, 'DeployUserChanged')
            self.docker('compose', 'version', code='ComposeMissing')
        else:
            cli, compose, daemon = docker_diagnostics.check_docker(local_daemon=True)
            self.ordinary_access = {'OK': 'VERIFIED', 'RESTRICTED': 'RESTRICTED'}.get(daemon['Status'], 'UNVERIFIED')
            for check in (cli, compose, daemon):
                if check['Status'] != 'OK':
                    raise Rejected(check['Reason'], socket_id=check['Observations'].get('SudoSocket'))
        identity = self.identity()
        if self.sudo_socket:
            self.sudo_access = 'VERIFIED'
        return identity

    def inspect(self, data):
        identity = self.inspect_access()
        if self.request.get('VerifyPendingRelease'):
            return self.verify_pending_release(data, identity)
        with self.lock(project_only=not self.directory.exists()):
            previous = self.snapshot()
            if previous['Type'] == 'Update' and self.request.get('Recovery') and previous.get('Release'):
                record = previous['Release']
                if record['Identity'] == identity:
                    try:
                        data_on_host = self.file_bytes(self.active)
                        runtime = self.pinned_config(data_on_host, previous['Model'], record['Pins'])[1]
                        self.verify_release(runtime, previous, record['Checks'])
                    except Rejected as failure:
                        if str(failure) not in (*HEALTH_FAILURES, 'ServiceNotRunning'):
                            raise
                        previous['NeedsFix'] = True
        _, model = self.release_config(data, previous)
        self.check_container_names(previous, model)
        if self.request.get('ProjectServices'):
            self.check_topology(previous, model)
            self.plan_storage(previous, model)
            self.resolve_images(model, allow_missing=True)
            require(self.identity() == identity, 'TargetIdentityChanged')
            primary = next(row for row in model['Services'] if row['Service'] == self.service)
            return self.inspection(identity, model, previous, primary['ImageStatus'])
        if previous['Type'] == 'Update':
            addresses = {b['Port']: b['HostIP'] for b in previous['Model']['Bindings']}
            require(all(addresses.get(b['Port'], b['HostIP']) == b['HostIP'] for b in model['Bindings']),
                    'UpdateAddressChanged')
        image_status = 'OK'
        try:
            model['ImageId'] = self.local_image(model['Image'])
        except Rejected as failure:
            if str(failure) not in ('ImageUnavailable', 'ImageLookupFailed', 'InvalidImageOutput',
                                    'ImageAccessDenied', 'ImageDeclaresVolumes'):
                raise
            image_status = str(failure)
        require(self.identity() == identity, 'TargetIdentityChanged')
        return self.inspection(identity, model, previous, image_status)

    def verify_pending_release(self, data, identity):
        with self.lock():
            marker = self.file_bytes(self.pending) if os.path.lexists(self.pending) else None
            require(marker is None or re.fullmatch(rb'[a-f0-9]{32}', marker), 'RecoveryEvidenceUnavailable')
            tracked = self.request.get('Recovery')
            current = self.snapshot(allow_pending=not tracked)
            require(current['Type'] == 'Update', 'PreviousComposeUnverified')
            require(not current['Model'].get('Volumes'), 'PersistentDataCompatibilityUnverified')
            model = self.config(data, self.request['Image'])
            require(model['ModelHash'] == current['Model']['ModelHash'], 'RecoveryReferenceMismatch')
            if self.request.get('ProjectServices'):
                self.plan_storage(current, model)
                require(all(entry['Action'] == 'Reuse' for entry in model.get('BindPlan', {}).values()),
                        'RecoveryReferenceMismatch')
                self.resolve_images(model, allow_missing=False)
            else:
                model['ImageId'] = self.local_image(model['Image'])
            images = {row['Service']: row['ImageId'] for row in self.service_rows(model)}
            checks = self.current_checks(model)
            require(all(self.service_runtime(current, name)['ImageId'] == image for name, image in images.items()),
                    'RunningImageMismatch')
            pins = current.get('Pins', current.get('Release', {}).get('Pins', {}))
            runtime_model = self.pinned_config(self.file_bytes(self.active), current['Model'], pins)[1]
            verified = self.verify_release(runtime_model, current, checks)
            latest_marker = self.file_bytes(self.pending) if os.path.lexists(self.pending) else None
            require(self.identity() == identity and self.snapshot(allow_pending=not tracked) == current and
                    latest_marker == marker, 'RecoveryStateAmbiguous')
            review = digest(serialized([marker.decode('ascii') if marker else None, identity, current, checks, images]))
            recorded_release = None
            if self.request.get('PendingReview') is not None:
                require(review == self.request['PendingReview'], 'PendingReviewChanged')
                self.published = True
                for name, item in verified.items():
                    if item['DockerHealth'] == 'healthy':
                        checks[name]['DockerHealthRequired'] = True
                if tracked:
                    compatibility = current.get('Compatibility', current.get('Release', {}).get('Compatibility', 'initial'))
                    self.publish_verified(current, identity, checks, images, pins, compatibility)
                    recorded_release = self.request['Token']
                else:
                    self.record_release(current['Model'], identity, checks, images, pins)
                if marker is not None:
                    self.pending.unlink()
            return dict(PendingReview=review, HadPendingMarker=marker is not None, ComposeSHA256=current['Model']['FileHash'],
                        ReleaseId=recorded_release, Services=[dict(Service=name, **item) for name, item in verified.items()])

    def inspection(self, identity, model, previous, image_status):
        result = dict(Identity=identity, Model=model, Previous=previous, ImageStatus=image_status)
        if self.request.get('Recovery'):
            result['Rollback'] = self.rollback_plan(identity, previous, model)
            previous.pop('NeedsFix', None)
        return result

    def check_container_names(self, previous, model):
        prior_model = previous.get('Model', {})
        prior = {row.get('Service', self.service): row.get('ContainerName')
                 for row in prior_model.get('Services', [prior_model])} if prior_model else {}
        runtime = previous.get('Runtime', {})
        names = set()
        for row in model.get('Services', [model]):
            service, name = row.get('Service', self.service), row.get('ContainerName')
            if service in prior and prior[service] != name:
                raise Rejected('ContainerNameChangeBlocked', [service])
            if name:
                if name in names:
                    raise Rejected('ContainerNameConflict', [service, name])
                names.add(name)
                existing = (runtime.get(service, {}) if self.request.get('ProjectServices') else runtime).get('Container')
                ids = self.docker('container', 'ls', '-aq', '--no-trunc', '--filter', f'name=^/{re.escape(name)}$')
                if ids.decode('ascii').splitlines() != ([existing] if existing else []):
                    raise Rejected('ContainerNameConflict', [service, name])

    def release_config(self, data, previous):
        if (self.request.get('ProjectServices') and previous.get('Model', {}).get('Volumes') and
                data.startswith(b'{')):
            validate_source(data, project=True)
            document = json.loads(data)
            reused = set(previous['Model']['Volumes']).intersection(document.get('volumes', {}))
            if reused:
                for settings in document['services'].values():
                    for mount in settings.get('volumes', []):
                        if mount['type'] == 'volume' and mount['source'] in reused:
                            mount['volume'] = {'nocopy': True}
                protected = json.dumps(document, separators=(',', ':')).encode('ascii')
                model = self.config(protected, self.request['Image'], volume_nocopy=reused)
                model['InputHash'] = digest(data)
                return protected, model
        return data, self.config(data, self.request['Image'])

    def build_stage(self):
        token = self.request['Token']
        require(re.fullmatch(r'[a-f0-9]{32}', token), 'BuildStageUnavailable')
        parent = Path('/var/tmp' if self.directory == Path('/tmp') else '/tmp')
        meta = parent.lstat()
        require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == 0 and meta.st_mode & stat.S_ISVTX,
                'BuildStageUnavailable')
        return parent / ('.devops-quick-build-' + token)

    def verify_build_stage(self, stage):
        meta = stage.lstat()
        require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                stat.S_IMODE(meta.st_mode) == 0o700, 'BuildStageUnavailable')

    def prepare_build(self):
        self.check_previous()
        try:
            self.build_stage().mkdir(mode=0o700)
        except OSError:
            raise Rejected('BuildStageUnavailable')
        return {}

    def build_image(self):
        approved = self.request['Approved']
        require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
        image = self.request.get('BuildImage', self.request['Image'])
        images = [s['Image'] for s in approved['Model'].get('Services', [approved['Model']])]
        require(image in images and re.fullmatch(IMAGE_REF, image) and '@' not in image,
                'ImageReferenceMismatch')
        if self.request.get('ProjectServices'):
            require(any(s['Image'] == image for s in self.request['ProjectServices']), 'ImageReferenceMismatch')
        dockerfile = self.request['Dockerfile']
        require(dockerfile != '-' and re.fullmatch(r'[A-Za-z0-9_. -]+(?:/[A-Za-z0-9_. -]+)*', dockerfile) and
                all(part not in ('.', '..') for part in dockerfile.split('/')), 'UnsafeBuildPath')
        options = []
        for arg in self.request.get('BuildArgs', []):
            require(re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9_./+,\-]*', arg), 'InvalidBuildArguments')
            options.extend(('--build-arg', arg))
        stage = self.build_stage()
        result_path = stage / ('build-result-' + self.request['Token'] + '.json')
        try:
            self.verify_build_stage(stage)
            require(not os.path.lexists(result_path), 'BuildStageUnavailable')
            fd = os.open(stage / 'context.tar.gz', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            raise Rejected('BuildStageUnavailable')
        with os.fdopen(fd, 'rb') as archive:
            meta = os.fstat(archive.fileno())
            require(stat.S_ISREG(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022,
                    'BuildStageUnavailable')
            checksum = hashlib.sha256()
            for chunk in iter(lambda: archive.read(1024 * 1024), b''):
                checksum.update(chunk)
            require(checksum.hexdigest() == self.request['ArchiveHash'], 'BuildArchiveMismatch')
            archive.seek(0)
            self.check_previous()
            try:
                self.local_image(image)
            except Rejected as failure:
                if str(failure) != 'ImageUnavailable':
                    raise
            else:
                raise Rejected('ImageStateChanged')
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            self.docker('build', '--quiet', '--metadata-file', str(result_path), '--tag', image, '--file', dockerfile,
                        *options, '-', code='ImageBuildFailed', stdin=archive, seconds=600)
        try:
            fd = os.open(result_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'rb') as result:
                meta = os.fstat(result.fileno())
                require(stat.S_ISREG(meta.st_mode) and meta.st_uid == (0 if self.sudo_socket else self.uid) and
                        not meta.st_mode & 0o022 and meta.st_size <= MAX_FILE, 'InvalidBuildOutput')
                metadata = json.loads(result.read(MAX_FILE + 1))
        except (OSError, ValueError):
            raise Rejected('InvalidBuildOutput')
        require(isinstance(metadata, dict), 'InvalidBuildOutput')
        # The classic image store uses the config digest. The containerd store can use the manifest digest.
        digests = [metadata[key] for key in ('containerimage.config.digest', 'containerimage.digest') if key in metadata]
        require(digests and all(isinstance(value, str) and re.fullmatch(IMAGE_ID, value) for value in digests),
                'InvalidBuildOutput')
        return dict(BuildDigests=digests)

    def verify_image(self):
        identity = self.request['Approved']['Identity']
        require(self.identity() == identity, 'TargetIdentityChanged')
        image_id = self.image_for_model(self.request.get('BuildImage', self.request['Image']), self.request['Approved']['Model'])
        digests = self.request['BuildDigests']
        require(isinstance(digests, list) and 1 <= len(digests) <= 2 and image_id in digests, 'BuiltImageMismatch')
        require(self.identity() == identity, 'TargetIdentityChanged')
        return dict(ImageId=image_id)

    def pull_image(self):
        approved = self.request['Approved']
        image = self.request['PullImage']
        rows = approved['Model'].get('Services', [approved['Model']])
        require(re.fullmatch(IMAGE_REF, image) and not image.startswith('-') and
                any(row['Image'] == image and not row.get('ImageId') for row in rows), 'ImageReferenceMismatch')
        self.check_previous()
        try:
            self.image_for_model(image, approved['Model'])
        except Rejected as failure:
            if str(failure) != 'ImageUnavailable':
                raise
        else:
            raise Rejected('ImageStateChanged')
        output = self.docker('pull', '--', image, seconds=300, code='ImagePullFailed')
        digests = re.findall(rb'(?m)^Digest: (sha256:[a-f0-9]{64})\r?$', output)
        require(len(digests) == 1, 'PulledImageMismatch')
        pulled = digests[0].decode('ascii')
        if '@' in image:
            require(image.rsplit('@', 1)[1] == pulled, 'PulledImageMismatch')
            immutable = image
        else:
            immutable = image.rsplit(':', 1)[0] + '@' + pulled
        image_id = self.image_for_model(image, approved['Model'], immutable)
        require(self.image_for_model(image, approved['Model']) == image_id, 'PulledImageMismatch')
        require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
        return dict(ImageId=image_id)

    def cleanup_build(self):
        require(self.uid == self.request['Approved']['Identity']['Uid'], 'BuildCleanupUnverified')
        try:
            stage = self.build_stage()
            self.verify_build_stage(stage)
            (stage / 'context.tar.gz').unlink(missing_ok=True)
            (stage / ('build-result-' + self.request['Token'] + '.json')).unlink(missing_ok=True)
            stage.rmdir()
        except (OSError, Rejected):
            raise Rejected('BuildCleanupUnverified')
        return {}

    def check_previous(self, ignore_stage=False):
        approved = self.request['Approved']
        require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
        try:
            with self.lock(project_only=not self.directory.exists()):
                same = self.snapshot(ignore_stage) == approved['Previous']
        except Rejected as failure:
            if str(failure) in (*SUDO_ERRORS, 'DockerStateUnavailable', 'DaemonConnectionFailed', 'TimedOut'):
                raise
            same = False
        require(same, 'PreviousStateChanged')

    def prepare(self):
        self.check_previous()
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        with self.lock():
            self.check_previous()
            if self.request.get('ProjectServices'):
                approved = self.request['Approved']
                self.verify_bind_backup(approved['Model'], approved['Previous'])
            self.stage.mkdir(mode=0o700)
        return {}

    def verified_archive(self, previous):
        backup_id = self.request.get('BackupId')
        require(isinstance(backup_id, str) and backup_id, 'BackupContentMismatch')
        backup = Path(self.env['HOME']) / '.devops-cli-backups' / backup_id
        payload = backup / 'archive' / 'files' / self.active.relative_to(self.active.anchor)
        try:
            if self.request.get('Recovery'):
                require(re.fullmatch('[a-f0-9]{32}', backup_id), 'BackupContentMismatch')
                home = backup.parent.parent
                for path in reversed([p for p in payload.parents if p == home or home in p.parents]):
                    meta = path.lstat()
                    require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022,
                            'BackupContentMismatch')
            data = self.file_bytes(payload)
            require(digest(data) == previous['Model']['FileHash'], 'BackupContentMismatch')
        except (OSError, Rejected):
            raise Rejected('BackupContentMismatch') from None
        return backup, data

    def verify_archive_manifest(self, folder, data, manifest_hash=None):
        try:
            manifest = self.file_bytes(folder / 'archive' / 'manifest.tsv')
            if manifest_hash:
                require(digest(manifest) == manifest_hash, 'BackupContentMismatch')
                return
            header, *rows = manifest.decode().splitlines()
            fields = header.split('\t')
            require(len(fields) == 5 and fields[:3] == ['DEVOPS_BACKUP', '1', self.request['BackupId']] and
                    rows == [f"{len(data)}\t{digest(data)}\t{self.active}\tfiles{self.active}"], 'BackupContentMismatch')
        except (OSError, ValueError):
            raise Rejected('BackupContentMismatch') from None

    def apply(self):
        approved = self.request['Approved']
        previous = approved['Previous']
        if self.request.get('Recovery') and previous['Type'] == 'Update':
            require(approved['Rollback']['Status'] in ('READY', 'FIX ONLY') or self.request.get('ManualRecovery') is True,
                    'RollbackNotReady')
        with self.lock():
            self.check_previous(ignore_stage=True)
            has_binds = bool(self.request.get('BindInputs'))
            if has_binds or approved['Model'].get('InputHash'):
                stage = self.stage.lstat()
                require(stat.S_ISDIR(stage.st_mode) and stage.st_uid == self.uid and
                        stat.S_IMODE(stage.st_mode) == 0o700, 'StagedBindMismatch' if has_binds else 'StagedFileUnavailable')
            if previous['Type'] == 'Update':
                self.verified_archive(previous)
            try:
                incoming = self.file_bytes(self.staged)
            except (OSError, Rejected):
                raise Rejected('StagedFileUnavailable')
            require(digest(incoming) == approved['Model'].get('InputHash', approved['Model']['FileHash']), 'StagedContentMismatch')
            data, model = self.release_config(incoming, previous)
            self.check_container_names(previous, model)
            old = previous.get('Model')
            old_ports = {binding['Port'] for row in self.service_rows(old)
                         if not previous.get('Runtime') or
                         not self.service_runtime(previous, row.get('Service', self.service)).get('State')
                         for binding in row.get('Bindings', [row])} if old else set()
            for binding in model.get('Bindings', [model]):
                if binding['Port'] not in old_ports:
                    self.check_free_port(binding['Port'])
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            if self.request.get('ProjectServices'):
                self.plan_storage(previous, model)
                self.resolve_images(model, allow_missing=False)
            else:
                model['ImageId'] = self.local_image(model['Image'])
            changed = sorted(key for key in model if model[key] != approved['Model'].get(key))
            if changed:
                code = 'StagedImageChanged' if changed == ['ImageId'] else 'EffectivePlanChanged'
                raise Rejected(code, changed)
            if data != incoming:
                with tempfile.NamedTemporaryFile(dir=self.stage, delete=False) as staged:
                    try:
                        staged.write(data)
                        staged.close()
                        os.replace(staged.name, self.staged)
                    finally:
                        Path(staged.name).unlink(missing_ok=True)
            replacements = []
            if model.get('BindPlan') or model.get('Volumes'):
                replacements = self.prepare_storage(model, previous)
                self.check_previous(ignore_stage=True)
                self.plan_storage(previous, model)
                require(model.get('BindPlan') == approved['Model'].get('BindPlan'), 'BindStateChanged')
            apply_data = data
            if self.request.get('Recovery') and previous['Type'] == 'Update':
                changed_services = self.affected_services(previous, model)
                old_pins = previous.get('Pins', previous.get('Release', {}).get('Pins', {}))
                self.retained_pins = {name: pin for name, pin in old_pins.items()
                                      if name not in changed_services}
                if self.retained_pins:
                    apply_data, self.runtime_model = self.pinned_config(data, model, self.retained_pins)
                self.prepare_recovery(approved)
                self.check_previous(ignore_stage=True)
                self.verified_archive(previous)
                if self.request.get('ProjectServices'):
                    self.verify_bind_backup(model, previous)
                    self.resolve_images(model, allow_missing=False)
                else:
                    model['ImageId'] = self.local_image(model['Image'])
                require(model == approved['Model'], 'EffectivePlanChanged')
            if self.request.get('Recovery') or model.get('BindPlan') or model.get('Volumes'):
                if self.request.get('Recovery'):
                    fields = ('Service', 'BackupId', 'ProjectServices', 'HealthPath', 'VersionPath', 'VersionHash')
                    self.register_project(approved['Identity'])
                    evidence = dict(Approved=approved, Pins=self.retained_pins, Token=self.request['Token'], Tracked=True,
                                    Compatibility=self.compatibility(approved),
                                    Inputs={key: self.request[key] for key in fields if key in self.request})
                    journal = serialized(evidence)
                    require(len(journal) <= MAX_RECOVERY_RECORD, 'RecoveryEvidenceUnavailable')
                    self.atomic_bytes(self.stage / 'pending.json', journal)
                    self.atomic_bytes(self.stage / 'compose-operation', b'not-started')
                if previous.get('Pending'):
                    require(self.file_bytes(self.pending) == previous['Pending'].encode('ascii'), 'PreviousStateChanged')
                else:
                    require(not os.path.lexists(self.pending), 'PreviousStateChanged')
                self.atomic_bytes(self.pending, self.request['Token'].encode('ascii'))
            if replacements:
                self.published = True
                self.promote_binds(replacements)
            if previous['Type'] == 'First':
                os.link(self.staged, self.active, follow_symlinks=False)
            else:
                os.replace(self.staged, self.active)
            self.published = True
            self.compose_published = True
            # Feed the validated snapshot to privileged Compose so it cannot reopen a deploy-user-owned YAML file.
            source, options = ('-', {'data': apply_data}) if self.sudo_socket or self.retained_pins else (self.active, {})
            args = ('--no-build', '--pull', 'never') if self.request.get('ProjectServices') else (
                '--no-deps', '--no-build', '--pull', 'never', self.service)
            self.progress('Applying Docker Compose')
            if model.get('BindPlan'):
                force = self.recreate_for_binds(previous, model)
                if force:
                    self.compose(source, 'up', '--detach', '--no-deps', '--force-recreate', *args, *force,
                                 seconds=90, code='ComposeUpFailed', **options)
            self.compose(source, 'up', '--detach', *args, seconds=90, code='ComposeUpFailed', **options)
        return {}

    def service_rows(self, model):
        return model.get('Services', [dict(model, Service=self.service)])

    def service_runtime(self, previous, name):
        runtime = previous['Runtime']
        return runtime[name] if self.request.get('ProjectServices') else runtime

    def affected_services(self, previous, model):
        old = {row['Service']: row for row in self.service_rows(previous['Model'])}
        replaced = {source for source, entry in model.get('BindPlan', {}).items() if entry['Action'] == 'Replace'}
        names = []
        for row in self.service_rows(model):
            name = row['Service']
            if (name not in old or row['ServiceHash'] != old[name]['ServiceHash'] or
                    row.get('ConfigDigest') != old[name].get('ConfigDigest') or
                    self.service_runtime(previous, name).get('State') or
                    row.get('ImageId') != self.service_runtime(previous, name)['ImageId'] or
                    any(m['Type'] == 'bind' and m['Source'] in replaced for m in (*row.get('Mounts', []),
                                                                               *old[name].get('Mounts', [])))):
                names.append(name)
        return names

    def check_recovery_images(self, previous, names):
        for row in self.service_rows(previous['Model']):
            name = row['Service']
            if name in names:
                expected = self.service_runtime(previous, name)['ImageId']
                covered = {m['Target'] for m in row.get('Mounts', []) if m['Type'] == 'volume'}
                try:
                    require(self.local_image(expected, covered) == expected, 'PreviousImageUnavailable')
                except Rejected as failure:
                    if str(failure) in ('ImageUnavailable', 'ImageDeclaresVolumes', 'PreviousImageUnavailable'):
                        raise Rejected('PreviousImageUnavailable', [name]) from None
                    raise

    def rollback_plan(self, identity, previous, model):
        if previous['Type'] != 'Update':
            return dict(Status='SKIPPED', Blocker='FirstDeployment', Services=[])
        names = self.affected_services(previous, model)
        old = previous['Model']
        record = previous.get('Release')
        blocker = None
        if self.request.get('ManualRecovery'):
            blocker = 'OperatorSelectedManualRecovery'
        elif ({row['Service'] for row in self.service_rows(old)} != {row['Service'] for row in self.service_rows(model)} or
              any(entry['Action'] == 'Create' for entry in model.get('BindPlan', {}).values())):
            blocker = 'RecoveryTopologyChanged'
        elif any(m['Type'] == 'volume' and not m['ReadOnly'] for candidate in (old, model)
                 for row in self.service_rows(candidate) for m in row.get('Mounts', [])):
            blocker = 'PersistentDataCompatibilityUnverified'
        elif previous.get('Pending') or previous.get('NeedsFix'):
            return dict(Status='FIX ONLY', Blocker='PreviousReleaseUnhealthy' if previous.get('NeedsFix')
                        else 'PreviousReleaseUnverified', Services=names)
        elif not record or record['Identity'] != identity or record['Images'] != {
                row['Service']: self.service_runtime(previous, row['Service'])['ImageId'] for row in self.service_rows(old)}:
            blocker = 'PreviousChecksUnavailable'
        if not blocker:
            try:
                self.check_recovery_images(previous, names)
            except Rejected as failure:
                return dict(Status='MANUAL REQUIRED', Blocker=str(failure), Services=names, BlockedServices=failure.changed)
        return dict(Status='MANUAL REQUIRED' if blocker else 'READY', Blocker=blocker, Services=names)

    def current_checks(self, model):
        specs = self.request.get('ProjectServices') or [dict(self.request, Service=self.service)]
        return {row['Service']: dict(Port=row.get('Port'), **{key: spec[key] for key in
                ('HealthPath', 'VersionPath', 'VersionHash', 'DockerHealthOnly') if spec.get(key)})
                for row in self.service_rows(model) for spec in specs if spec['Service'] == row['Service']}

    def atomic_bytes(self, path, data):
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as staged:
            try:
                staged.write(data)
                staged.close()
                os.replace(staged.name, path)
            finally:
                Path(staged.name).unlink(missing_ok=True)

    def prepare_recovery(self, approved):
        previous, model = approved['Previous'], approved['Model']
        backup, data = self.verified_archive(previous)
        policy = approved['Rollback']
        names = self.affected_services(previous, model)
        require(set(names) <= set(policy['Services']), 'EffectivePlanChanged')
        if policy['Status'] == 'READY':
            self.check_recovery_images(previous, policy['Services'])
            record = previous['Release']
            old_runtime = self.pinned_config(data, previous['Model'], record['Pins'])[1]
            try:
                self.verify_release(old_runtime, previous, record['Checks'])
            except Rejected as failure:
                raise Rejected('PreviousChecksFailed', failure.changed) from None
            if not record.get('ReleaseId'):
                self.save_history(previous, record, data)
        with (backup / 'recovery.json').open('xb') as stream:
            stream.write(serialized(dict(Identity=approved['Identity'], Directory=str(self.directory),
                                         Project=self.project, BackupId=self.request['BackupId'],
                                         Previous=previous, Rollback=policy, AffectedServices=names)))

    def pinned_config(self, data, model, pins):
        if not pins:
            return data, model
        if data.startswith(b'{'):
            document = json.loads(data)
        else:
            effective = json.loads(self.compose('-', 'config', '--format', 'json', data=data, code='InvalidCompose'))
            document = {'services': effective['services']}
            for settings in document['services'].values():
                settings.pop('networks')
            # Compose interpolates the input again. Preserve literal dollar signs in resolved values.
            document = json.loads(serialized(document).replace(b'$', b'$$'))
        reused = model.get('Volumes', {})
        for name, image in pins.items():
            require(re.fullmatch(IMAGE_ID, image), 'PreviousImageUnavailable')
            settings = document['services'][name]
            settings['image'] = image
            for mount in settings.get('volumes', []):
                if mount['type'] == 'volume' and mount['source'] in reused:
                    mount['volume'] = {'nocopy': True}
        pinned = serialized(document)
        return pinned, self.config(pinned)

    def containers_by_service(self):
        containers = self.container()
        if self.request.get('ProjectServices'):
            return containers or {}
        return {self.service: containers} if containers else {}

    def verify_release(self, runtime_model, previous, checks, replaced=()):
        initial = self.containers_by_service()
        rows = self.service_rows(runtime_model)
        require(set(initial) == set(checks) == {row['Service'] for row in rows}, 'ProjectConflict')
        verified, results = {}, {}
        for row in rows:
            name = row['Service']
            spec = checks[name]
            prior = self.service_runtime(previous, name)
            try:
                runtime = Deployment.running(self, initial[name], row, prior['ImageId'])
                if name not in replaced:
                    require(runtime == prior, 'UnchangedContainerReplaced')
                self.progress(f'Checking {name} health')
                health = self.docker_health(initial[name], lambda: self.containers_by_service().get(name))
                if spec.get('DockerHealthOnly') or spec.get('DockerHealthRequired'):
                    require(health == 'healthy', 'DockerHealthFailed')
                http_health, version = None, None
                if spec.get('HealthPath'):
                    http_health = probe(spec['HealthPath'], spec['Port'])
                    require(http_health['Status'] == 'PASS', 'HttpHealthFailed')
                if spec.get('VersionPath'):
                    version = probe(spec['VersionPath'], spec['Port'], spec['VersionHash'])
                    require(version['Status'] == 'PASS', 'HttpVersionFailed')
                verified[name] = runtime
                results[name] = dict(**runtime, Image=row.get('Image'), Health=http_health, Version=version,
                                     DockerHealth=health)
            except Rejected as failure:
                raise Rejected(str(failure), [name]) from None
        final = self.containers_by_service()
        require(set(final) == set(verified), 'ProjectConflict')
        for row in rows:
            name = row['Service']
            if Deployment.running(self, final[name], row, verified[name]['ImageId']) != verified[name]:
                raise Rejected('ServiceChangedDuringVerification', [name])
            if final[name]['State'].get('Health', {}).get('Status', 'healthy') != 'healthy':
                raise Rejected('DockerHealthFailed', [name])
        return results

    def record_release(self, model, identity, checks, images, pins, release_id=None, compatibility=None):
        record = dict(Project=self.project, Directory=str(self.directory), FileHash=model['FileHash'],
                      Identity=identity, Checks=checks, Images=images, Pins=pins)
        if release_id:
            record.update(ReleaseId=release_id, Compatibility=compatibility)
        self.atomic_bytes(self.release, serialized(record))

    def publish_verified(self, current, identity, checks, images, pins, compatibility):
        model = current['Model']
        record = dict(Project=self.project, Directory=str(self.directory), FileHash=model['FileHash'],
                      Identity=identity, Checks=checks, Images=images, Pins=pins,
                      ReleaseId=self.request['Token'], Compatibility=compatibility)
        self.save_history(current, record, self.file_bytes(self.active))
        self.record_release(model, identity, checks, images, pins, record['ReleaseId'], compatibility)

    def private_directory(self, path, create=False, mask=0o077):
        if create:
            path.mkdir(mode=0o700, exist_ok=True)
        meta = path.lstat()
        require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & mask,
                'RecoveryEvidenceUnavailable')
        return path

    def history_root(self, create=False):
        home = self.private_directory(Path(self.env['HOME']), mask=0o022)
        return self.private_directory(home / '.devops-quick-history', create)

    def project_history(self, create=False):
        key = digest(serialized([self.project, str(self.directory)]))
        return self.private_directory(self.history_root(create) / key, create)

    def register_project(self, identity):
        path = self.project_history(True) / 'project.json'
        target = dict(Project=self.project, Directory=str(self.directory), Identity=identity)
        if os.path.lexists(path):
            require(json.loads(self.file_bytes(path)) == target, 'TargetIdentityChanged')
        else:
            self.atomic_bytes(path, serialized(target))

    def managed_projects(self, identity):
        targets = {}
        try:
            root = self.history_root()
        except FileNotFoundError:
            root = None
        for path in root.iterdir() if root else ():
            if re.fullmatch('[a-f0-9]{64}', path.name):
                try:
                    target = json.loads(self.file_bytes(self.private_directory(path) / 'project.json'))
                except FileNotFoundError:
                    continue
                targets[(target['Project'], target['Directory'])] = target
        # Discover T26 targets that predate the durable project index.
        rows = self.docker('container', 'ls', '-a', '--no-trunc', '--filter', 'label=com.docker.compose.project',
                           '--format', '{{json .}}').decode().splitlines()
        for line in rows:
            labels = dict(label.split('=', 1) for label in json.loads(line)['Labels'].split(',') if '=' in label)
            project = labels.get('com.docker.compose.project', '')
            directory = labels.get('com.docker.compose.project.working_dir', '')
            if not re.fullmatch('[a-z0-9][a-z0-9_-]{0,62}', project) or not directory.startswith('/'):
                continue
            target = ProjectDeployment(dict(self.request, Project=project, Directory=directory))
            try:
                target.directory_checks()
                if os.path.lexists(target.release) or os.path.lexists(target.pending):
                    targets.setdefault((project, directory), dict(Project=project, Directory=directory, Identity=identity))
            except (OSError, Rejected):
                continue
        return dict(Projects=[dict(Project=project, Directory=directory) for (project, directory), target
                              in sorted(targets.items()) if target['Identity'] == identity])

    def compatibility(self, approved):
        previous, model = approved['Previous'], approved['Model']
        record = previous.get('Release', {})
        previous_epoch = previous.get('Compatibility', record.get('Compatibility'))
        if (self.request.get('ManualRecovery') or
                approved.get('Rollback', {}).get('Blocker') == 'OperatorSelectedManualRecovery' or
                any(not mount['ReadOnly'] for candidate in (previous.get('Model'), model) if candidate
                    for row in self.service_rows(candidate) for mount in row.get('Mounts', []))):
            return self.request['Token']
        return previous_epoch or 'initial'

    def copy_archive_binds(self, current, root):
        if not current.get('BindState'):
            return
        root.mkdir(mode=0o700)

        def capture(name, stream, _meta):
            path = root / name
            if stream is None:
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open('xb') as destination:
                    shutil.copyfileobj(stream, destination)

        for source, expected in current['BindState'].items():
            scan = bind_tree(self.directory, source, self.uid, emit=capture, stamps=True)
            require(scan == expected, 'BindStateChanged')
            archived = bind_tree(root, source, self.uid)
            require(all(expected[key] == value for key, value in archived.items()), 'BackupContentMismatch')

    def archive_snapshot(self, backup_id, current, data, stamp):
        root = self.private_directory(Path(self.env['HOME']), mask=0o022)
        store = self.private_directory(root / '.devops-cli-backups', True)
        backup = store / backup_id
        require(not os.path.lexists(backup), 'BackupContentMismatch')
        with tempfile.TemporaryDirectory(prefix='.stage-', dir=store) as path:
            temp = Path(path)
            staged = temp / 'backup'
            relative = 'files' + str(self.active)
            archive = staged / 'archive'
            payload = archive / relative
            require(not any(char in str(self.active) for char in '\r\n\t'), 'UnsafeDeploymentDirectory')
            require(digest(data) == current['Model']['FileHash'], 'ActiveContentChanged')
            payload.parent.mkdir(parents=True)
            payload.write_bytes(data)
            manifest = (f'DEVOPS_BACKUP\t1\t{backup_id}\t{stamp}\tQuick Deploy\n'
                        f'{len(data)}\t{digest(data)}\t{self.active}\t{relative}\n').encode()
            (archive / 'manifest.tsv').write_bytes(manifest)
            self.copy_archive_binds(current, staged / 'binds')
            require(self.file_bytes(self.active) == data and self.file_bytes(payload) == data and
                    self.file_bytes(archive / 'manifest.tsv') == manifest, 'BackupContentMismatch')
            staged.rename(backup)
        return digest(manifest)

    def save_history(self, current, record, data):
        self.register_project(record['Identity'])
        history = self.project_history()
        release_id = self.release_id(record)
        path = history / (release_id + '.json')
        if os.path.lexists(path):
            return
        stamp = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
        model = current['Model']
        entry = dict(record, ReleaseId=release_id, Compatibility=record.get('Compatibility', 'initial'),
                     DeployedAt=stamp if record.get('ReleaseId') else '', Order=time.time_ns(),
                     Label=', '.join(f"{row['Service']}={row['Image']}"
                                                      for row in self.service_rows(model)),
                     ProjectMode=bool(self.request.get('ProjectServices')), BackupId=uuid.uuid4().hex,
                     BindState=current.get('BindState', {}), VolumeState=current.get('VolumeState', {}))
        entry['ManifestHash'] = self.archive_snapshot(entry['BackupId'], current, data, stamp)
        self.atomic_bytes(path, serialized(entry))

    @staticmethod
    def release_id(record):
        return record.get('ReleaseId') or digest(serialized(
            [record[key] for key in ('Directory', 'Project', 'FileHash', 'Identity', 'Checks', 'Images')]))[:32]

    def history_entries(self, identity=None):
        try:
            history = self.project_history()
        except FileNotFoundError:
            history = None
        entries = []
        for path in history.glob('*.json') if history else ():
            if not re.fullmatch('[a-f0-9]{32}', path.stem):
                continue
            try:
                entry = json.loads(self.file_bytes(path, MAX_RECOVERY_RECORD))
                require(entry['ReleaseId'] == path.stem and isinstance(entry['DeployedAt'], str) and
                        all(entry[key] for key in ('Label', 'Identity', 'Project', 'Directory', 'FileHash',
                                                   'Compatibility', 'Images', 'Checks', 'BackupId', 'ManifestHash')) and
                        all(key in entry for key in ('ProjectMode', 'BindState', 'VolumeState', 'Pins')),
                        'ReleaseMetadataUnavailable')
            except (Rejected, OSError, KeyError, TypeError, ValueError):
                entry = dict(ReleaseId=path.stem, Label=path.stem, DeployedAt='', Reason='ReleaseMetadataUnavailable')
            entries.append(entry)
        if identity:
            entries.extend(self.legacy_history(identity, {item['ReleaseId'] for item in entries}))
        return sorted(entries, key=lambda row: (row['DeployedAt'], row.get('Order', 0), row['ReleaseId']), reverse=True)

    def legacy_history(self, identity, retained):
        try:
            root = self.private_directory(Path(self.env['HOME']) / '.devops-cli-backups')
        except FileNotFoundError:
            return []
        entries = {}
        migration = 0
        for path in root.iterdir():
            if not re.fullmatch('[a-f0-9]{32}', path.name) or not (path / 'recovery.json').exists():
                continue
            try:
                evidence = self.legacy_recovery_evidence(path.name, identity)
                previous = evidence['Previous']
                model = previous['Model']
                stamp = (path / 'recovery.json').stat().st_mtime
                if evidence.get('Rollback', {}).get('Blocker') == 'OperatorSelectedManualRecovery':
                    migration = max(migration, stamp)
                record = previous.get('Release')
                release_id = self.release_id(record) if record else path.name
                if release_id in retained:
                    continue
                entry = dict(ReleaseId=release_id, DeployedAt='', Order=int(stamp * 1e9),
                             Label=', '.join(f"{row['Service']}={row['Image']}"
                                             for row in (model.get('Services') or [dict(model, Service=model.get('Service', self.service))])),
                             BackupId=path.name, Reason='ReleaseMetadataUnavailable')
                if (record and evidence.get('Rollback', {}).get('Status') == 'READY' and
                        record['Identity'] == identity and record['Project'] == self.project and
                        record['Directory'] == str(self.directory) and record['FileHash'] == model['FileHash']):
                    entry.update(record, ReleaseId=release_id, ProjectMode='Services' in model,
                                 BindState=previous.get('BindState', {}), VolumeState=previous.get('VolumeState', {}),
                                 Compatibility=record.get('Compatibility', 'initial'), Legacy=True)
                    entry.pop('Reason')
                existing = entries.get(release_id)
                if existing and existing.get('Legacy'):
                    if entry.get('Legacy'):
                        old_binds = {source: state['Hash'] for source, state in existing['BindState'].items()}
                        new_binds = {source: state['Hash'] for source, state in entry['BindState'].items()}
                        if old_binds != new_binds or existing['VolumeState'] != entry['VolumeState']:
                            existing['Reason'] = 'ReleaseMetadataUnavailable'
                    continue
                if existing and not entry.get('Legacy'):
                    continue
                entries[release_id] = entry
            except (OSError, ValueError, Rejected, KeyError, TypeError):
                continue
        for entry in entries.values():
            if not entry.get('Reason') and entry['Order'] <= migration * 1e9:
                entry['Reason'] = 'PersistentDataCompatibilityUnverified'
        return list(entries.values())

    def history_candidate(self, entry, current, identity):
        require(not entry.get('Reason'), entry.get('Reason'))
        require(entry['Identity'] == identity and entry['Project'] == self.project and
                entry['Directory'] == str(self.directory), 'TargetIdentityChanged')
        target = dict(Model=dict(FileHash=entry['FileHash']), Release=entry, BindState=entry['BindState'],
                      VolumeState=entry['VolumeState'])
        backup = type(self)(dict(self.request, BackupId=entry['BackupId']))
        folder, data = backup.verified_archive(target)
        backup.verify_archive_manifest(folder, data, entry.get('ManifestHash'))
        model = target['Model'] = self.config(data)
        rows = self.service_rows(model)
        current_rows = self.service_rows(current['Model'])
        names = {row['Service'] for row in rows}
        require(set(entry['Checks']) == set(entry['Images']) == names, 'ReleaseMetadataUnavailable')
        require(not any(not mount['ReadOnly'] for candidate in (model, current['Model'])
                        for row in self.service_rows(candidate) for mount in row.get('Mounts', [])) and
                entry['Compatibility'] == current.get('Compatibility',
                                                       current.get('Release', {}).get('Compatibility', 'initial')),
                'PersistentDataCompatibilityUnverified')
        require(names == {row['Service'] for row in current_rows} and
                model.get('Volumes', {}) == current['Model'].get('Volumes', {}) and
                set(entry['BindState']) == set(current.get('BindState', {})), 'RecoveryTopologyChanged')
        attachments = [{(row['Service'], mount['Source'], mount['Target']) for row in candidate
                        for mount in row.get('Mounts', []) if mount['Type'] == 'volume'}
                       for candidate in (rows, current_rows)]
        require(attachments[0] == attachments[1], 'RecoveryTopologyChanged')
        require(entry['VolumeState'] == current.get('VolumeState', {}), 'VolumeIdentityUnverified')
        runtime = {}
        for row in rows:
            name = row['Service']
            row['ImageId'] = entry['Images'][name]
            runtime[name] = dict(ImageId=row['ImageId'])
        target['Runtime'] = runtime if self.request.get('ProjectServices') else runtime[self.service]
        self.check_recovery_images(target, names)
        self.check_container_names(current, model)
        current_ports = {b['Port']: (row['Service'], b['HostIP']) for row in current_rows for b in row['Bindings']}
        for row in rows:
            for binding in row['Bindings']:
                port = binding['Port']
                if port in current_ports:
                    require(current_ports[port] == (row['Service'], binding['HostIP']), 'UpdateAddressChanged')
                if port not in current_ports or self.service_runtime(current, row['Service']).get('State'):
                    self.check_free_port(port)
        # Validate the full archived bind set, including files that still match the active release.
        if self.request.get('ProjectServices'):
            backup.verify_bind_backup(dict(BindPlan={source: dict(Action='Replace') for source in entry['BindState']}),
                                      target)
        incoming = dict(current['Model'], BindPlan={
            source: dict(state, Action='Replace') for source, state in current.get('BindState', {}).items()
            if any(state[key] != entry['BindState'][source][key] for key in ('Kind', 'Hash', 'Bytes', 'Entries'))})
        return target, data, incoming

    def historical_operation(self, identity):
        self.directory_checks()
        require(self.directory.exists(), 'PreviousComposeUnverified')
        with self.lock():
            entries = self.history_entries(identity)
            record = json.loads(self.file_bytes(self.release, MAX_RECOVERY_RECORD)) if self.release.exists() else {}
            marker = self.file_bytes(self.pending) if os.path.lexists(self.pending) else None
            pending = None
            completion_confirmed = False
            if marker is not None:
                try:
                    pending = self.pending_journal()
                    self.finished_operation(pending)
                    completion_confirmed = True
                except Rejected as failure:
                    if str(failure) not in ('OperationCompletionUnknown', 'RecoveryEvidenceUnavailable'):
                        raise
            require(self.active.exists(), 'PreviousComposeUnverified')
            data = self.file_bytes(self.active)
            history_record = next((entry for entry in entries if not entry.get('Reason')), {})
            checks = (pending['Inputs'].get('ProjectServices') or [dict(Service=pending['Inputs']['Service'])]
                      if pending else [dict(Service=name) for name in (record or history_record).get('Checks', {})])
            require(checks, 'ReleaseMetadataUnavailable')
            require(not record or record['Identity'] == identity, 'TargetIdentityChanged')
            active_id = self.release_id(record) if record else None
            active_entry = next((entry for entry in entries if entry['ReleaseId'] == active_id), {})
            project_mode = ('Services' in pending['Approved']['Model'] if pending else
                            (active_entry or history_record).get('ProjectMode', data.startswith(b'{')))
            request = dict(self.request, Service=checks[0]['Service'])
            if project_mode:
                request['ProjectServices'] = checks
            deploy = (ProjectDeployment if project_mode else Deployment)(request)
            deploy.locked = True
            def inspect_current():
                observed = deploy.snapshot(allow_pending=True, rollback=marker is not None, rollback_journal=pending)
                if not observed.get('Release') and record.get('Compatibility'):
                    observed.setdefault('Compatibility', record['Compatibility'])
                return observed

            current = inspect_current()
            require(current['Type'] == 'Update' and (marker is not None or current.get('Release')),
                    'RecoveryStateAmbiguous')
            if pending:
                active_id = current.get('ActiveReleaseId')
            elif not current.get('Release'):
                active_id = None
            current_label = ', '.join(f"{row['Service']}={row['Image']}" for row in deploy.service_rows(current['Model']))
            summary = dict(Current=current_label, CurrentReleaseId=active_id, Pending=marker is not None,
                           CanVerify=completion_confirmed,
                           PreviousCompletionUnconfirmed=marker is not None and not completion_confirmed)
            selected = request.get('ReleaseId')
            if not selected:
                releases = []
                for entry in entries:
                    release_id = entry['ReleaseId']
                    reason = 'ActiveRelease' if release_id == active_id and marker is None else None
                    if not reason:
                        try:
                            deploy.history_candidate(entry, current, identity)
                        except Rejected as failure:
                            if str(failure) in (*SUDO_ERRORS, 'DaemonConnectionFailed', 'TimedOut'):
                                raise
                            reason = str(failure)
                        except (OSError, ValueError, TypeError, KeyError):
                            reason = 'ReleaseMetadataUnavailable'
                    releases.append(dict(ReleaseId=release_id, Label=entry['Label'], DeployedAt=entry['DeployedAt'],
                                         BackupId=entry.get('BackupId'),
                                         Active=release_id == active_id, Available=not reason, Reason=reason))
                if active_id and not any(row['Active'] for row in releases):
                    stamp = (time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(self.active.stat().st_mtime))
                             if marker is not None else '')
                    releases.insert(0, dict(ReleaseId=active_id, Label=current_label, DeployedAt=stamp,
                                            Active=True, Available=False, Reason='VerificationPending' if completion_confirmed
                                            else 'ReleaseMetadataUnavailable'))
                releases.sort(key=lambda row: row['DeployedAt'], reverse=True)
                return dict(summary, Releases=releases)
            require(re.fullmatch('[a-f0-9]{32}', selected), 'ReleaseMetadataUnavailable')
            require(selected != active_id or marker is not None, 'ActiveRelease')
            entry = next((item for item in entries if item['ReleaseId'] == selected), None)
            require(entry, 'ReleaseMetadataUnavailable')
            target, archived, incoming = deploy.history_candidate(entry, current, identity)
            names = sorted(entry['Images'])
            runtime = deploy.pinned_config(archived, target['Model'], entry['Pins'])[1]
            rows = {row['Service']: row for row in deploy.service_rows(runtime)}
            containers = deploy.containers_by_service()
            review = digest(serialized([identity, self.project, str(self.directory), request['Token'], entry, current, pending,
                                        digest(marker) if marker is not None else None, completion_confirmed,
                                        deploy.recovery_runtime(containers)]))
            active_entry = next((item for item in entries if item['ReleaseId'] == active_id), {})
            result = dict(summary, Project=self.project, Directory=str(self.directory),
                          Review=review, Selected=entry['Label'], ReleaseId=selected, CurrentDeployedAt=active_entry.get('DeployedAt'),
                          DeployedAt=entry['DeployedAt'], SelectedBackupId=entry['BackupId'],
                          BackupId=request['Token'], Services=names, Images=entry['Images'],
                          CurrentImages={name: container['Image'] for name, container in containers.items()},
                          CurrentImageReferences={row['Service']: row['Image'] for row in deploy.service_rows(current['Model'])},
                          SelectedImageReferences={row['Service']: row['Image'] for row in deploy.service_rows(target['Model'])},
                          RestoreBinds=list(incoming['BindPlan']), PreserveVolumes=list(entry['VolumeState']))
            if request['Action'] != 'history_apply':
                return result
            require(review == request['Review'], 'PendingReviewChanged')
            stamp = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
            self.progress('Backing up current release')
            try:
                deploy.archive_snapshot(request['Token'], current, data, stamp)
            except OSError:
                raise Rejected('BackupCreationFailed') from None
            backup = type(deploy)(dict(request, BackupId=request['Token']))
            folder, captured = backup.verified_archive(current)
            backup.verify_archive_manifest(folder, captured)
            if project_mode:
                backup.verify_bind_backup(dict(BindPlan={source: dict(Action='Replace')
                                                         for source in current.get('BindState', {})}), current)
            self.progress('Backup verified')
            latest_marker = self.file_bytes(self.pending) if os.path.lexists(self.pending) else None
            require(inspect_current() == current and latest_marker == marker and self.identity() == identity and
                    deploy.recovery_runtime(deploy.containers_by_service()) == deploy.recovery_runtime(containers),
                    'RecoveryStateAmbiguous')
            deploy.check_recovery_images(target, names)
            deploy.stage.mkdir(mode=0o700)
            pins = entry['Images']
            expected = dict(target['Model'], BindPlan={source: dict(entry['BindState'][source], Action='Replace')
                                                       for source in incoming['BindPlan']})
            journal = dict(Token=request['Token'], Tracked=True, Selected=selected, Compatibility=entry['Compatibility'],
                           Approved=dict(Identity=identity, Previous=current, Model=expected), Pins=pins,
                           Inputs=dict(BackupId=request['Token'], Service=deploy.service,
                                       **({'ProjectServices': checks} if project_mode else {})))
            if marker and re.fullmatch(rb'[a-f0-9]{32}', marker):
                journal['SupersedesPending'] = marker.decode('ascii')
            journal_data = serialized(journal)
            require(len(journal_data) <= MAX_RECOVERY_RECORD, 'RecoveryEvidenceUnavailable')
            deploy.atomic_bytes(deploy.stage / 'pending.json', journal_data)
            deploy.atomic_bytes(deploy.stage / 'compose-operation', b'not-started')
            deploy.atomic_bytes(deploy.pending, request['Token'].encode('ascii'))
            deploy.request['BackupId'] = entry['BackupId']
            self.published = True
            result['Runtime'] = deploy.restore_release(target, incoming, identity, names, archived, rows, containers)
            deploy.request['BindInputs'] = incoming['BindPlan']
            try:
                deploy.cleanup()
            except (OSError, Rejected):
                result['StageCleanup'] = 'UNVERIFIED'
                result['StagingPath'] = str(deploy.stage)
            return result

    def recovery_storage(self, previous, model, containers, restored=False):
        if not self.request.get('ProjectServices'):
            return
        require(self.volume_state(previous['Model'], containers) == previous.get('VolumeState', {}),
                'VolumeIdentityUnverified')
        for source, old in previous.get('BindState', {}).items():
            actual = bind_tree(self.directory, source, self.uid)
            incoming = model.get('BindPlan', {}).get(source, {})
            require(all(old[key] == value for key, value in actual.items()) or
                    (not restored and all(incoming.get(key) == value for key, value in actual.items())),
                    'BindStateChanged')

    @staticmethod
    def recovery_runtime(containers):
        return {name: (item['Id'], item['Image'], item['Config']['Image'], item['Config']['Labels'],
                       item['State']['Status'], item['State']['StartedAt'],
                       sorted(item['Mounts'], key=lambda mount: mount['Destination']))
                for name, item in containers.items()}

    def recovery_inputs(self, approved, names):
        previous, model = approved['Previous'], approved['Model']
        require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
        require(self.file_bytes(self.pending) == self.request['Token'].encode('ascii'), 'StorageRecoveryRequired')
        require(digest(self.file_bytes(self.active)) == model['FileHash'], 'ActiveContentChanged')
        _, old_data = self.verified_archive(previous)
        record = previous['Release']
        old_rows = {row['Service']: row for row in self.service_rows(
                    self.pinned_config(old_data, previous['Model'], record['Pins'])[1])}
        incoming = {row['Service']: row for row in self.service_rows(model)}
        containers = self.containers_by_service()
        require(set(old_rows) - set(names) <= set(containers) <= set(old_rows), 'ProjectConflict')
        for name, container in containers.items():
            prior = self.service_runtime(previous, name)
            old = old_rows[name]
            if name not in names:
                require(Deployment.running(self, container, old, prior['ImageId']) == prior,
                        'UnchangedContainerReplaced')
                continue
            labels = container['Config']['Labels']
            expected = {'project': self.project, 'service': name, 'oneoff': 'False',
                        'project.working_dir': str(self.directory)}
            require(all(labels.get('com.docker.compose.' + key) == value for key, value in expected.items()) and
                    labels.get('com.docker.compose.project.config_files') in (str(self.active), '-'), 'ProjectConflict')
            observed = (container['Image'], container['Config']['Image'], labels.get('com.docker.compose.config-hash'))
            options = [(prior['ImageId'], old), (incoming[name]['ImageId'], incoming[name])]
            match = next((row for image, row in options if observed == (image, row['Image'], row['ServiceHash'])), None)
            require(match is not None, 'RecoveryStateAmbiguous')
            self.check_mounts(container, match)
        self.recovery_storage(previous, model, containers)
        self.check_recovery_images(previous, names)
        if self.request.get('ProjectServices'):
            self.verify_bind_backup(model, previous)
        return old_data, old_rows, containers

    def recover(self, approved, names):
        previous, model = approved['Previous'], approved['Model']
        old_data, old_rows, containers = self.recovery_inputs(approved, names)
        return self.restore_release(previous, model, approved['Identity'], names, old_data, old_rows, containers)

    def restore_release(self, previous, model, identity, names, old_data, old_rows, containers):
        record = previous['Release']
        if (self.stage / 'pending.json').exists():
            with (self.stage / 'recovery-attempt').open('xb'):
                pass
        pins = dict(record['Pins'], **{name: record['Images'][name] for name in names})
        pinned, runtime_model = self.pinned_config(old_data, previous['Model'], pins)
        if names and previous['Model'].get('Volumes'):
            document = json.loads(pinned)
            document['volumes'] = {key: dict(name=name, external=True)
                                   for key, name in previous['Model']['Volumes'].items()}
            # Recovery must fail if a verified volume disappears instead of creating a replacement.
            pinned = serialized(document)
        replacements = [source for source, entry in model.get('BindPlan', {}).items() if entry['Action'] == 'Replace']
        if replacements:
            recovery = self.stage / 'recovery-binds'
            recovery.mkdir(mode=0o700)
            backup = self.bind_backup_path()

            def copy(name, stream, _meta):
                path = recovery / name
                if stream is None:
                    path.mkdir(parents=True, exist_ok=True)
                    path.chmod(0o755)
                else:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    with path.open('xb') as destination:
                        shutil.copyfileobj(stream, destination)
                    path.chmod(0o644)

            for source in replacements:
                expected = previous['BindState'][source]
                for actual in (bind_tree(backup, source, self.uid, emit=copy), bind_tree(recovery, source, self.uid)):
                    require(all(expected[key] == value for key, value in actual.items()), 'BackupContentMismatch')
        current = self.containers_by_service()
        require(self.identity() == identity and
                self.recovery_runtime(containers) == self.recovery_runtime(current), 'RecoveryStateAmbiguous')
        self.recovery_storage(previous, model, current)
        if (self.stage / 'pending.json').exists():
            self.atomic_bytes(self.stage / 'compose-operation', b'not-started')
        self.recovery_started = True
        self.progress('Applying rollback')
        for index, source in enumerate(replacements):
            target = self.directory / source
            if (recovery / source).is_dir():
                target.rename(recovery / ('.displaced-' + str(index)))
            os.replace(recovery / source, target)
        self.atomic_bytes(self.active, old_data)
        if names:
            self.compose('-', 'up', '--detach', '--no-deps', '--force-recreate', '--no-build', '--pull', 'never',
                         *names, data=pinned, seconds=90, code='ComposeUpFailed')
        require(digest(self.file_bytes(self.active)) == previous['Model']['FileHash'], 'ActiveContentChanged')
        self.recovery_storage(previous, model, self.containers_by_service(), restored=True)
        runtime = self.verify_release(runtime_model, previous, record['Checks'], replaced=names)
        final = self.containers_by_service()
        self.recovery_storage(previous, model, final, restored=True)
        for name in names:
            targets = {mount['Target'] for mount in old_rows[name].get('Mounts', []) if mount['Type'] == 'volume'}
            protected = {mount['Target'] for mount in final[name]['HostConfig'].get('Mounts') or []
                         if mount['Type'] == 'volume' and mount.get('VolumeOptions', {}).get('NoCopy') is True}
            require(targets <= protected, 'VolumeAttachmentUnverified')
        require(self.identity() == identity and
                digest(self.file_bytes(self.active)) == previous['Model']['FileHash'], 'RecoveryStateAmbiguous')
        self.record_release(previous['Model'], identity, record['Checks'], record['Images'], pins,
                            record.get('ReleaseId'), record.get('Compatibility'))
        self.pending.unlink()
        return [dict(Service=name, **item) for name, item in runtime.items()]

    def transaction(self):
        approved = self.request['Approved']
        policy = approved['Rollback']
        previous, model = approved['Previous'], approved['Model']
        names = self.affected_services(previous, model) if previous['Type'] == 'Update' else []
        rollback = dict(Status='SKIPPED', Services=names, Reason=policy.get('Blocker'))
        failure_stage, checked, failure, failed_services = 'Apply', None, None, []
        uncertain = (*SUDO_ERRORS, 'ComposeUnconfirmed', 'StateUnverified', 'DaemonConnectionFailed',
                     'OperatorCancelled', 'TimedOut')
        with self.lock():
            try:
                self.apply()
                failure_stage = 'Verify'
                checked = self.verify()
                if self.request.get('ProjectServices'):
                    failed_services = [row['Service'] for row in checked['Services'] if row['Status'] != 'PASS']
                    if failed_services:
                        failure = next(row['Reason'] for row in checked['Services'] if row['Status'] != 'PASS')
                else:
                    for name, code in (('Health', 'HttpHealthFailed'), ('Version', 'HttpVersionFailed')):
                        if checked.get(name) and checked[name]['Status'] != 'PASS':
                            failure, failure_stage, failed_services = code, name, [self.service]
                            break
                if not failure:
                    self.save_verified(approved, checked)
                    self.pending.unlink()
            except (Rejected, OSError, ValueError, KeyError, TypeError, KeyboardInterrupt) as error:
                failure = str(error) if isinstance(error, Rejected) else (
                    'OperatorCancelled' if isinstance(error, KeyboardInterrupt) else 'StateUnverified')
                failed_services = error.changed if isinstance(error, Rejected) else []
                if not failed_services and not self.request.get('ProjectServices'):
                    failed_services = [self.service]
            if not failure:
                return dict(Verification=checked, Rollback=rollback, ComposePublished=self.compose_published,
                            ReleaseId=self.request['Token'])
            result = dict(Verification=checked, Failure=failure, FailureStage=failure_stage,
                          FailureServices=failed_services or names, Rollback=rollback,
                          ComposePublished=self.compose_published)
            if not self.published:
                if self.pending.exists() and self.file_bytes(self.pending) == self.request['Token'].encode('ascii'):
                    if previous.get('Pending'):
                        self.atomic_bytes(self.pending, previous['Pending'].encode('ascii'))
                    else:
                        self.pending.unlink()
                return result
            if previous['Type'] == 'Update':
                rollback['Status'] = 'MANUAL REQUIRED'
                if failure in uncertain:
                    rollback['Reason'] = 'RecoveryStateAmbiguous'
                elif policy['Status'] == 'READY':
                    self.recovery_started = False
                    try:
                        self.progress('Preparing automatic rollback')
                        rollback.update(Status='VERIFIED', Reason=None, Runtime=self.recover(approved, names))
                    except (Rejected, OSError, ValueError, KeyError, TypeError, KeyboardInterrupt) as error:
                        rollback.update(Status='FAILED' if self.recovery_started else 'MANUAL REQUIRED',
                                        Reason=str(error) if isinstance(error, Rejected) else 'RecoveryStateAmbiguous')
            if rollback['Status'] != 'VERIFIED':
                try:
                    result['Observation'] = self.observe()
                except (Rejected, OSError, ValueError, KeyError, TypeError):
                    result['Observation'] = {'State': 'Unverified'}
            return result

    def save_verified(self, approved, checked):
        model = approved['Model']
        images = {row['Service']: row['ImageId'] for row in self.service_rows(model)}
        checks = self.current_checks(model)
        for row in checked.get('Services', [dict(checked, Service=self.service)]):
            if row['DockerHealth'] == 'healthy':
                checks[row['Service']]['DockerHealthRequired'] = True
        current = dict(Model=model)
        if self.request.get('ProjectServices'):
            current.update(self.verify_storage(model, approved['Previous'], self.container()))
        self.publish_verified(current, approved['Identity'], checks, images, self.retained_pins, self.compatibility(approved))

    def legacy_recovery_evidence(self, backup_id, identity):
        backup = ProjectDeployment.bind_backup_path(self, backup_id).parent
        evidence = json.loads(self.file_bytes(backup / 'recovery.json', MAX_RECOVERY_RECORD))
        require(evidence['Directory'] == str(self.directory) and evidence['Project'] == self.project and
                evidence['BackupId'] == backup_id and evidence['Identity'] == identity,
                'RecoveryEvidenceUnavailable')
        return evidence

    def legacy_backup_matches(self, identity, checksum):
        root = Path(self.env['HOME']) / '.devops-cli-backups'
        if not os.path.lexists(root):
            return []
        meta = root.lstat()
        require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o077,
                'RecoveryEvidenceUnavailable')
        matches = []
        for path in root.iterdir():
            if not re.fullmatch('[a-f0-9]{32}', path.name):
                continue
            try:
                evidence = self.legacy_recovery_evidence(path.name, identity)
                previous = evidence['Previous']
                if previous.get('Release') and previous['Model']['FileHash'] == checksum:
                    matches.append(evidence)
                    if len(matches) == 2:
                        break
            except (OSError, ValueError, Rejected, KeyError, TypeError):
                continue
        return matches

    def pending_operation(self):
        identity = self.inspect_access()
        self.directory_checks()
        if not self.directory.exists():
            return dict(Disposition='NONE')
        with self.lock():
            if not os.path.lexists(self.pending):
                return dict(Disposition='NONE')
            marker = self.file_bytes(self.pending)
            require(re.fullmatch(rb'[a-f0-9]{32}', marker), 'RecoveryEvidenceUnavailable')
            request = dict(self.request, Token=marker.decode('ascii'), Recovery=True)
            stage = self.directory / ('.devops-quick-' + request['Token'])
            evidence, approved, previous = {}, None, None
            if os.path.lexists(stage):
                meta = stage.lstat()
                require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                        stat.S_IMODE(meta.st_mode) == 0o700, 'RecoveryEvidenceUnavailable')
                if os.path.lexists(stage / 'pending.json'):
                    evidence = json.loads(self.file_bytes(stage / 'pending.json', MAX_RECOVERY_RECORD))
                    require(evidence['Token'] == request['Token'], 'RecoveryEvidenceUnavailable')
                    request.update(evidence['Inputs'])
                    approved = evidence['Approved']
                    previous = approved['Previous']
                    require(approved['Identity'] == identity, 'TargetIdentityChanged')
                    if evidence.get('Tracked'):
                        self.finished_operation()
                    if evidence.get('Selected'):
                        return self.verify_interrupted_rollback(identity, evidence)
            data = self.file_bytes(self.active) if os.path.lexists(self.active) else b''
            checksum = digest(data) if data else None
            checks, matches = {}, []
            if not approved:
                if request.get('BackupId'):
                    try:
                        evidence = self.legacy_recovery_evidence(request['BackupId'], identity)
                    except (OSError, ValueError, Rejected, KeyError, TypeError):
                        raise Rejected('RecoveryEvidenceUnavailable') from None
                elif checksum:
                    matches = self.legacy_backup_matches(identity, checksum)
                    if len(matches) == 1:
                        evidence = matches[0]
                        request['BackupId'] = evidence['BackupId']
                previous = evidence.get('Previous')
                # A legacy marker cannot prove which incoming release was approved.
                checks = (previous or {}).get('Release', {}).get('Checks', {})
                if not previous and os.path.lexists(self.release):
                    checks = json.loads(self.file_bytes(self.release))['Checks']
                request['ProjectServices'] = [dict(Service=name) for name in checks]
                request['Service'] = next(iter(checks), self.service)
                if previous and 'Services' not in previous['Model']:
                    request.pop('ProjectServices', None)
            deploy = (ProjectDeployment if request.get('ProjectServices') else Deployment)(request)
            deploy.locked = True
            # Project inspection includes stopped containers and exposes only identity and status.
            containers = ProjectDeployment.container(deploy) or {}
            details = [dict(Service=name, Container=item['Id'], ImageId=item['Image'], State=item['State']['Status'])
                       for name, item in sorted(containers.items())]
            result = dict(Disposition='MANUAL REQUIRED', Reason='RecoveryEvidenceUnavailable',
                          BackupId=request.get('BackupId'), ComposeSHA256=checksum, Services=details)
            if len(matches) > 1:
                result.update(Reason='PendingBackupAmbiguous', CandidateBackupIds=[item['BackupId'] for item in matches])
            save = None
            if approved and checksum == approved['Model']['FileHash']:
                try:
                    if previous['Type'] == 'Update':
                        folder, archived = deploy.verified_archive(previous)
                        deploy.verify_archive_manifest(folder, archived)
                        if request.get('ProjectServices'):
                            deploy.verify_bind_backup(approved['Model'], previous)
                    deploy.request['Approved'] = approved
                    deploy.retained_pins = evidence['Pins']
                    deploy.runtime_model = deploy.pinned_config(data, approved['Model'], deploy.retained_pins)[1]
                    checked = deploy.verify()
                    for row in checked.get('Services', []):
                        require(row['Status'] == 'PASS', row['Reason'] if row['Status'] != 'PASS' else 'StateUnverified')
                    for probe_name in ('Health', 'Version'):
                        require(not checked.get(probe_name) or checked[probe_name]['Status'] == 'PASS',
                                'Http' + probe_name + 'Failed')
                    save = lambda: deploy.save_verified(approved, checked)
                    result.update(Disposition='UNLOCK', Reason=None, Release='Approved update')
                except Rejected as failure:
                    result['Reason'] = str(failure)
            if result['Disposition'] != 'UNLOCK' and data and (previous and previous.get('Model') or checks) and len(matches) < 2:
                try:
                    if previous:
                        require(checksum == previous['Model']['FileHash'], 'ActiveContentChanged')
                        _, archived = deploy.verified_archive(previous)
                        require(archived == data, 'BackupContentMismatch')
                        old = previous
                        record = old.get('Release')
                        require(not any(not mount['ReadOnly'] for row in deploy.service_rows(old['Model'])
                                        for mount in row.get('Mounts', [])) and
                                (approved or evidence).get('Rollback', {}).get('Blocker') != 'OperatorSelectedManualRecovery',
                                'PersistentDataCompatibilityUnverified')
                    else:
                        old = deploy.snapshot(allow_pending=True)
                        require(not old.get('BindState') and not old.get('VolumeState'), 'RecoveryEvidenceUnavailable')
                        record = old.get('Release')
                    require(record and record['Identity'] == identity and record['FileHash'] == checksum and
                            record['Project'] == self.project and record['Directory'] == str(self.directory),
                            'PreviousChecksUnavailable')
                    pins = record['Pins']
                    if approved and os.path.lexists(stage / 'recovery-attempt'):
                        pins = dict(pins, **{name: record['Images'][name] for name in
                                             deploy.affected_services(old, approved['Model'])})
                    live_model = deploy.pinned_config(data, old['Model'], pins)[1]
                    names = list(record['Checks'])
                    for name in names:
                        require(deploy.service_runtime(old, name)['ImageId'] == record['Images'][name], 'RunningImageMismatch')
                    deploy.recovery_storage(old, {}, containers, restored=True)
                    deploy.verify_release(live_model, old, record['Checks'], replaced=names)
                    deploy.recovery_storage(old, {}, deploy.containers_by_service(), restored=True)
                    save = lambda: deploy.record_release(old['Model'], identity, record['Checks'], record['Images'], pins,
                                                         record.get('ReleaseId'), record.get('Compatibility'))
                    result.update(Disposition='UNLOCK', Reason=None, Release='Recorded release')
                except Rejected as failure:
                    if not approved or checksum == previous.get('Model', {}).get('FileHash'):
                        result['Reason'] = str(failure)
            names = []
            attempted = os.path.lexists(stage / 'recovery-attempt')
            if result['Disposition'] != 'UNLOCK' and attempted:
                result['Reason'] = 'RecoveryAlreadyAttempted'
            elif (result['Disposition'] != 'UNLOCK' and approved and previous['Type'] == 'Update' and
                  approved['Rollback']['Status'] == 'READY'):
                try:
                    names = deploy.affected_services(previous, approved['Model'])
                    deploy.recovery_inputs(approved, names)
                    result.update(Disposition='RESTORE', Reason=None, AffectedServices=names,
                                  RestoreImages={name: deploy.service_runtime(previous, name)['ImageId'] for name in names},
                                  RestoreBinds=[source for source, entry in approved['Model'].get('BindPlan', {}).items()
                                                if entry['Action'] == 'Replace'])
                except Rejected as failure:
                    result['Reason'] = str(failure)
            if result['Disposition'] in ('UNLOCK', 'RESTORE'):
                if not evidence.get('Tracked'):
                    result.update(Disposition='MANUAL REQUIRED', Reason='OperationCompletionUnknown')
                else:
                    live = ProjectDeployment.container(deploy) or {}
                    require(self.recovery_runtime(containers) == self.recovery_runtime(live) and self.identity() == identity and
                            self.file_bytes(self.active) == data and self.file_bytes(self.pending) == marker, 'RecoveryStateAmbiguous')
                    result['Review'] = digest(serialized([request['Token'], identity, evidence, result, self.recovery_runtime(live)]))
            if self.request['Action'] == 'pending_apply':
                self.finished_operation()
                require(result.get('Review') and result['Review'] == self.request['Review'], 'PendingReviewChanged')
                self.published = True
                if result['Disposition'] == 'RESTORE':
                    result['Runtime'] = deploy.recover(approved, names)
                else:
                    self.progress('Recording the verified running release')
                    save()
                    self.pending.unlink()
                result['Disposition'] = 'VERIFIED'
                if approved:
                    deploy.request['BindInputs'] = approved['Model'].get('BindPlan')
                    try:
                        deploy.cleanup()
                    except (OSError, Rejected):
                        result['StageCleanup'] = 'UNVERIFIED'
                        result['StagingPath'] = str(deploy.stage)
            return result

    def verify_interrupted_rollback(self, identity, evidence):
        request = dict(self.request, **evidence['Inputs'])
        deploy = (ProjectDeployment if request.get('ProjectServices') else Deployment)(request)
        deploy.locked = True
        current = deploy.snapshot()
        active_id = current.get('ActiveReleaseId')
        entry = next((item for item in self.history_entries(identity) if item['ReleaseId'] == active_id), None)
        if not entry and active_id != evidence['Selected']:
            entry = evidence['Approved']['Previous'].get('Release')
        require(entry and not entry.get('Reason') and entry['Identity'] == identity and
                entry['FileHash'] == current['Model']['FileHash'] and
                entry['Images'] == {name: deploy.service_runtime(current, name)['ImageId'] for name in entry['Checks']},
                'ReleaseMetadataUnavailable')
        data = self.file_bytes(self.active)
        pins = current['Pins']
        runtime = deploy.pinned_config(data, current['Model'], pins)[1]
        services = deploy.verify_release(runtime, current, entry['Checks'])
        require(deploy.snapshot() == current, 'RecoveryStateAmbiguous')
        review = digest(serialized([self.request['Token'], evidence, current]))
        if self.request['Action'] == 'pending_apply':
            require(self.request['Review'] == review, 'PendingReviewChanged')
            self.published = True
            self.progress('Recording the verified running release')
            deploy.record_release(current['Model'], identity, entry['Checks'], entry['Images'], pins,
                                  entry.get('ReleaseId'), entry.get('Compatibility'))
            self.pending.unlink()
        return dict(Disposition='VERIFIED' if self.published else 'UNLOCK', Review=review,
                    Release=entry.get('Label', active_id),
                    Services=[dict(Service=name, **row) for name, row in services.items()])

    def check_free_port(self, port):
        ss = shutil.which('ss', path=self.env.get('PATH'))
        require(ss is not None, 'PortUnverified')
        observed = subprocess.run([ss, '-H', '-ltn', f'( sport = :{port} )'],
                                  capture_output=True, timeout=5, env=self.env)
        require(observed.returncode == 0, 'PortUnverified')
        require(not observed.stdout.strip(), 'PortConflict')
        running = self.docker('container', 'ls', '-q', '--no-trunc').decode('ascii').split()
        for offset in range(0, len(running), 100):
            ids = running[offset:offset + 100]
            require(all(re.fullmatch(r'[0-9a-f]{64}', cid) for cid in ids), 'PortUnverified')
            bindings = self.docker('container', 'inspect', '--format', '{{json .NetworkSettings.Ports}}', *ids)
            for line in bindings.splitlines():
                ports = json.loads(line) or {}
                require(not any(item['HostPort'] == str(port) for key, entries in ports.items()
                                if key.endswith('/tcp') for item in (entries or [])), 'PortConflict')

    def verify(self):
        approved = self.request['Approved']
        with self.lock():
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            model = approved['Model']
            require(digest(self.file_bytes(self.active)) == model['FileHash'], 'ActiveContentChanged')
            container = self.container()
            runtime_model = self.runtime_model or model
            runtime = self.running(container, runtime_model, model['ImageId'])
            self.progress(f'Checking {self.service} health')
            docker_health = self.docker_health(container, self.container)
            health = probe(self.request['HealthPath'], model['Port'])
            version = None
            if health['Status'] == 'PASS' and self.request.get('VersionPath'):
                version = probe(self.request['VersionPath'], model['Port'], self.request['VersionHash'])
            final = self.container()
            require(self.running(final, runtime_model, model['ImageId']) == runtime, 'ServiceChangedDuringVerification')
            require(final['State'].get('Health', {}).get('Status', 'healthy') == 'healthy', 'DockerHealthFailed')
            return dict(Runtime=runtime, DockerHealth=docker_health, Health=health, Version=version)

    def docker_health(self, container, refresh):
        health = container['State'].get('Health')
        if health is None:
            return 'Not configured'
        cid = container['Id']
        for _ in range(10):
            if health.get('Status') != 'starting':
                break
            time.sleep(1)
            container = refresh()
            require(container and container['Id'] == cid, 'ServiceChangedDuringVerification')
            health = container['State'].get('Health', {})
        require(health.get('Status') == 'healthy', 'DockerHealthFailed')
        return 'healthy'

    def observe(self):
        approved = self.request['Approved']
        self.directory_checks()
        if not self.directory.exists():
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            return dict(ActiveFile='Absent', Container='Unverified')
        with self.lock():
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            active = 'Absent'
            if os.path.lexists(self.active):
                checksum = digest(self.file_bytes(self.active))
                if checksum == approved['Model']['FileHash']:
                    active = 'Approved'
                elif checksum == approved['Previous'].get('Model', {}).get('FileHash'):
                    active = 'Previous'
                else:
                    active = 'Other'
            container = self.container()
            if self.request.get('ProjectServices'):
                results = []
                for row in approved['Model']['Services']:
                    name = row['Service']
                    current = (container or {}).get(name)
                    result = dict(Service=name, Image=row['Image'], Container=current and current['Id'],
                                  ImageId=current and current['Image'])
                    try:
                        Deployment.running(self, current, row, row['ImageId'])
                        result['State'] = 'Intended image and configuration running'
                    except Rejected as failure:
                        result['State'] = str(failure)
                    results.append(result)
                result = dict(ActiveFile=active, Services=results)
                if self.request.get('Recovery') or approved['Model'].get('BindPlan') or approved['Model'].get('Volumes'):
                    result['StoragePending'] = os.path.lexists(self.pending)
                if approved['Model'].get('BindPlan') or approved['Model'].get('Volumes'):
                    result['Binds'] = {}
                    for source, entry in approved['Model'].get('BindPlan', {}).items():
                        try:
                            actual = bind_tree(self.directory, source, self.uid)
                            old = approved['Previous'].get('BindState', {}).get(source, {})
                            state = ('Approved bytes' if actual['Hash'] == entry['Hash'] else
                                     'Previous bytes' if actual['Hash'] == old.get('Hash') else 'Other bytes')
                        except FileNotFoundError:
                            state = 'Absent'
                        except (OSError, Rejected):
                            state = 'Unverified'
                        result['Binds'][source] = state
                    result['Volumes'] = 'Unconfirmed; inspect volume identity and service attachments'
                return result
            state, actual = ('Absent', None) if container is None else ('Unverified', None)
            if container is not None:
                for candidate in (approved['Model'], approved['Previous'].get('Model')):
                    if candidate is None:
                        continue
                    try:
                        actual = self.running(container, candidate)['ImageId']
                        state = 'Running'
                        break
                    except Rejected as failure:
                        if str(failure) in SUDO_ERRORS:
                            raise
            return dict(ActiveFile=active, Container=state, ObservedImageId=actual,
                        StoragePending=os.path.lexists(self.pending))

    def cleanup(self):
        with self.lock():
            require(not os.path.lexists(self.pending) or
                    self.file_bytes(self.pending) != self.request['Token'].encode('ascii'), 'StorageRecoveryRequired')
            if os.path.lexists(self.stage):
                meta = self.stage.lstat()
                require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                        stat.S_IMODE(meta.st_mode) == 0o700, 'StageCleanupUnverified')
                if self.request.get('BindInputs'):
                    allowed = re.compile(r'compose\.yaml|binds\.tar|binds|displaced-[0-9]+|recovery-binds|pending\.json|recovery-attempt|compose-operation')
                    require(all(allowed.fullmatch(p.name) for p in self.stage.iterdir()) and
                            not any(path == self.stage or self.stage in path.parents for path in mountpoints()),
                            'StageCleanupUnverified')
                    shutil.rmtree(self.stage)
                else:
                    for path in (self.staged, self.stage / 'pending.json', self.stage / 'recovery-attempt',
                                 self.stage / 'compose-operation'):
                        path.unlink(missing_ok=True)
                    self.stage.rmdir()
        return {}


class ProjectDeployment(Deployment):
    def config(self, data, image=None, volume_nocopy=()):
        validate_source(data, project=True)
        effective = json.loads(self.compose('-', 'config', '--no-path-resolution', '--format', 'json',
                                            data=data, code='InvalidCompose'))
        volumes, mounts = storage_model(effective, self.project)
        requested = {row['Service']: row for row in self.request['ProjectServices']}
        services = effective['services']
        if volume_nocopy:
            require(all(item.get('volume', {}).get('nocopy') is True for settings in services.values()
                        for item in settings.get('volumes', []) if item['type'] == 'volume' and item['source'] in volume_nocopy),
                    'EffectivePlanChanged')
        if image:
            require(set(services) == set(requested), 'EffectivePlanChanged')
        hashes = {}
        for line in self.compose('-', 'config', '--hash', '*', data=data, code='ConfigHashUnverified').decode().splitlines():
            name, checksum = line.split()
            require(re.fullmatch('[0-9a-f]{64}', checksum) and name not in hashes, 'ConfigHashUnverified')
            hashes[name] = checksum
        require(set(hashes) == set(services), 'ConfigHashUnverified')
        rows, bindings = [], []
        for name, settings in sorted(services.items()):
            spec = requested[name] if image else {}
            row = validate_model(effective, self.project, name, spec.get('Image'), spec.get('ProbePort'), True)
            if spec.get('DockerHealthOnly'):
                require(has_healthcheck(settings) and not spec.get('VersionPath'), 'DockerHealthRequired')
            row.pop('ModelHash')
            for dep, options in settings.get('depends_on', {}).items():
                require(dep in services and set(options) <= {'condition', 'required', 'restart'} and
                        options.get('condition') in ('service_started', 'service_healthy') and
                        options.get('required') is True and not options.get('restart'), 'UnsupportedComposeModel')
            row.update(Service=name, ServiceHash=hashes[name],
                       Dependencies=settings.get('depends_on', {}), ConfigDigest=digest(serialized(settings)))
            if mounts[name]:
                row['Mounts'] = mounts[name]
            rows.append(row)
            bindings.extend(row['Bindings'])
        require(len({b['Port'] for b in bindings}) == len(bindings), 'PortConflict')
        primary = next((r for r in rows if r['Service'] == self.service), rows[0])
        model = dict(Services=rows, Bindings=bindings, Image=primary['Image'], FileHash=digest(data),
                     ModelHash=digest(serialized(effective)))
        if volumes:
            model['Volumes'] = volumes
        return model

    def volume_state(self, model, containers, labelled=None):
        volumes = model.get('Volumes', {})
        if labelled is None:
            labelled = self.docker('volume', 'ls', '-q', '--filter',
                                   'label=com.docker.compose.project=' + self.project).decode().splitlines()
        require(not set(labelled) - set(volumes.values()), 'UnexpectedVolume')
        state = {}
        for key, name in volumes.items():
            try:
                require(name in labelled, 'VolumeIdentityUnverified')
                records = json.loads(self.docker('volume', 'inspect', '--', name, code='VolumeIdentityUnverified'))
                require(len(records) == 1, 'VolumeIdentityUnverified')
                item = records[0]
                labels = item.get('Labels') or {}
                require(item.get('Name') == name and item.get('Driver') == 'local' and item.get('Scope') == 'local' and
                        not item.get('Options') and labels.get('com.docker.compose.project') == self.project and
                        labels.get('com.docker.compose.volume') == key and item.get('CreatedAt') and
                        item.get('Mountpoint', '').startswith('/'), 'VolumeIdentityUnverified')
                expected = {containers[row['Service']]['Id'] for row in model['Services'] if row['Service'] in containers
                            and any(mount['Type'] == 'volume' and mount['Source'] == name for mount in row.get('Mounts', []))}
                consumers = self.docker('container', 'ls', '-aq', '--no-trunc', '--filter', 'volume=' + name)
                require(expected and set(consumers.decode().splitlines()) == expected, 'VolumeAttachmentUnverified')
                state[name] = {field: item[field] for field in ('Name', 'Driver', 'Scope', 'CreatedAt', 'Mountpoint')}
            except Rejected as failure:
                raise Rejected(str(failure), [name]) from None
        return state

    def storage_snapshot(self, model, containers, labelled):
        volumes = self.volume_state(model, containers, labelled)
        binds = {}
        for row in model['Services']:
            for mount in row.get('Mounts', []):
                source = mount['Source']
                if mount['Type'] == 'bind' and source not in binds:
                    try:
                        binds[source] = bind_tree(self.directory, source, self.uid, stamps=True)
                    except (Rejected, OSError) as failure:
                        code = str(failure) if isinstance(failure, Rejected) else 'BindSourceUnavailable'
                        raise Rejected(code, [row['Service'], source, mount['Target']]) from None
        return dict(BindState=binds, VolumeState=volumes)

    def bind_destination(self, source):
        path = self.directory / bind_path(source)
        parents = []
        mounted = mountpoints()
        for part in reversed(path.parents):
            if self.directory not in part.parents:
                continue
            if os.path.lexists(part):
                meta = part.lstat()
                require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022 and
                        part not in mounted, 'UnsafeBindPath')
                parents.append([meta.st_dev, meta.st_ino, meta.st_mode])
            else:
                parents.append(None)
        return path, digest(serialized(parents))

    def plan_storage(self, previous, model):
        volumes = model.get('Volumes', {})
        old = previous.get('Model', {})
        def attachments(candidate):
            return {row['Service']: [mount for mount in row.get('Mounts', []) if mount['Type'] == 'volume']
                    for row in candidate.get('Services', []) if any(m['Type'] == 'volume' for m in row.get('Mounts', []))}

        prior_volumes = old.get('Volumes', {})
        if previous['Type'] == 'Update':
            require(all(volumes.get(key) == name for key, name in prior_volumes.items()), 'VolumeTopologyChanged')
            old_mounts, new_mounts = attachments(old), attachments(model)
            old_services = {row['Service'] for row in old.get('Services', [])}
            require(all(new_mounts.get(service) == old_mounts.get(service) for service in old_services) and
                    all(mount['Source'] not in prior_volumes.values() for service in set(new_mounts) - old_services
                        for mount in new_mounts[service]), 'VolumeTopologyChanged')
        added = set(volumes.values()) - set(prior_volumes.values())
        if added:
            existing = set(self.docker('volume', 'ls', '-q').decode().splitlines()) & added
            if existing:
                raise Rejected('UnexpectedVolume', sorted(existing))

        sources = {mount['Source'] for row in model['Services'] for mount in row.get('Mounts', []) if mount['Type'] == 'bind'}
        inputs = self.request.get('BindInputs', {})
        require(sources == set(inputs), 'EffectivePlanChanged')
        if not inputs:
            return
        require(not any(part.lower().startswith('.devops-') for part in self.directory.parts), 'UnsafeBindPath')
        require(sum(item['Bytes'] for item in inputs.values()) <= MAX_BIND_BYTES and
                sum(item['Entries'] for item in inputs.values()) <= MAX_BIND_ENTRIES, 'BindInputsTooLarge')
        plan = {}
        old_binds = previous.get('BindState', {})
        for source in sorted(sources):
            entry = inputs[source]
            require(set(entry) == {'Kind', 'Hash', 'Bytes', 'Entries'} and entry['Kind'] in ('File', 'Directory') and
                    re.fullmatch(r'[0-9a-f]{64}', entry['Hash']) and 0 <= entry['Bytes'] <= MAX_BIND_BYTES and
                    1 <= entry['Entries'] <= MAX_BIND_ENTRIES, 'EffectivePlanChanged')
            try:
                path, parents = self.bind_destination(source)
                for prior_source in old_binds:
                    prior, new = prior_source.lower(), source.lower()
                    require(prior_source == source or (prior != new and not prior.startswith(new + '/') and
                            not new.startswith(prior + '/')), 'ConflictingBindPaths')
                prior = old_binds.get(source)
                require(os.path.lexists(path) == bool(prior), 'BindDestinationConflict')
                require(not prior or prior['Kind'] == entry['Kind'], 'BindSourceTypeChanged')
                action = 'Create' if not prior else 'Reuse' if prior['Hash'] == entry['Hash'] else 'Replace'
                plan[source] = dict(**entry, Action=action, Parents=parents)
            except Rejected as failure:
                raise Rejected(str(failure), [source]) from None
        model['BindPlan'] = plan

    def bind_backup_path(self, backup_id=None):
        backup_id = backup_id if backup_id is not None else self.request['BackupId']
        require(re.fullmatch('[a-f0-9]{32}', backup_id), 'BackupContentMismatch')
        home = Path(self.env['HOME'])
        backup = home / '.devops-cli-backups' / backup_id
        for path in (home, backup.parent, backup):
            meta = path.lstat()
            require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                    not meta.st_mode & (0o022 if path == home else 0o077), 'BackupContentMismatch')
        return backup / 'binds'

    def backup_binds(self):
        approved = self.request['Approved']
        replacements = [path for path, entry in approved['Model']['BindPlan'].items() if entry['Action'] == 'Replace']
        require(replacements, 'BackupContentMismatch')
        with self.lock():
            self.check_previous()
            root = self.bind_backup_path()
            root.mkdir(mode=0o700)

            def capture(name, stream, _meta):
                path = root / name
                if stream is None:
                    path.mkdir(parents=True, exist_ok=True)
                else:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    with path.open('xb') as destination:
                        shutil.copyfileobj(stream, destination)

            for source in replacements:
                scan = bind_tree(self.directory, source, self.uid, emit=capture, stamps=True)
                require(scan == approved['Previous']['BindState'][source], 'BindStateChanged')
        return {}

    def verify_bind_backup(self, model, previous):
        for source, entry in model.get('BindPlan', {}).items():
            if entry['Action'] == 'Replace':
                try:
                    root = self.bind_backup_path()
                    meta = root.lstat()
                    require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o077,
                            'BackupContentMismatch')
                    archived = bind_tree(root, source, self.uid)
                    expected = previous['BindState'][source]
                    require(all(expected[key] == value for key, value in archived.items()), 'BackupContentMismatch')
                except (OSError, Rejected):
                    raise Rejected('BackupContentMismatch', [source]) from None

    def prepare_storage(self, model, previous):
        plan = model.get('BindPlan', {})
        if not plan:
            return []
        self.verify_bind_backup(model, previous)
        unpacked = self.stage / 'binds'
        unpacked.mkdir(mode=0o700)
        total = count = 0
        try:
            fd = os.open(self.stage / 'binds.tar', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, 'rb') as stream:
                meta = os.fstat(stream.fileno())
                require(stat.S_ISREG(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022 and
                        meta.st_size <= MAX_BIND_BYTES + MAX_BIND_ENTRIES * 4096, 'StagedBindMismatch')
                with tarfile.open(fileobj=stream, mode='r:') as archive:
                    seen = set()
                    for member in archive:
                        name = bind_path(member.name)
                        count += 1
                        total += member.size
                        require(member.name == name and name not in seen and count <= MAX_BIND_ENTRIES and
                                0 <= member.size and total <= MAX_BIND_BYTES and
                                any(name == source or name.startswith(source + '/') for source in plan), 'StagedBindMismatch')
                        seen.add(name)
                        path = unpacked / name
                        if member.type == tarfile.DIRTYPE:
                            require(member.size == 0, 'StagedBindMismatch')
                            path.mkdir(parents=True, exist_ok=True)
                            path.chmod(0o755)
                        else:
                            require(member.type == tarfile.REGTYPE and not member.sparse, 'StagedBindMismatch')
                            path.parent.mkdir(parents=True, exist_ok=True)
                            with archive.extractfile(member) as data, path.open('xb') as target:
                                shutil.copyfileobj(data, target)
                            path.chmod(0o644)
            for source, entry in plan.items():
                require(all(entry[key] == value for key, value in bind_tree(unpacked, source, self.uid).items()),
                        'StagedBindMismatch')
            require(count == sum(entry['Entries'] for entry in plan.values()), 'StagedBindMismatch')
        except (OSError, tarfile.TarError, Rejected):
            raise Rejected('StagedBindMismatch') from None
        return [(unpacked / source, self.directory / source, entry['Action'])
                for source, entry in plan.items() if entry['Action'] != 'Reuse']

    def promote_binds(self, replacements):
        for index, (staged, active, action) in enumerate(replacements):
            active.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if action == 'Replace' and staged.is_dir():
                active.rename(self.stage / ('displaced-' + str(index)))
            elif action == 'Create':
                require(not os.path.lexists(active), 'BindDestinationConflict')
            os.replace(staged, active)

    def recreate_for_binds(self, previous, model):
        prior = {row['Service']: row for row in previous.get('Model', {}).get('Services', [])}
        return [row['Service'] for row in model['Services'] if row['Service'] in prior and
                row['ServiceHash'] == prior[row['Service']]['ServiceHash'] and
                row['ImageId'] == previous['Runtime'][row['Service']]['ImageId'] and
                self.bind_content_changed(row, model)]

    @staticmethod
    def bind_content_changed(row, model):
        return any(mount['Type'] == 'bind' and model.get('BindPlan', {}).get(mount['Source'], {}).get('Action') == 'Replace'
                   for mount in row.get('Mounts', []))

    def container(self):
        ids = self.docker('container', 'ls', '-aq', '--no-trunc', '--filter',
                          'label=com.docker.compose.project=' + self.project).split()
        if not ids:
            return None
        require(all(re.fullmatch(rb'[0-9a-f]{64}', cid) for cid in ids), 'InvalidDockerOutput')
        values = json.loads(self.docker('container', 'inspect', *(cid.decode() for cid in ids)))
        require({c['Id'].encode() for c in values} == set(ids), 'InvalidDockerOutput')
        result = {}
        for container in values:
            name = container['Config']['Labels']['com.docker.compose.service']
            require(name not in result, 'ProjectConflict')
            result[name] = container
        return result

    def running(self, containers, model, image_id=None, allow_stopped=False, match_release=True):
        rows = model['Services']
        mismatch = set(containers or {}) ^ {row['Service'] for row in rows}
        if mismatch:
            raise Rejected('ProjectConflict', sorted(mismatch))
        result = {}
        for row in rows:
            name = row['Service']
            try:
                result[name] = super().running(containers[name], row, row.get('ImageId'), allow_stopped, match_release)
            except Rejected as failure:
                raise Rejected(str(failure), [name])
        return result

    def check_topology(self, previous, model):
        old = previous.get('Model', {}).get('Services', [])
        removed = {s['Service'] for s in old} - {s['Service'] for s in model['Services']}
        if removed:
            raise Rejected('ServiceRemovalBlocked', sorted(removed))
        owners = {b['Port']: (s['Service'], b['HostIP']) for s in old for b in s['Bindings']}
        prior = {s['Service']: s for s in old}
        for row in model['Services']:
            if row['Service'] in prior:
                old_deps = prior[row['Service']]['Dependencies']
                deps = row['Dependencies']
                if (any(deps.get(name) != settings for name, settings in old_deps.items()) or
                        (set(deps) - set(old_deps)) & set(prior)):
                    raise Rejected('DependencyChangeBlocked', [row['Service']])
            for binding in row['Bindings']:
                owner = (row['Service'], binding['HostIP'])
                if owners.get(binding['Port'], owner) != owner:
                    raise Rejected('UpdateAddressChanged', [row['Service']])
                if binding['Port'] not in owners:
                    try:
                        self.check_free_port(binding['Port'])
                    except Rejected as failure:
                        raise Rejected(str(failure), [row['Service'], str(binding['Port'])])

    def resolve_images(self, model, allow_missing):
        cache = {}
        for row in model['Services']:
            ref = row['Image']
            if ref not in cache:
                try:
                    cache[ref] = self.image_for_model(ref, model)
                except Rejected as failure:
                    if not allow_missing or str(failure) != 'ImageUnavailable':
                        raise Rejected(str(failure), [s['Service'] for s in model['Services'] if s['Image'] == ref])
                    cache[ref] = None
            row.update(ImageId=cache[ref], ImageStatus='OK' if cache[ref] else 'ImageUnavailable')
            if row['Service'] == self.service:
                model['ImageId'] = cache[ref]

    def verify(self):
        approved = self.request['Approved']
        model = approved['Model']
        checks = {s['Service']: s for s in self.request['ProjectServices']}
        old = {s['Service']: s for s in approved['Previous'].get('Model', {}).get('Services', [])}
        runtime_rows = {row['Service']: row for row in (self.runtime_model or model)['Services']}
        results = []
        verified_runtime = {}
        with self.lock():
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            require(digest(self.file_bytes(self.active)) == model['FileHash'], 'ActiveContentChanged')
            containers = self.container() or {}
            require(set(containers) <= set(checks), 'ProjectConflict')
            storage = bool(model.get('BindPlan') or model.get('Volumes'))
            if storage:
                require(self.file_bytes(self.pending) == self.request['Token'].encode('ascii'), 'StorageRecoveryRequired')
                before = self.verify_storage(model, approved['Previous'], containers)
            for row in model['Services']:
                name = row['Service']
                spec = checks[name]
                result = dict(Service=name, Image=row['Image'], Status='FAIL', LastVerified='Compose applied',
                              Health=None, Version=None)
                results.append(result)
                try:
                    container = containers.get(name)
                    runtime = super().running(container, runtime_rows[name], row['ImageId'])
                    result.update(**runtime, LastVerified='Running with intended image')
                    prior = approved['Previous'].get('Runtime', {}).get(name, {})
                    if self.bind_content_changed(row, model) and prior:
                        require(prior['Container'] != runtime['Container'], 'BindConsumerNotRecreated')
                    elif (not prior.get('State') and old.get(name, {}).get('ConfigDigest') == row['ConfigDigest'] and
                          prior.get('ImageId') == row['ImageId']):
                        require(prior == runtime, 'UnchangedContainerReplaced')
                    verified_runtime[name] = runtime
                    self.progress(f'Checking {name} health')
                    result['DockerHealth'] = self.docker_health(container, lambda: (self.container() or {}).get(name))
                    if spec.get('DockerHealthOnly'):
                        require(result['DockerHealth'] == 'healthy', 'DockerHealthFailed')
                    elif row['Bindings']:
                        result['Health'] = probe(spec['HealthPath'], row['Port'])
                        require(result['Health']['Status'] == 'PASS', 'HttpHealthFailed')
                    if spec.get('VersionPath'):
                        result['Version'] = probe(spec['VersionPath'], row['Port'], spec['VersionHash'])
                        require(result['Version']['Status'] == 'PASS', 'HttpVersionFailed')
                    result.update(Status='PASS', LastVerified='Required checks passed')
                except Rejected as failure:
                    result['Reason'] = str(failure)
            final = self.container() or {}
            require(set(final) <= set(checks), 'ProjectConflict')
            for row, result in zip(model['Services'], results):
                name = row['Service']
                if name in verified_runtime:
                    try:
                        item = final.get(name)
                        observed = super().running(item, runtime_rows[name], row['ImageId'])
                        require(observed == verified_runtime[name], 'ServiceChangedDuringVerification')
                    except Rejected as failure:
                        verified_runtime.pop(name)
                        result.update(Status='FAIL', Reason=str(failure))
                    else:
                        if result['Status'] == 'PASS' and item['State'].get('Health', {}).get('Status', 'healthy') != 'healthy':
                            result.update(Status='FAIL', Reason='DockerHealthFailed')
            if storage:
                require(before == self.verify_storage(model, approved['Previous'], final), 'StorageStateChanged')
                if len(verified_runtime) == len(model['Services']):
                    if not self.request.get('Recovery'):
                        self.pending.unlink()
                    return dict(Services=results, StorageVerified=True, Storage=[dict(Service=row['Service'], **mount,
                                Action=('Reused and verified' if mount['Source'] in approved['Previous'].get('VolumeState', {})
                                        else 'Verified'))
                                for row in model['Services'] for mount in row.get('Mounts', [])])
        return dict(Services=results)

    def verify_storage(self, model, previous, containers):
        state = self.storage_snapshot(model, containers, None)
        for source, entry in model.get('BindPlan', {}).items():
            require(all(state['BindState'][source][field] == entry[field] for field in ('Hash', 'Kind', 'Bytes', 'Entries')),
                    'BindStateChanged')
        if previous['Type'] == 'Update':
            require(all(state['VolumeState'].get(name) == value for name, value in previous.get('VolumeState', {}).items()),
                    'VolumeIdentityUnverified')
        return state


def session_address(token):
    require(re.fullmatch(r'[a-f0-9]{32}', token), 'SudoSessionLost')
    return '\0devops-quick-session-' + token


def same_user(channel):
    import struct

    _, uid, _ = struct.unpack('3i', channel.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize('3i')))
    require(uid == os.geteuid(), 'SudoSessionLost')


def session_client(request):
    @contextlib.contextmanager
    def connect():
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
            address = session_address(request['Session'])
            deadline = time.monotonic() + (60 if request.get('StartingSession') else 3)
            while True:
                try:
                    channel.connect(address)
                    break
                except ConnectionRefusedError:
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(0.1)
            same_user(channel)
            yield channel

    try:
        if request.get('StartingSession'):
            with connect() as channel:
                channel.settimeout(20)
                channel.sendall(sys.argv[1].encode('ascii') + b'\n')
                with channel.makefile('rb') as response:
                    require(response.readline(4) == b'OK\n', 'SudoSessionLost')
        with connect() as channel:
            channel.sendall(serialized(request) + b'\n')
            if request['Action'] == 'inspect':
                channel.sendall(read_source(request, sys.stdin.buffer))
            channel.shutdown(socket.SHUT_WR)
            with channel.makefile('rb') as response:
                frame = response.readline(MAX_FILE + 1)
                require(len(frame) <= MAX_FILE and frame.endswith(b'\n'), 'SudoSessionLost')
                return json.loads(frame)
    except (OSError, Rejected, ValueError):
        return dict(Status='SudoSessionLost', Published=None)


def read_terminal(prompts, wrap_approval=False):
    import termios

    try:
        fd = os.open('/dev/tty', os.O_RDWR | os.O_NOCTTY)
        with os.fdopen(fd, 'r+b', buffering=0) as terminal:
            original = termios.tcgetattr(fd)
            mode = original.copy()
            mode[3] |= termios.ICANON | termios.ECHO
            termios.tcsetattr(fd, termios.TCSAFLUSH, mode)
            try:
                replies = []
                for prompt, limit in prompts:
                    if wrap_approval:
                        try:
                            width = os.get_terminal_size(fd).columns
                        except OSError:
                            width = 0
                        if width >= 25 and len(prompt) >= width:
                            prompt = (textwrap.fill(prompt.decode('ascii').rstrip(), width=width - 2,
                                                    break_on_hyphens=False) + ' ').encode('ascii')
                    terminal.write(prompt)
                    if not select.select([terminal], [], [], 90)[0]:
                        terminal.write(b'\n')
                        raise Rejected('ConfirmationTimedOut')
                    reply = terminal.readline(limit)
                    if not reply.endswith(b'\n') and len(prompts) > 1:
                        raise Rejected('InvalidBuildArguments')
                    replies.append(reply.strip() if reply.endswith(b'\n') else b'')
                    if not replies[-1] and len(replies) == 1:
                        break
                return replies
            finally:
                termios.tcsetattr(fd, termios.TCSAFLUSH, original)
    except (OSError, termios.error):
        raise Rejected('SudoTerminalUnavailable')
    except KeyboardInterrupt:
        raise Rejected('OperatorCancelled')


def confirm_on_terminal(prompt, allow_details=False):
    try:
        require(isinstance(prompt, str) and prompt.isascii() and prompt.isprintable() and prompt.endswith('?'),
                'InvalidRequest')
        reply, = read_terminal([((prompt + ' [y/N] ').encode('ascii'), 32)], wrap_approval=True)
        if allow_details and reply.lower() == b'd':
            return dict(Status='OK', Published=False, Approved=False, Details=True)
        return dict(Status='OK', Published=False, Approved=reply.lower() in (b'y', b'yes'))
    except Rejected as failure:
        return dict(Status=str(failure), Published=False)


def build_inputs_on_terminal():
    try:
        replies = read_terminal([
            (b'Image absent. Local Windows build-context directory (Enter to cancel): ', 4096),
            (b'Relative Dockerfile (Enter for Dockerfile): ', 1024),
            (b'Non-secret NAME=value build arguments separated by spaces (Enter for none): ', 1026),
        ])
        require(len(replies) == 3, 'OperatorCancelled')
        context, dockerfile, args = [reply.decode('utf-8') for reply in replies]
        return dict(Status='OK', Published=False, BuildContext=context, Dockerfile=dockerfile or 'Dockerfile', BuildArgs=args)
    except Rejected as failure:
        return dict(Status=str(failure), Published=False)
    except UnicodeError:
        return dict(Status='InvalidBuildArguments', Published=False)


def serve_session(baseline, bootstrap_listener=None):
    address = session_address(baseline['Session'])
    fixed = ('Session', 'Token', 'Directory', 'Project', 'Service', 'Image', 'ExpectedUid', 'SudoSocket', 'VerifyPendingRelease',
             'Recovery', 'ManualRecovery', 'HealthPath', 'VersionPath', 'VersionHash')
    actions = ('inspect', 'preflight', 'confirm', 'build_inputs', 'prepare_build', 'build_image', 'verify_image', 'pull_image',
               'backup_binds', 'prepare', 'apply', 'verify', 'observe', 'pending_inspect', 'pending_apply',
               'history_projects', 'history_inspect', 'history_apply', 'close')
    with (contextlib.nullcontext(bootstrap_listener) if bootstrap_listener else
          socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)) as listener:
        if not bootstrap_listener:
            listener.bind(address)
            listener.listen(1)
        first = True
        while True:
            channel, _ = listener.accept()
            with channel:
                channel.settimeout(5)
                try:
                    same_user(channel)
                    with channel.makefile('rb') as source:
                        header = source.readline(MAX_FILE + 1)
                        require(len(header) <= MAX_FILE and header.endswith(b'\n'), 'SudoSessionLost')
                        request = json.loads(header)
                        require(all(request.get(key) == baseline.get(key) for key in fixed) and
                                request.get('ProjectServices') == baseline.get('ProjectServices') and
                                request['Action'] in actions and (not first or request['Action'] in
                                ('inspect', 'pending_inspect', 'history_projects', 'history_inspect', 'close')),
                                'SudoSessionLost')
                        if request['Action'] == 'confirm':
                            result = confirm_on_terminal(request.get('ConfirmPrompt'), request.get('ConfirmDetails') is True)
                        elif request['Action'] == 'build_inputs':
                            result = build_inputs_on_terminal()
                        elif request['Action'] == 'close':
                            result = dict(Status='OK', Published=False)
                        else:
                            result = execute(request, source, prompt_for_sudo=first)
                    channel.sendall(serialized(result) + b'\n')
                except (OSError, Rejected, ValueError, TypeError, KeyError):
                    # A disconnected or invalid caller cannot advance the deployment.
                    return {}
            if (request['Action'] == 'close' or result['Status'] in (*SUDO_ERRORS, 'OperatorCancelled')
                    or (first and result['Status'] != 'OK')):
                return {}
            first = False


def read_source(request, stream):
    length = request['Length']
    require(0 < length <= MAX_FILE, 'SourceReadFailed')
    data = stream.read(length)
    require(len(data) == length, 'SourceReadFailed')
    return data


def main(request):
    os.umask(0o077)
    if request['Action'] == 'session':
        try:
            return serve_session(request)
        except KeyboardInterrupt:
            return {}
    if request.get('Session'):
        return session_client(request)
    require(not request.get('SudoSocket'), 'SudoSessionLost')
    require(request['Action'] in ('inspect', 'prepare_build', 'build_image', 'verify_image', 'pull_image', 'cleanup_build',
                                 'backup_binds', 'prepare', 'apply', 'verify', 'observe', 'cleanup',
                                 'pending_inspect', 'pending_apply', 'history_projects', 'history_inspect',
                                 'history_apply'), 'InvalidRequest')
    return execute(request, sys.stdin.buffer)


def execute(request, source, prompt_for_sudo=False):
    deploy = (ProjectDeployment if request.get('ProjectServices') else Deployment)(request, prompt_for_sudo)
    action = request['Action']
    try:
        if action == 'inspect':
            result = deploy.inspect(read_source(request, source))
        elif action in ('pending_inspect', 'pending_apply'):
            result = deploy.pending_operation()
        elif action == 'history_projects':
            result = deploy.managed_projects(deploy.inspect_access(check_directory=False))
        elif action in ('history_inspect', 'history_apply'):
            result = deploy.historical_operation(deploy.inspect_access())
        elif action == 'apply' and request.get('Recovery'):
            result = deploy.transaction()
        elif action in ('build_image', 'pull_image') and request.get('Recovery'):
            with deploy.lock(project_only=True):
                result = getattr(deploy, action)()
        else:
            result = getattr(deploy, action)()
        return dict(Status='OK', Published=deploy.published, OrdinaryAccess=deploy.ordinary_access,
                    SudoAccess=deploy.sudo_access, **result)
    except Rejected as failure:
        code = str(failure)
        return dict(Status=code, Published=deploy.published, Changed=failure.changed,
                    SudoSocket=failure.socket_id, OrdinaryAccess=deploy.ordinary_access, Uid=deploy.uid,
                    SudoAccess='UNVERIFIED' if code in SUDO_ERRORS else deploy.sudo_access)
    except KeyboardInterrupt:
        return dict(Status='OperatorCancelled', Published=deploy.published)
    except json.JSONDecodeError:
        return dict(Status='InvalidDockerOutput', Published=deploy.published, OrdinaryAccess=deploy.ordinary_access)
    except (OSError, ValueError, TypeError, KeyError, subprocess.TimeoutExpired):
        return dict(Status='StateUnverified', Published=deploy.published)
