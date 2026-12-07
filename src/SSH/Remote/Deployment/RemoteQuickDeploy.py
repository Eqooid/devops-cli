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


def validate_source(data, project=False):
    require(0 < len(data) <= MAX_FILE, 'InvalidCompose')
    if data.startswith(b'{'):
        # Local Compose discovery freezes one self-contained service as JSON (valid YAML).
        parsed = json.loads(data)
        require(set(parsed) == {'services'} and isinstance(parsed['services'], dict) and
                parsed['services'] and (project or len(parsed['services']) == 1), 'UnsupportedComposeSource')
        for name, service in parsed['services'].items():
            require(re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}', name) and isinstance(service, dict)
                    and set(service) <= RUNTIME_FIELDS | ({'depends_on'} if project else set()), 'UnsupportedComposeSource')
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
                  'working_dir', 'healthcheck'}


def validate_model(model, project, service, image=None, probe_port=None, project_mode=False):
    services = model.get('services', {})
    networks = model.get('networks', {})
    network = networks.get('default', {})
    require(model.get('name') == project and (project_mode or set(services) == {service}) and
            set(model) <= {'name', 'services', 'networks'} and
            set(networks) == {'default'} and network.get('name') == project + '_default' and
            set(network) <= {'name', 'ipam'} and not network.get('ipam'), 'UnsupportedComposeModel')
    settings = services[service]
    require(set(settings) <= RUNTIME_FIELDS | {'networks'} | ({'depends_on'} if project_mode else set()) and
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
    return dict(**(selected or {}), Image=reference, Bindings=bindings, ModelHash=digest(serialized(model)))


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
            if code != 'ComposeUpFailed' and docker_diagnostics.DAEMON_CONNECTION_ERROR.search(diagnostic):
                raise Rejected('DaemonConnectionFailed')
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
        require(result.returncode == 0, code)
        return result.stdout

    def compose(self, source, *args, **options):
        return self.docker('compose', '--env-file', '/dev/null', '--project-directory', str(self.directory),
                           '--project-name', self.project, '--file', str(source), *args, **options)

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
        require(not obj['Config'].get('Volumes'), 'ImageDeclaresVolumes')
        return obj['Id']

    def preflight(self):
        require(self.identity()['Daemon'] == self.request['ExpectedDaemon'], 'TargetIdentityChanged')

        def run(*args):
            code = {'compose': 'ComposeMissing', 'image': 'ImageLookupFailed'}.get(args[0], 'DockerStateUnavailable')
            try:
                if args[0] == 'image':
                    return self.local_image(args[-1]), None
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

    def running(self, container, model, image_id=None):
        require(container is not None, 'ServiceNotRunning')
        labels = container['Config']['Labels']
        expected = {'project': self.project, 'service': model.get('Service', self.service), 'oneoff': 'False',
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
        allowed = set()
        observed = {(key, item['HostIp'], item['HostPort']) for key, entries in net['Ports'].items() for item in entries or []}
        for binding in model.get('Bindings', [model]):
            key = f"{binding['ContainerPort']}/tcp"
            expected = (key, binding['HostIP'], str(binding['Port']))
            require(expected in observed, 'RunningConfigurationMismatch')
            allowed.add(expected)
            if binding['HostIP'] == '0.0.0.0':
                allowed.add((key, '::', str(binding['Port'])))
        require(observed <= allowed and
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
            if self.request.get('ProjectServices') or str(failure) in (*SUDO_ERRORS, 'DaemonConnectionFailed', 'TimedOut'):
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
        if self.request.get('ProjectServices'):
            self.check_topology(previous, model)
            self.resolve_images(model, allow_missing=True)
            require(self.identity() == identity, 'TargetIdentityChanged')
            primary = next(row for row in model['Services'] if row['Service'] == self.service)
            return dict(Identity=identity, Model=model, Previous=previous, ImageStatus=primary['ImageStatus'])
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
        return dict(Identity=identity, Model=model, Previous=previous, ImageStatus=image_status)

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
        image_id = self.local_image(self.request.get('BuildImage', self.request['Image']))
        digests = self.request['BuildDigests']
        require(isinstance(digests, list) and 1 <= len(digests) <= 2 and image_id in digests, 'BuiltImageMismatch')
        require(self.identity() == identity, 'TargetIdentityChanged')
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
            old = previous.get('Model', {})
            old_ports = {b['Port'] for b in old.get('Bindings', [old])} if old else set()
            for binding in model.get('Bindings', [model]):
                if binding['Port'] not in old_ports:
                    self.check_free_port(binding['Port'])
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            if self.request.get('ProjectServices'):
                self.resolve_images(model, allow_missing=False)
            else:
                model['ImageId'] = self.local_image(model['Image'])
            changed = sorted(key for key in model if model[key] != approved['Model'].get(key))
            if changed:
                code = 'StagedImageChanged' if changed == ['ImageId'] else 'EffectivePlanChanged'
                raise Rejected(code, changed)
            if previous['Type'] == 'First':
                os.link(self.staged, self.active, follow_symlinks=False)
            else:
                os.replace(self.staged, self.active)
            self.published = True
            # Feed the validated snapshot to privileged Compose so it cannot reopen a deploy-user-owned YAML file.
            source, options = ('-', {'data': data}) if self.sudo_socket else (self.active, {})
            args = ('--no-build', '--pull', 'never') if self.request.get('ProjectServices') else (
                '--no-deps', '--no-build', '--pull', 'never', self.service)
            self.compose(source, 'up', '--detach', *args, seconds=90, code='ComposeUpFailed', **options)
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
            container = self.container()
            runtime = self.running(container, model, model['ImageId'])
            docker_health = self.docker_health(container, self.container)
            health = probe(self.request['HealthPath'], model['Port'])
            version = None
            if health['Status'] == 'PASS' and self.request.get('VersionPath'):
                version = probe(self.request['VersionPath'], model['Port'], self.request['VersionHash'])
            final = self.container()
            require(self.running(final, model, model['ImageId']) == runtime, 'ServiceChangedDuringVerification')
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
                return dict(ActiveFile=active, Services=results)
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


class ProjectDeployment(Deployment):
    def config(self, data, image=None):
        validate_source(data, project=True)
        effective = json.loads(self.compose('-', 'config', '--format', 'json', data=data, code='InvalidCompose'))
        requested = {row['Service']: row for row in self.request['ProjectServices']}
        services = effective['services']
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
            row.pop('ModelHash')
            for dep, options in settings.get('depends_on', {}).items():
                require(dep in services and set(options) <= {'condition', 'required', 'restart'} and
                        options.get('condition') in ('service_started', 'service_healthy') and
                        options.get('required') is True and not options.get('restart'), 'UnsupportedComposeModel')
            row.update(Service=name, ServiceHash=hashes[name],
                       Dependencies=settings.get('depends_on', {}), ConfigDigest=digest(serialized(settings)))
            rows.append(row)
            bindings.extend(row['Bindings'])
        require(len({b['Port'] for b in bindings}) == len(bindings), 'PortConflict')
        primary = next((r for r in rows if r['Service'] == self.service), rows[0])
        return dict(Services=rows, Bindings=bindings, Image=primary['Image'], FileHash=digest(data),
                    ModelHash=digest(serialized(effective)))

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

    def running(self, containers, model, image_id=None):
        rows = model['Services']
        mismatch = set(containers or {}) ^ {row['Service'] for row in rows}
        if mismatch:
            raise Rejected('ProjectConflict', sorted(mismatch))
        result = {}
        for row in rows:
            name = row['Service']
            try:
                result[name] = super().running(containers[name], row, row.get('ImageId'))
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
            if row['Service'] in prior and row['Dependencies'] != prior[row['Service']]['Dependencies']:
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
                    cache[ref] = self.local_image(ref)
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
        results = []
        with self.lock():
            require(self.identity() == approved['Identity'], 'TargetIdentityChanged')
            require(digest(self.file_bytes(self.active)) == model['FileHash'], 'ActiveContentChanged')
            containers = self.container() or {}
            require(set(containers) <= set(checks), 'ProjectConflict')
            for row in model['Services']:
                name = row['Service']
                spec = checks[name]
                result = dict(Service=name, Image=row['Image'], Status='FAIL', LastVerified='Compose applied',
                              Health=None, Version=None)
                results.append(result)
                try:
                    container = containers.get(name)
                    runtime = super().running(container, row, row['ImageId'])
                    result.update(**runtime, LastVerified='Running with intended image')
                    prior = approved['Previous'].get('Runtime', {}).get(name, {})
                    if old.get(name, {}).get('ConfigDigest') == row['ConfigDigest'] and prior.get('ImageId') == row['ImageId']:
                        require(prior == runtime, 'UnchangedContainerReplaced')
                    result['DockerHealth'] = self.docker_health(container, lambda: (self.container() or {}).get(name))
                    if row['Bindings']:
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
                if result['Status'] == 'PASS':
                    try:
                        item = final.get(row['Service'])
                        observed = super().running(item, row, row['ImageId'])
                        require(all(result[k] == v for k, v in observed.items()), 'ServiceChangedDuringVerification')
                        require(item['State'].get('Health', {}).get('Status', 'healthy') == 'healthy', 'DockerHealthFailed')
                    except Rejected as failure:
                        result.update(Status='FAIL', Reason=str(failure))
        return dict(Services=results)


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


def read_terminal(prompts):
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


def confirm_on_terminal():
    try:
        reply, = read_terminal([(b'Approve the displayed Quick Deploy and its remote writes? [y/n] ', 32)])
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


def serve_session(baseline):
    address = session_address(baseline['Session'])
    fixed = ('Session', 'Token', 'Directory', 'Project', 'Service', 'Image', 'ExpectedUid', 'SudoSocket')
    actions = ('inspect', 'preflight', 'confirm', 'build_inputs', 'prepare_build', 'build_image', 'verify_image',
               'prepare', 'apply', 'verify', 'observe', 'close')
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
                                request.get('ProjectServices') == baseline.get('ProjectServices') and
                                request['Action'] in actions and (not first or request['Action'] in ('inspect', 'close')),
                                'SudoSessionLost')
                        if request['Action'] == 'confirm':
                            result = confirm_on_terminal()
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
    require(request['Action'] in ('inspect', 'prepare_build', 'build_image', 'verify_image', 'cleanup_build',
                                 'prepare', 'apply', 'verify', 'observe', 'cleanup'), 'InvalidRequest')
    return execute(request, sys.stdin.buffer)


def execute(request, source, prompt_for_sudo=False):
    deploy = (ProjectDeployment if request.get('ProjectServices') else Deployment)(request, prompt_for_sudo)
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
