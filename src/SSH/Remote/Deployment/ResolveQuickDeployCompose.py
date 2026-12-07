"""Resolve an explicitly selected Compose project with the local Compose client."""

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

storage = runpy.run_path(str(Path(__file__).with_name('RemoteQuickDeploy.py')))
Rejected = storage['Rejected']
SECRET_KEY = re.compile('secret|token|passw|passwd|credential|auth|api_?key|private_?key|access_?key|proxy', re.I)
VARIABLE = re.compile(r'(?<!\$)\$(?:\{)?([A-Za-z_][A-Za-z0-9_]*)')


def checked_path(path, directory=False):
    for item in (*reversed(path.parents), path):
        info = item.lstat()
        kind = stat.S_ISDIR if item != path or directory else stat.S_ISREG
        if not kind(info.st_mode) or getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError(f'Expected an available local path without links: {item}')
    return path


def keys(mapping, allowed, field):
    if not isinstance(mapping, dict):
        raise ValueError(f'{field} must be a mapping.')
    unsupported = [f'Unsupported Compose setting {field}.{key}.' for key in mapping if key not in allowed]
    if unsupported:
        raise ValueError(' '.join(unsupported))


def reject_file_reference(field, value):
    entries = value if isinstance(value, list) else [value]
    paths = []
    for entry in entries:
        path = entry.get('path', entry.get('file')) if isinstance(entry, dict) else entry
        if isinstance(path, str) and re.fullmatch(r'[\w./\\: -]{1,260}', path) and '://' not in path:
            paths.append(path)
    detail = ' (' + ', '.join(paths) + ')' if paths else ''
    raise ValueError(f'{field}{detail} requires an auxiliary file. Supply a self-contained Compose service.')


def read_source(data):
    import yaml
    try:
        # Check the structure before Compose gets an opportunity to follow file references.
        if any(isinstance(event, yaml.AliasEvent) for event in yaml.parse(data)):
            raise ValueError('YAML aliases are outside the single-file Quick Deploy format.')
        source = yaml.safe_load(data.decode('utf-8-sig'))
    except yaml.YAMLError as error:
        mark = getattr(error, 'problem_mark', None)
        where = f' at line {mark.line + 1}, column {mark.column + 1}' if mark else ''
        raise ValueError('Invalid Compose YAML' + where + '.') from None
    if not isinstance(source, dict) or not isinstance(source.get('services'), dict) or not source['services']:
        raise ValueError('Expected a Compose project with a services mapping.')
    if 'include' in source:
        reject_file_reference('project.include', source['include'])
    keys(source, {'services', 'version', 'name', 'volumes'}, 'project')
    storage['volume_definitions'](source.get('volumes', {}))
    services = source['services']
    errors = []
    for name, settings in services.items():
        try:
            validate_service_source(name, settings)
        except ValueError as error:
            errors.append(str(error))
    if errors:
        raise ValueError(' '.join(errors))
    if len({name.lower() for name in services}) != len(services):
        raise ValueError('Compose service names must be distinct regardless of case.')
    return list(services)


def bind_inputs(compose, sources, output=None):
    checked_path(compose)

    def collect(archive=None):
        def emit(name, stream, meta):
            item = tarfile.TarInfo(name)
            item.type = tarfile.REGTYPE if stream else tarfile.DIRTYPE
            item.size = meta.st_size if stream else 0
            archive.addfile(item, stream)

        result = {}
        for source in sources:
            source = storage['bind_path'](source)
            if source.split('/')[0].lower() == compose.name.lower():
                raise Rejected('UnsafeBindPath', [source])
            try:
                result[source] = storage['bind_tree'](compose.parent, source, emit=emit if archive else None)
            except OSError:
                raise Rejected('BindSourceUnavailable', [source]) from None
            except Rejected as failure:
                raise Rejected(str(failure), [source]) from None
        if (sum(item['Bytes'] for item in result.values()) > storage['MAX_BIND_BYTES'] or
                sum(item['Entries'] for item in result.values()) > storage['MAX_BIND_ENTRIES']):
            raise Rejected('BindInputsTooLarge')
        return result

    if not output:
        return collect()
    with tarfile.open(output, 'w') as archive:
        return collect(archive)


def validate_service_source(name, settings):
    field = f'services.{name}'
    if not isinstance(name, str) or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,62}', name):
        raise ValueError('Unsupported Compose service name.')
    if isinstance(settings, dict):
        for key in ('env_file', 'extends', 'label_file'):
            if key in settings:
                reject_file_reference(f'{field}.{key}', settings[key])
    keys(settings, storage['RUNTIME_FIELDS'] | {'build', 'volumes', 'depends_on'}, field)
    if isinstance(settings.get('build'), dict):
        keys(settings['build'], {'context', 'dockerfile', 'args'}, field + '.build')
    for label, values in [('environment', settings.get('environment', {})),
                          ('build.args', settings['build'].get('args', {}) if isinstance(settings.get('build'), dict) else {})]:
        if isinstance(values, list):
            values = {str(item).partition('=')[0]: str(item).partition('=')[2] if '=' in str(item) else None for item in values}
        if not isinstance(values, dict):
            raise ValueError(f'{field}.{label} must contain explicit non-secret values.')
        for key, value in values.items():
            if SECRET_KEY.search(str(key)):
                if label != 'environment' or not re.fullmatch(r'\$\{[A-Za-z_][A-Za-z0-9_]*\}', str(value)):
                    raise ValueError(f'{field}.{label}.{key} must reference a variable from the project .env file.')
            elif value is None:
                raise ValueError(f'{field}.{label}.{key} requires an explicit value.')
    for key, value in settings.items():
        if key != 'environment' and any(SECRET_KEY.search(match) for match in VARIABLE.findall(str(value))):
            raise ValueError(f'{field}.{key} must keep credential variables in service environment settings.')


def project_env(path):
    env_path = path.parent / '.env'
    if not os.path.lexists(env_path):
        return None
    checked_path(env_path)
    with env_path.open('rb') as stream:
        data = stream.read(65537)
    if len(data) > 65536:
        raise ValueError('The project .env file exceeds 64 KiB.')
    for assignment in data.decode('utf-8-sig').splitlines():
        match = re.match(r'^\s*(?:export\s+)?([\w.-]+)\s*(?:[=:]|$)', assignment)
        if match and match[1].startswith(('COMPOSE_', 'DOCKER_')):
            raise ValueError(f'The project .env cannot change Compose or Docker controls ({match[1]}).')
    return data


def env_hash(data):
    return 'absent' if data is None else hashlib.sha256(data).hexdigest()


def health_suggestions(check):
    test = check.get('test', [])
    if check.get('disable') or not isinstance(test, list) or not test:
        return {}
    if test[0] == 'CMD-SHELL' and len(test) == 2:
        try:
            args = shlex.split(test[1])
        except ValueError:
            return {}
        if args[-3:] == ['||', 'exit', '1']:
            args = args[:-3]
        test = ['CMD', *args]
    if len(test) < 3 or test[0] != 'CMD':
        return {}
    if test[1] not in ('curl', 'wget') or not all(isinstance(arg, str) for arg in test):
        return {}
    if not all(arg in ('-f', '-s', '-S', '-fsS', '--fail', '--silent', '--spider', '-q') for arg in test[2:-1]):
        return {}
    url = re.fullmatch(r'http://(?:localhost|127\.0\.0\.1)(?::([0-9]{1,5}))?(/(?!/)[a-zA-Z0-9._~/\-]*)?', test[-1])
    if not url or not 1 <= int(url[1] or 80) <= 65535:
        return {}
    return {str(int(url[1] or 80)): url[2] or '/'}


def resolve(path, project, tag=None):
    checked_path(path)
    with path.open('rb') as stream:
        data = stream.read(65537)
    if not 0 < len(data) <= 65536:
        raise ValueError('Use a Compose file of 1 to 65536 bytes.')
    names = read_source(data)
    dotenv = project_env(path)
    docker = shutil.which('docker')
    if not docker:
        raise ValueError('Install the local Docker Compose v2 client for Compose discovery.')
    with tempfile.TemporaryDirectory() as temp:
        env_file = Path(temp, 'project.env')
        env_file.write_bytes(dotenv or b'')
        env = {key: os.environ[key] for key in ('SYSTEMROOT', 'PATH', 'PROGRAMFILES', 'PROGRAMDATA') if key in os.environ}
        env.update(DOCKER_CONFIG=temp, COMPOSE_DISABLE_ENV_FILE='1')
        cmd = [docker, 'compose', '--env-file', str(env_file), '--project-directory', str(path.parent),
               '--project-name', project, '--file', '-', 'config', '--no-path-resolution', '--format', 'json']
        result = subprocess.run(cmd, cwd=temp, env=env, input=data, capture_output=True, timeout=30)
    diagnostic = result.stderr.decode('utf-8', 'replace')
    missing = re.search(r'(?:The "(\w+)" variable is not set|required variable (\w+) is missing)', diagnostic.replace(r'\"', '"'))
    if missing:
        field = re.search(r'interpolating (services\.[\w.-]+)', diagnostic)
        raise ValueError(f'{field[1] if field else "project"}: missing Compose variable {missing[1] or missing[2]}. '
                         'Supply a value in the project .env or a Compose default.')
    if result.returncode:
        # Native diagnostics can include literal environment values or an operator-provided error string.
        if re.search(r"compose.*(?:not a docker command|unknown command)|unknown (?:flag|shorthand flag)", diagnostic, re.I):
            raise ValueError('Local discovery needs Docker Compose v2 with config --no-path-resolution --format json.')
        field = re.search(r'(services\.[\w.-]+)', diagnostic)
        raise ValueError(f'Compose config rejected {field[1] if field else "the project"}. Check field types, dependencies and interpolation.')
    model = json.loads(result.stdout)
    if set(model['services']) != set(names):
        raise ValueError('The effective Compose service selection differs from the input project.')
    blockers, entries, published = [], [], {}
    volumes, mounts = storage['storage_model'](model, project, local=True)
    bind_sources = sorted({mount['Source'] for refs in mounts.values() for mount in refs if mount['Type'] == 'bind'})
    try:
        binds = bind_inputs(path, bind_sources) if bind_sources else {}
    except Rejected as failure:
        affected = [f"{service} {mount['Source']} -> {mount['Target']}" for service, refs in mounts.items()
                    for mount in refs if mount['Source'] in (failure.changed or [])]
        raise Rejected(str(failure), affected) from None
    for name in names:
        service = model['services'][name]
        entry = resolve_service(path, name, service, tag if len(names) == 1 else None, blockers)
        entries.append(entry)
        if not entry['Image'] and len(names) > 1:
            blockers.append(f'{name}.image needs an explicit release tag or digest for multi-service deployment.')
        for binding in entry['Ports']:
            port = str(binding['published'])
            if port in published:
                blockers.append(f'{name}.ports reuses published TCP port {port} from {published[port]}.')
            published[port] = name
    if len(published) > 20:
        blockers.append('Quick Deploy supports up to twenty published ports per project.')
    if len(entries) == 1 and not entries[0]['Ports']:
        blockers.append(f"{names[0]}.ports needs a fixed published port for HTTP verification.")
    # Compose config escapes literal dollars for re-reading.
    runtime_model = {'services': model['services']}
    if volumes:
        runtime_model['volumes'] = {key: {k: v for k, v in model['volumes'][key].items() if k == 'driver'} for key in volumes}
    runtime = json.dumps(runtime_model, ensure_ascii=True, separators=(',', ':')).encode()
    if len(runtime) > 65536:
        raise ValueError('The resolved deployment exceeds the 64 KiB Compose limit.')
    return dict(**(entries[0] if len(entries) == 1 else {}), Services=entries, Blockers=blockers,
                BindInputs=binds, Storage=bool(binds or volumes), SourceHash=hashlib.sha256(data).hexdigest(),
                EnvironmentHash=env_hash(dotenv),
                Runtime=None if blockers else base64.b64encode(runtime).decode())


def resolve_service(path, name, service, tag, blockers):
    service.pop('networks')  # Only the implicit default network was admitted above.
    try:
        storage['container_settings'](service)
    except Rejected as failure:
        raise ValueError(f'{name}.{failure.changed[0]} has an invalid value.') from None
    build = service.pop('build', None)
    settings = {}
    if build:
        context = Path(build.get('context', '.'))
        if context.anchor or '..' in context.parts or ':' in str(context):
            raise ValueError(f'{name}.build.context must be inside {path.parent}: {context}')
        root = checked_path(path.parent / context, True)
        file = Path(build.get('dockerfile', 'Dockerfile'))
        if file.anchor or '..' in file.parts or ':' in str(file):
            raise ValueError(f'{name}.build.dockerfile must be inside {root}.')
        checked_path(root / file)
        settings.update(BuildContext=str(root), Dockerfile=file.as_posix())
        arguments = build.get('args', {})
        for key, value in arguments.items():
            if not re.fullmatch('[A-Za-z_][A-Za-z0-9_]*', key) or not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9_./+,\-]*', value):
                raise ValueError(f'{name}.build.args.{key} needs a simple non-secret NAME=value.')
        if arguments:
            settings['BuildArgs'] = ' '.join(f'{key}={value}' for key, value in sorted(arguments.items()))
    if not service.get('image') and tag:
        service['image'] = tag
    ports = service.get('ports', [])
    for port in ports:
        if (set(port) - {'host_ip', 'published', 'target', 'protocol', 'mode'} or
                port.get('host_ip', '0.0.0.0') not in ('127.0.0.1', '0.0.0.0') or
                port.get('protocol', 'tcp') != 'tcp' or port.get('mode', 'ingress') != 'ingress' or
                not all(str(port.get(key)).isdigit() and 1 <= int(port[key]) <= 65535 for key in ('published', 'target'))):
            raise ValueError(f'{name}.ports needs fixed published IPv4 TCP bindings.')
    if service.get('pull_policy', 'never') != 'never':
        raise ValueError(f'{name}.pull_policy must allow verified local-image deployment (never).')
    for peer, dependency in service.get('depends_on', {}).items():
        if (set(dependency) - {'condition', 'required', 'restart'} or
                dependency.get('condition') not in ('service_started', 'service_healthy') or
                dependency.get('required') is not True or dependency.get('restart', False)):
            blockers.append(f'{name}.depends_on.{peer} requires a long-running, required dependency without restart propagation.')
    summary = {key: value for key, value in service.items() if value is not None}
    for key in ('environment', 'command', 'entrypoint', 'healthcheck'):
        if key in summary:
            summary[key] = sorted(summary[key]) if key == 'environment' else '(configured)'
    return dict(Service=name, Image=service.get('image'), Ports=ports, Build=settings, Summary=summary,
                Health=health_suggestions(service.get('healthcheck', {})),
                DockerHealth=storage['has_healthcheck'](service))


def candidates(folder):
    import yaml
    paths = []
    for path in sorted(checked_path(folder, True).iterdir()):
        if path.suffix.lower() not in ('.yaml', '.yml') or re.search(r'(?:^|[._-])override(?:[._-]|$)', path.stem, re.I):
            continue
        try:
            checked_path(path)
            if re.fullmatch(r'(?:docker-)?compose(?:[-.].*)?', path.stem, re.I):
                paths.append(str(path))
                continue
            with path.open('rb') as stream:
                data = stream.read(65537)
            if len(data) <= 65536:
                tree = yaml.compose(data)
                if isinstance(tree, yaml.MappingNode) and any(k.value == 'services' for k, _ in tree.value):
                    paths.append(str(path))
        except (OSError, ValueError, RecursionError, yaml.YAMLError):
            continue
    return dict(Paths=paths)


if __name__ == '__main__':
    try:
        import yaml
        if sys.argv[1] == '--env-snapshot':
            result = dict(EnvironmentHash=env_hash(project_env(Path(sys.argv[2]))))
        elif sys.argv[1] == '--binds':
            result = dict(BindInputs=bind_inputs(Path(sys.argv[2]), json.loads(base64.b64decode(sys.argv[3])), *sys.argv[4:]))
        else:
            result = candidates(Path(sys.argv[2])) if sys.argv[1] == '--candidates' else resolve(Path(sys.argv[1]), sys.argv[2], *sys.argv[3:])
        print(json.dumps(result))
    except ImportError:
        print(json.dumps({'Error': 'Install the Windows Compose reader with python -m pip install PyYAML.'}))
    except (ValueError, OSError, RecursionError, subprocess.TimeoutExpired) as error:
        print(json.dumps({'Error': str(error)}))
    except Rejected as error:
        reason = {
            'UnsupportedVolumeDefinition': 'Use project-scoped named volumes with the default local driver and no custom options or name.',
            'UnusedVolumeDefinition': 'Every named volume must have a service attachment.',
            'UnsupportedVolumeMount': 'Use a declared named volume without custom mount options.',
            'UnsupportedBindMount': 'Use a relative, read-only bind without custom bind options.',
            'UnsupportedMount': 'Use distinct absolute container mount targets.',
            'ConflictingBindPaths': 'Bind sources must be disjoint or reference the same path exactly.',
            'UnsafeBindPath': 'Use a project-relative path with regular files and directories, without links or reserved paths.',
            'BindSourceUnavailable': 'A bind source is missing or unreadable.',
            'BindStateChanged': 'Bind contents changed while being read. Review a fresh plan.',
            'BindInputsTooLarge': 'Bind inputs exceed 128 MiB or 4096 entries.',
        }[str(error)]
        print(json.dumps({'Error': reason + (' ' + ', '.join(error.changed) if error.changed else '')}))
