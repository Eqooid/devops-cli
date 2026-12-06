"""Validate and deploy a single local-image Compose service on Ubuntu."""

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
import time


MAX_FILE = 65536
IMAGE_ID = r"sha256:[0-9a-f]{64}"
IMAGE_REF = r"[A-Za-z0-9_./:\[\]-]{1,384}(?:@sha256:[0-9a-f]{64})?"
SUDO_ERRORS = ('SudoFailed', 'SudoAuthenticationRequired', 'SudoCommandFailed', 'DaemonIdentityUnverified')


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


def validate_source(data):
    # Restrict the YAML syntax before Compose can resolve includes, extends or external files.
    scalar = r'''(?:"[^"\\]*"|'[^']*'|[A-Za-z0-9_./:@$+{}?=, -]+)'''
    suffix = r"(?: +#.*)? *"
    patterns = (r"services:", r"name: +" + scalar, r"  [a-zA-Z0-9][a-zA-Z0-9_-]*:",
                r"    (?:image|restart|pull_policy): +" + scalar, r"    (?:ports|environment):",
                r"      - +" + scalar, r"      [A-Za-z_][A-Za-z0-9_]*: +" + scalar)
    require(0 < len(data) <= MAX_FILE, 'InvalidCompose')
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


def validate_model(model, project, service, image=None):
    services = model.get('services', {})
    networks = model.get('networks', {})
    network = networks.get('default', {})
    require(model.get('name') == project and set(services) == {service} and
            set(model) <= {'name', 'services', 'networks'} and
            set(networks) == {'default'} and network.get('name') == project + '_default' and
            set(network) <= {'name', 'ipam'} and not network.get('ipam'), 'UnsupportedComposeModel')
    settings = services[service]
    require(set(settings) <= {'image', 'ports', 'networks', 'environment', 'restart', 'pull_policy', 'command', 'entrypoint'} and
            settings.get('command') is None and settings.get('entrypoint') is None and
            settings.get('networks') == {'default': None} and
            settings.get('pull_policy', 'never') == 'never', 'UnsupportedComposeModel')
    reference = settings.get('image', '')
    require(re.fullmatch(IMAGE_REF, reference), 'InvalidImageReference')
    require(image is None or image == reference, 'ImageReferenceMismatch')
    ports = settings.get('ports', [])
    require(len(ports) == 1, 'UnsupportedPortBinding')
    port = ports[0]
    require(set(port) <= {'target', 'published', 'protocol', 'mode', 'host_ip'} and
            port.get('mode', 'ingress') == 'ingress' and port.get('protocol', 'tcp') == 'tcp', 'UnsupportedPortBinding')
    host = port.get('host_ip', '0.0.0.0')
    published, target = str(port.get('published')), str(port.get('target'))
    require(host in ('0.0.0.0', '127.0.0.1') and all(
            re.fullmatch(r"[0-9]{1,5}", num) and 1 <= int(num) <= 65535 for num in (published, target)),
            'UnsupportedPortBinding')
    return dict(Image=reference, HostIP=host, Port=int(published), ContainerPort=int(target),
                ModelHash=digest(serialized(model)))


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
        self.ordinary_access = 'UNVERIFIED'
        self.sudo_access = 'UNVERIFIED'

    def docker(self, *args, code='DockerStateUnavailable', data=None, seconds=6):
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
                with subprocess.Popen([*command, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, env=self.env) as process:
                    try:
                        stdout, stderr = process.communicate(input_bytes, timeout=seconds)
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
                result = subprocess.run(command, input=input_bytes, capture_output=True,
                                        timeout=seconds + 4, env=self.env)
        except subprocess.TimeoutExpired:
            raise Rejected('ComposeUnconfirmed' if code == 'ComposeUpFailed' else 'TimedOut')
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
            if code != 'ComposeUpFailed' and docker_diagnostics.DAEMON_CONNECTION_ERROR.search(diagnostic):
                raise Rejected('DaemonConnectionFailed')
            if args[:2] == ('image', 'inspect') and docker_diagnostics.IMAGE_NOT_FOUND.search(diagnostic):
                raise Rejected('ImageUnavailable')
        if result.returncode in (124, 137, -9, -15):
            raise Rejected('ComposeUnconfirmed' if code == 'ComposeUpFailed' else 'TimedOut')
        require(result.returncode == 0, code)
        return result.stdout

    def compose(self, source, *args, **options):
        return self.docker('compose', '--env-file', '/dev/null', '--project-directory', str(self.directory),
                           '--project-name', self.project, '--file', str(source), *args, **options)

    def config(self, data, image=None):
        validate_source(data)
        output = self.compose('-', 'config', '--format', 'json', data=data, code='InvalidCompose')
        model = validate_model(json.loads(output), self.project, self.service, image)
        config_hash = self.compose('-', 'config', '--hash', self.service, data=data, code='ConfigHashUnverified')
        match = re.fullmatch(re.escape(self.service) + r" ([a-f0-9]{64})\s*", config_hash.decode('ascii'))
        require(match, 'ConfigHashUnverified')
        model['ServiceHash'] = match[1]
        model['FileHash'] = digest(data)
        return model

    def file_bytes(self, path):
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as stream:
            meta = os.fstat(stream.fileno())
            require(stat.S_ISREG(meta.st_mode) and meta.st_uid == self.uid and not meta.st_mode & 0o022,
                    'UnsafeComposeFile')
            data = stream.read(MAX_FILE + 1)
            require(len(data) <= MAX_FILE, 'InvalidCompose')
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
    def lock(self):
        import fcntl

        self.directory_checks()
        fd = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as guard:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    guard.bind('\0devops-quick-' + self.project)
                except OSError:
                    raise Rejected('DeploymentBusy')
                yield
        finally:
            os.close(fd)

    def identity(self):
        daemon = self.docker('info', '--format', '{{.ID}}').decode('ascii').strip()
        require(re.fullmatch(r"[A-Za-z0-9:-]{1,128}", daemon), 'InvalidDockerOutput')
        return dict(Uid=self.uid, Daemon=daemon)

    def local_image(self, image):
        fields = self.docker('image', 'inspect', '--format', '{{json .}}', '--', image, code='ImageLookupFailed')
        try:
            obj = json.loads(fields)
        except ValueError:
            raise Rejected('ImageLookupFailed')
        require(isinstance(obj, dict) and isinstance(obj.get('Config'), dict) and
                isinstance(obj.get('Id'), str) and re.fullmatch(IMAGE_ID, obj['Id']), 'ImageLookupFailed')
        require(not obj['Config'].get('Volumes'), 'ImageDeclaresVolumes')
        return obj['Id']

    def preflight(self):
        require(self.identity()['Daemon'] == self.request['ExpectedDaemon'], 'TargetIdentityChanged')

        def run(*args):
            code = {'compose': 'ComposeMissing', 'image': 'ImageLookupFailed'}.get(args[0], 'DockerStateUnavailable')
            try:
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
        require(len(ids) == 1, 'ProjectConflict')
        cid = ids[0].decode('ascii')
        try:
            container = json.loads(self.docker('container', 'inspect', '--format', '{{json .}}', cid))
        except ValueError:
            raise Rejected('InvalidDockerOutput')
        require(isinstance(container, dict) and container.get('Id') == cid, 'InvalidDockerOutput')
        return container

    def running(self, container, model, image_id=None):
        require(container is not None, 'ServiceNotRunning')
        labels = container['Config']['Labels']
        expected = {'project': self.project, 'service': self.service, 'oneoff': 'False',
                    'project.working_dir': str(self.directory)}
        require(all(labels.get('com.docker.compose.' + key) == value for key, value in expected.items()), 'ProjectConflict')
        require(labels.get('com.docker.compose.project.config_files') in (str(self.active), '-'), 'ProjectConflict')
        state = container.get('State')
        status = state.get('Status') if isinstance(state, dict) else None
        require(status in ('created', 'restarting', 'running', 'removing', 'paused', 'exited', 'dead'), 'InvalidDockerOutput')
        require(status == 'running', 'ServiceNotRunning')
        require(labels.get('com.docker.compose.config-hash') == model['ServiceHash'], 'RunningConfigHashMismatch')
        actual = container['Image']
        require(re.fullmatch(IMAGE_ID, actual) and (image_id is None or actual == image_id) and
                container['Config']['Image'] == model['Image'], 'RunningImageMismatch')
        net = container['NetworkSettings']
        key = f"{model['ContainerPort']}/tcp"
        binding = net['Ports'].get(key)
        expected_binding = dict(HostIp=model['HostIP'], HostPort=str(model['Port']))
        allowed = [expected_binding]
        if model['HostIP'] == '0.0.0.0':
            allowed.append(dict(HostIp='::', HostPort=str(model['Port'])))
        require(binding and expected_binding in binding and all(item in allowed for item in binding) and
                all(not value or name == key for name, value in net['Ports'].items()) and
                set(net['Networks']) == {self.network} and not container['Mounts'], 'RunningConfigurationMismatch')
        return dict(Container=container['Id'], StartedAt=container['State']['StartedAt'], ImageId=actual)

    def snapshot(self, ignore_stage=False):
        self.directory_checks()
        entries = set(self.directory.iterdir()) if self.directory.exists() else set()
        if ignore_stage:
            entries.discard(self.stage)
        container = self.container()
        volumes = self.docker('volume', 'ls', '-q', '--filter', 'label=com.docker.compose.project=' + self.project)
        require(not volumes.strip(), 'ProjectConflict')
        networks = self.docker('network', 'ls', '--format', '{{.Name}}').decode().splitlines()
        project_networks = self.docker('network', 'ls', '--filter', 'label=com.docker.compose.project=' + self.project,
                                       '--format', '{{.Name}}').decode().splitlines()
        if not entries and container is None:
            require(self.network not in networks and not project_networks, 'ProjectConflict')
            return dict(Type='First')
        require(self.active in entries, 'ProjectConflict')
        require(container is not None, 'ServiceNotRunning')
        require(networks.count(self.network) == 1 and
                project_networks == [self.network], 'ProjectConflict')
        network_labels = json.loads(self.docker('network', 'inspect', '--format', '{{json .Labels}}', self.network))
        require(network_labels and network_labels.get('com.docker.compose.project') == self.project and
                network_labels.get('com.docker.compose.network') == 'default', 'ProjectConflict')
        try:
            model = self.config(self.file_bytes(self.active))
        except Rejected as failure:
            if str(failure) in (*SUDO_ERRORS, 'DaemonConnectionFailed', 'TimedOut'):
                raise
            raise Rejected('PreviousComposeUnverified')
        except OSError:
            raise Rejected('PreviousComposeUnverified')
        runtime = self.running(container, model)
        return dict(Type='Update', Model=model, Runtime=runtime)

    def inspect(self, data):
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
        model = self.config(data, self.request['Image'])
        previous = self.snapshot()
        if previous['Type'] == 'Update' and previous['Model']['Port'] == model['Port']:
            require(previous['Model']['HostIP'] == model['HostIP'], 'UpdateAddressChanged')
        image_status = 'OK'
        try:
            model['ImageId'] = self.local_image(model['Image'])
        except Rejected as failure:
            if str(failure) not in ('ImageUnavailable', 'ImageLookupFailed', 'ImageDeclaresVolumes'):
                raise
            image_status = str(failure)
        return dict(Identity=identity, Model=model, Previous=previous, ImageStatus=image_status)

    def check_previous(self, ignore_stage=False):
        approved = self.request['Approved']
        require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
        try:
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
            self.stage.mkdir(mode=0o700)
        return {}

    def apply(self):
        approved = self.request['Approved']
        with self.lock():
            self.check_previous(ignore_stage=True)
            previous = approved['Previous']
            if previous['Type'] == 'Update':
                archive = Path(self.env['HOME']) / '.devops-cli-backups' / self.request['BackupId'] / 'archive' / 'files'
                payload = archive / self.active.relative_to(self.active.anchor)
                try:
                    matches = digest(self.file_bytes(payload)) == previous['Model']['FileHash']
                except (OSError, Rejected):
                    matches = False
                require(matches, 'BackupContentMismatch')
            try:
                data = self.file_bytes(self.staged)
            except (OSError, Rejected):
                raise Rejected('StagedFileUnavailable')
            require(digest(data) == approved['Model']['FileHash'], 'StagedContentMismatch')
            model = self.config(data, self.request['Image'])
            model['ImageId'] = self.local_image(model['Image'])
            changed = sorted(key for key in model if model[key] != approved['Model'].get(key))
            if changed:
                code = 'StagedImageChanged' if changed == ['ImageId'] else 'EffectivePlanChanged'
                raise Rejected(code, changed)
            if previous['Type'] == 'First' or previous['Model']['Port'] != model['Port']:
                self.check_free_port(model['Port'])
            if previous['Type'] == 'First':
                os.link(self.staged, self.active, follow_symlinks=False)
            else:
                os.replace(self.staged, self.active)
            self.published = True
            # Feed the validated snapshot to privileged Compose so it cannot reopen a deploy-user-owned YAML file.
            source, options = ('-', {'data': data}) if self.sudo_socket else (self.active, {})
            self.compose(source, 'up', '--detach', '--no-deps', '--no-build', '--pull', 'never', self.service,
                         seconds=90, code='ComposeUpFailed', **options)
        return {}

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
            runtime = self.running(self.container(), model, model['ImageId'])
            health = probe(self.request['HealthPath'], model['Port'])
            version = None
            if health['Status'] == 'PASS' and self.request.get('VersionPath'):
                version = probe(self.request['VersionPath'], model['Port'], self.request['VersionHash'])
            require(self.running(self.container(), model, model['ImageId']) == runtime, 'ServiceChangedDuringVerification')
            return dict(Runtime=runtime, Health=health, Version=version)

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
            return dict(ActiveFile=active, Container=state, ObservedImageId=actual)

    def cleanup(self):
        with self.lock():
            if os.path.lexists(self.stage):
                meta = self.stage.lstat()
                require(stat.S_ISDIR(meta.st_mode) and meta.st_uid == self.uid and
                        stat.S_IMODE(meta.st_mode) == 0o700, 'StageCleanupUnverified')
                if os.path.lexists(self.staged):
                    self.staged.unlink()
                self.stage.rmdir()
        return {}


def session_address(token):
    require(re.fullmatch(r'[a-f0-9]{32}', token), 'SudoSessionLost')
    return '\0devops-quick-session-' + token


def same_user(channel):
    import struct

    _, uid, _ = struct.unpack('3i', channel.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize('3i')))
    require(uid == os.geteuid(), 'SudoSessionLost')


def session_client(request):
    try:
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


def confirm_on_terminal():
    import termios

    try:
        fd = os.open('/dev/tty', os.O_RDWR | os.O_NOCTTY)
        with os.fdopen(fd, 'r+b', buffering=0) as terminal:
            original = termios.tcgetattr(fd)
            mode = original.copy()
            mode[3] |= termios.ICANON | termios.ECHO
            termios.tcsetattr(fd, termios.TCSAFLUSH, mode)
            try:
                terminal.write(b'Approve the displayed Quick Deploy and its remote writes? [y/n] ')
                if not select.select([terminal], [], [], 90)[0]:
                    terminal.write(b'\n')
                    return dict(Status='ConfirmationTimedOut', Published=False)
                reply = terminal.readline(32)
                approved = reply.endswith(b'\n') and reply.strip().lower() in (b'y', b'yes')
                return dict(Status='OK', Published=False, Approved=approved)
            finally:
                termios.tcsetattr(fd, termios.TCSAFLUSH, original)
    except (OSError, termios.error):
        return dict(Status='SudoTerminalUnavailable', Published=False)
    except KeyboardInterrupt:
        return dict(Status='OperatorCancelled', Published=False)


def serve_session(baseline):
    address = session_address(baseline['Session'])
    fixed = ('Session', 'Token', 'Directory', 'Project', 'Service', 'Image', 'ExpectedUid', 'SudoSocket')
    actions = ('inspect', 'preflight', 'confirm', 'prepare', 'apply', 'verify', 'observe', 'close')
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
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
                        require(all(request[key] == baseline[key] for key in fixed) and
                                request['Action'] in actions and (not first or request['Action'] in ('inspect', 'close')),
                                'SudoSessionLost')
                        if request['Action'] == 'confirm':
                            result = confirm_on_terminal()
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
    return execute(request, sys.stdin.buffer)


def execute(request, source, prompt_for_sudo=False):
    deploy = Deployment(request, prompt_for_sudo)
    action = request['Action']
    try:
        if action == 'inspect':
            result = deploy.inspect(read_source(request, source))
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
