import contextlib
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer
from unittest.mock import patch


worker_file = Path(sys.argv.pop(1))
spec = importlib.util.spec_from_file_location('quick_deploy', worker_file)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
docker_spec = importlib.util.spec_from_file_location('docker_diagnostics', worker_file.parent.parent / 'Docker' / 'RemoteDocker.py')
worker.docker_diagnostics = importlib.util.module_from_spec(docker_spec)
docker_spec.loader.exec_module(worker.docker_diagnostics)
SOURCE = b'''services:
  web:
    image: fixture/demo:${VERSION:-v1}
    ports:
      - "127.0.0.1:${PORT:-8080}:80"
    environment:
      MODE: fixture
'''
MODEL = {'name': 'demo', 'networks': {'default': {'name': 'demo_default', 'ipam': {}}}, 'services': {'web': {
    'image': 'fixture/demo:v1', 'command': None, 'entrypoint': None, 'networks': {'default': None},
    'ports': [{'published': '8080', 'target': 80, 'host_ip': '127.0.0.1', 'protocol': 'tcp'}],
}}}
IMAGE_ID = 'sha256:' + 'a' * 64


class QuickDeployTests(unittest.TestCase):
    def test_source_blocks_paths_and_links_before_compose(self):
        worker.validate_source(SOURCE.replace(b'\n', b'\r\n'))
        for addition in (b'include: /tmp/ext.yaml', b'    volumes:', b'    env_file: /tmp/env',
                         b'    extends:', b'    privileged: true', b'    image: *another',
                         b'    image: !custom foo', b'    image: &alias fixture/demo:v1'):
            with self.subTest(addition=addition), self.assertRaisesRegex(worker.Rejected, 'UnsupportedComposeSource'):
                worker.validate_source(SOURCE + addition + b'\n')

    def test_effective_model_rejects_unsupported_interpolated_values(self):
        self.assertEqual(worker.validate_model(MODEL, 'demo', 'web', 'fixture/demo:v1')['Port'], 8080)
        with self.assertRaisesRegex(worker.Rejected, 'ImageReferenceMismatch'):
            worker.validate_model(MODEL, 'demo', 'web', 'fixture/demo:v2')
        model = copy.deepcopy(MODEL)
        port = model['services']['web']['ports'][0]
        for key, value in (('published', '0'), ('host_ip', '192.0.2.1'), ('protocol', 'udp')):
            with self.subTest(key=key), patch.dict(port, {key: value}), self.assertRaisesRegex(worker.Rejected, 'UnsupportedPortBinding'):
                worker.validate_model(model, 'demo', 'web')
        model['services']['web']['volumes'] = ['/host:/container']
        with self.assertRaisesRegex(worker.Rejected, 'UnsupportedComposeModel'):
            worker.validate_model(model, 'demo', 'web')

    def test_running_service_requires_exact_project_labels_image_and_binding(self):
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory='/test/quick', Project='demo', Service='web', Token='test'))
        model = worker.validate_model(MODEL, 'demo', 'web')
        model['ServiceHash'] = 'h' * 64
        labels = {'project': 'demo', 'service': 'web', 'oneoff': 'False', 'config-hash': model['ServiceHash'],
                  'project.working_dir': str(deploy.directory), 'project.config_files': str(deploy.active)}
        full_labels = {'com.docker.compose.' + key: value for key, value in labels.items()}
        inspected = {'Id': 'fixture', 'Image': IMAGE_ID, 'Mounts': [], 'State': {'Status': 'running', 'StartedAt': 'now'},
                     'Config': {'Labels': full_labels, 'Image': model['Image']}, 'NetworkSettings': {
                         'Ports': {'80/tcp': [{'HostIp': '127.0.0.1', 'HostPort': '8080'}]}, 'Networks': {'demo_default': {}}}}
        self.assertEqual(deploy.running(inspected, model, IMAGE_ID)['ImageId'], IMAGE_ID)
        with self.assertRaisesRegex(worker.Rejected, 'RunningImageMismatch'):
            deploy.running(inspected, model, 'sha256:' + 'b' * 64)
        with patch.dict(full_labels, {'com.docker.compose.project.config_files': 'other.yaml'}):
            with self.assertRaisesRegex(worker.Rejected, 'ProjectConflict'):
                deploy.running(inspected, model)
        with patch.dict(inspected['NetworkSettings'], {'Ports': {'80/tcp': None}}):
            with self.assertRaisesRegex(worker.Rejected, 'RunningConfigurationMismatch'):
                deploy.running(inspected, model)
        for state, reason in (('exited', 'ServiceNotRunning'), ('unknown', 'InvalidDockerOutput'),
                              (None, 'InvalidDockerOutput')):
            with self.subTest(state=state), patch.dict(inspected['State'], {'Status': state}), \
                    self.assertRaisesRegex(worker.Rejected, f'^{reason}$'):
                deploy.running(inspected, model)

    def test_only_a_successful_empty_listing_means_no_container(self):
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory='/test/quick', Project='demo', Service='web', Token='test'))
        with patch.object(deploy, 'docker', return_value=b''):
            self.assertIsNone(deploy.container())
        for response in (b'', b'null', b'{}'):
            with self.subTest(response=response), patch.object(deploy, 'docker', side_effect=[b'a' * 64, response]), \
                    self.assertRaisesRegex(worker.Rejected, '^InvalidDockerOutput$'):
                deploy.container()
        with patch.object(deploy, 'docker', side_effect=worker.Rejected('DaemonConnectionFailed')), \
                self.assertRaisesRegex(worker.Rejected, '^DaemonConnectionFailed$'):
            deploy.container()

    def test_inspect_reports_verified_sudo_even_when_the_service_is_stopped(self):
        request = dict(Action='inspect', Directory='/test/quick', Project='demo', Service='web', Token='test',
                       SudoSocket='f' * 64, ExpectedUid=1000, Image='fixture/demo:v1', Length=len(SOURCE))
        with patch.object(os, 'geteuid', return_value=1000, create=True), patch.multiple(
                worker.Deployment, directory_checks=lambda _: None, docker=lambda *_args, **_kwargs: b'fixture',
                config=lambda *_: {}, snapshot=lambda _: worker.require(False, 'ServiceNotRunning')):
            result = worker.execute(request, io.BytesIO(SOURCE), prompt_for_sudo=True)
        self.assertEqual((result['Status'], result['SudoAccess'], result['Published']),
                         ('ServiceNotRunning', 'VERIFIED', False))

    def verify_publication(self, update, sudo=False):
        with tempfile.TemporaryDirectory() as directory:
            with patch.object(os, 'geteuid', return_value=1000, create=True):
                deploy = worker.Deployment(dict(Directory=directory, Project='demo', Service='web', Token='fixture', Image='fixture/demo:v2'))
            if sudo:
                deploy.sudo_socket = 'f' * 64
            deploy.stage.mkdir()
            if update:
                old = b'v1 configuration'
                deploy.active.write_bytes(old)
                deploy.request['BackupId'] = 'backup-fixture'
                deploy.env['HOME'] = str(deploy.stage)
                archive = deploy.stage / '.devops-cli-backups' / 'backup-fixture' / 'archive' / 'files'
                relative_file = deploy.active.relative_to(deploy.active.anchor)
                payload = archive / relative_file
                payload.parent.mkdir(parents=True)
                payload.write_bytes(b'bad backup')

            new = SOURCE.replace(b':-v1', b':-v2')
            model = dict(Image='fixture/demo:v2', FileHash=worker.digest(new), ImageId=IMAGE_ID, Port=8080)
            previous = dict(Type='Update', Model=dict(FileHash=worker.digest(old), Port=8080)) if update else dict(Type='First')
            deploy.request['Approved'] = dict(Model=model, Previous=previous)
            deploy.staged.write_bytes(b'changed after approval')
            with patch.multiple(deploy, lock=lambda: contextlib.nullcontext(), check_previous=lambda **_: None,
                                config=lambda *_: dict(model), file_bytes=Path.read_bytes,
                                local_image=lambda _: IMAGE_ID, check_free_port=lambda _: None), patch.object(deploy, 'compose') as compose:
                if update:
                    with self.assertRaisesRegex(worker.Rejected, 'BackupContentMismatch'):
                        deploy.apply()
                    self.assertEqual(deploy.active.read_bytes(), old)
                    payload.write_bytes(old)
                with self.assertRaisesRegex(worker.Rejected, 'StagedContentMismatch'):
                    deploy.apply()
                self.assertEqual(deploy.active.exists(), update)
                compose.assert_not_called()
                deploy.staged.write_bytes(new)
                with patch.object(deploy, 'local_image', return_value='sha256:' + 'b' * 64):
                    with self.assertRaisesRegex(worker.Rejected, 'StagedImageChanged'):
                        deploy.apply()
                compose.assert_not_called()
                deploy.apply()
                self.assertEqual(deploy.active.read_bytes(), new)
                self.assertTrue(deploy.published)
                options = {'data': new} if sudo else {}
                compose.assert_called_once_with('-' if sudo else deploy.active, 'up', '--detach', '--no-deps', '--no-build',
                                                '--pull', 'never', 'web', seconds=90, code='ComposeUpFailed', **options)

    def test_first_publication(self):
        self.verify_publication(False)

    def test_update_requires_matching_backup(self):
        self.verify_publication(True)

    def test_sudo_apply_passes_validated_bytes_without_reopening_active_file(self):
        self.verify_publication(True, sudo=True)

    def test_privileged_docker_prompts_once_and_rechecks_socket(self):
        fingerprint = 'f' * 64
        request = dict(Directory='/tmp/quick', Project='demo', Service='web', Token='test', SudoSocket=fingerprint)
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(request, prompt_for_sudo=True)
        with patch.object(worker.docker_diagnostics, 'socket_identity', side_effect=[
                fingerprint, fingerprint, fingerprint, 'a' * 64]), patch.object(worker.subprocess, 'Popen') as popen:
            process = popen.return_value.__enter__.return_value
            process.communicate.return_value = (b'diagnostic', b'')
            process.returncode = 0
            self.assertEqual(deploy.docker('compose', 'version'), b'diagnostic')
            with self.assertRaisesRegex(worker.Rejected, 'DaemonIdentityUnverified'):
                deploy.docker('version')
            command = worker.docker_diagnostics.deployment_sudo_command()
            first = command.copy()
            first[first.index('-p') + 1] = 'Ubuntu sudo password: '
            self.assertEqual(popen.call_args_list[0].args[0], first + ['compose', 'version'])
            self.assertEqual(popen.call_args_list[1].args[0], command[:1] + ['-n'] + command[1:] + ['version'])
            self.assertNotIn('DOCKER_CONFIG', popen.call_args.kwargs['env'])

    def test_expired_sudo_fails_without_retry_or_another_prompt(self):
        fingerprint = 'f' * 64
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory='/tmp/quick', Project='demo', Service='web', Token='test',
                                            SudoSocket=fingerprint))
        with patch.object(worker.docker_diagnostics, 'socket_identity', return_value=fingerprint), patch.object(
                worker.subprocess, 'Popen') as popen:
            process = popen.return_value.__enter__.return_value
            process.communicate.return_value = (b'', b'sudo: a password is required')
            process.returncode = 1
            with self.assertRaisesRegex(worker.Rejected, '^SudoAuthenticationRequired$'):
                deploy.docker('version')
            popen.assert_called_once()
            self.assertEqual(popen.call_args.args[0][1], '-n')

    def test_sudo_image_cache_distinguishes_missing_image_auth_and_execution(self):
        fingerprint = 'f' * 64
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory='/tmp/quick', Project='demo', Service='web', Token='test',
                                            SudoSocket=fingerprint))
        cases = (
            (b'Error response from daemon: No such image: fixture/demo:v2', 'ImageUnavailable'),
            (b'sudo: a password is required', 'SudoAuthenticationRequired'),
            (b'Error response from daemon: failed to read metadata', 'ImageLookupFailed'),
            (b'sudo: unable to execute /usr/bin/docker: No such file or directory', 'SudoCommandFailed'),
        )
        with patch.object(worker.docker_diagnostics, 'socket_identity', return_value=fingerprint), patch.object(
                worker.subprocess, 'Popen') as popen:
            process = popen.return_value.__enter__.return_value
            process.returncode = 1
            for diagnostic, reason in cases:
                with self.subTest(reason=reason), self.assertRaisesRegex(worker.Rejected, f'^{reason}$'):
                    process.communicate.return_value = (b'', diagnostic)
                    deploy.local_image('fixture/demo:v2')
            process.returncode = 0
            for output in (b'', b'null', b'{}', b'\xff'):
                with self.subTest(output=output), self.assertRaisesRegex(worker.Rejected, '^ImageLookupFailed$'):
                    process.communicate.return_value = (output, b'')
                    deploy.local_image('fixture/demo:v2')
            self.assertEqual(popen.call_args.args[0][1], '-n')
            self.assertEqual(popen.call_args.args[0][-1], 'fixture/demo:v2')

    def test_interrupt_during_sudo_returns_cancellation_without_a_traceback(self):
        request = dict(Action='inspect', Directory='/tmp/quick', Project='demo', Service='web', Token='test',
                       SudoSocket='f' * 64, Length=len(SOURCE))
        with patch.object(os, 'geteuid', return_value=1000, create=True), patch.object(
                worker.Deployment, 'inspect', side_effect=KeyboardInterrupt):
            result = worker.execute(request, io.BytesIO(SOURCE), prompt_for_sudo=True)
        self.assertEqual(result, dict(Status='OperatorCancelled', Published=False))

    @unittest.skipUnless(sys.platform == 'linux', 'requires a controlling Linux PTY')
    def test_confirmation_reads_the_controlling_terminal(self):
        import pty
        import signal

        for answer, expected in ((b'YES\r', dict(Status='OK', Published=False, Approved=True)),
                                 (b'n\n', dict(Status='OK', Published=False, Approved=False)),
                                 (b'yes' + b' ' * 32 + b'no\n', dict(Status='OK', Published=False, Approved=False)),
                                 (b'\x03', dict(Status='OperatorCancelled', Published=False)),
                                 (None, dict(Status='ConfirmationTimedOut', Published=False))):
            with self.subTest(answer=answer):
                pid, master = pty.fork()
                if pid == 0:
                    if answer is None:
                        wait_for_input = select.select
                        worker.select.select = lambda readers, writers, errors, _: wait_for_input(readers, writers, errors, 0.1)
                    result = worker.confirm_on_terminal()
                    os._exit(0 if result == expected else 1)
                try:
                    self.assertTrue(select.select([master], [], [], 5)[0])
                    self.assertIn(b'Approve the displayed Quick Deploy', os.read(master, 1024))
                    if answer is not None:
                        os.write(master, answer)
                    status = os.waitpid(pid, 0)[1]
                    pid = None
                    self.assertEqual(status, 0)
                finally:
                    os.close(master)
                    if pid is not None:
                        try:
                            os.kill(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        os.waitpid(pid, 0)

    def test_preflight_checks_the_approved_daemon_and_cached_image(self):
        image = 'fixture/demo:v1'
        request = dict(Directory='/tmp/quick', Project='demo', Service='web', Token='test',
                       SudoSocket='f' * 64, ExpectedDaemon='pinned', Image=image)
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(request)
        with patch.object(deploy, 'docker', side_effect=[b'pinned', b'docker', b'compose', b'version',
                                                         IMAGE_ID.encode(), b'pinned']) as docker:
            findings = deploy.preflight()['Checks']
            self.assertEqual([item['Check'] for item in findings], ['DockerCli', 'Compose', 'Daemon', 'ImageCache'])
            self.assertTrue(all(item['Status'] == 'OK' for item in findings))
            self.assertEqual(docker.call_args_list[-2].args[-1], image)
        with patch.object(deploy, 'docker', return_value=b'changed') as docker:
            with self.assertRaisesRegex(worker.Rejected, 'TargetIdentityChanged'):
                deploy.preflight()
            docker.assert_called_once()

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux abstract sockets and peer credentials')
    def test_requests_share_one_worker_and_stop_when_it_exits(self):
        baseline = dict(Session=uuid.uuid4().hex, Token='fixture', Directory='/tmp/quick', Project='demo',
                        Service='web', Image='fixture/demo:v1', ExpectedUid=os.geteuid(), SudoSocket='f' * 64)
        script = '''
import json, os, runpy, sys
scope = runpy.run_path(sys.argv[1])
serve = scope['serve_session']
def execute(request, stream, prompt_for_sudo):
    action = request['Action']
    if action == 'inspect':
        assert stream.read(request['Length']) == b'fixture compose bytes'
    return dict(Status='SudoAuthenticationRequired' if action == 'verify' else 'OK',
                Published=False, Pid=os.getpid(), Prompt=prompt_for_sudo)
serve.__globals__['execute'] = execute
serve(json.loads(sys.argv[2]))
'''
        with subprocess.Popen([sys.executable, '-B', '-c', script, str(worker_file.resolve()), json.dumps(baseline)],
                              stdout=subprocess.PIPE) as process:
            try:
                data = b'fixture compose bytes'
                with patch.object(worker.sys, 'stdin') as stdin:
                    stdin.buffer = io.BytesIO(data)
                    first = worker.session_client(dict(baseline, Action='inspect', Length=len(data)))
                second = worker.session_client(dict(baseline, Action='preflight'))
                failed = worker.session_client(dict(baseline, Action='verify'))
                self.assertEqual([item['Pid'] for item in (first, second, failed)], [process.pid] * 3)
                self.assertEqual([item['Prompt'] for item in (first, second, failed)], [True, False, False])
                self.assertEqual(failed['Status'], 'SudoAuthenticationRequired')
                self.assertEqual(process.wait(timeout=5), 0)
                self.assertEqual(worker.session_client(dict(baseline, Action='observe'))['Status'], 'SudoSessionLost')
            finally:
                if process.poll() is None:
                    process.kill()

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux deployment locks and file metadata')
    def test_linux_project_lock_and_symlink_protection(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            project = root.name
            first = worker.Deployment(dict(Directory=str(root), Project=project, Service='web', Token='one'))
            other = root / 'other'
            other.mkdir()
            second = worker.Deployment(dict(Directory=str(other), Project=project, Service='web', Token='two'))
            with first.lock(), self.assertRaisesRegex(worker.Rejected, 'DeploymentBusy'):
                with second.lock():
                    self.fail('same Compose project acquired two locks')
            first.stage.mkdir(mode=0o700)
            target = root / 'original'
            target.write_text('unchanged')
            first.staged.symlink_to(target)
            with self.assertRaises(OSError):
                first.file_bytes(first.staged)
            first.cleanup()
            self.assertEqual(target.read_text(), 'unchanged')
            self.assertFalse(first.stage.exists())

    def test_loopback_checks_http_and_exact_version(self):
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response({'/health': 204, '/version': 200}.get(self.path, 503))
                self.end_headers()
                if self.path == '/version':
                    self.wfile.write(b'v2\r\n')

            def log_message(self, *_):
                pass

        with HTTPServer(('127.0.0.1', 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                port = server.server_port
                with patch.object(worker.time, 'sleep'):
                    self.assertEqual(worker.probe('/health', port)['HttpStatus'], 204)
                    self.assertTrue(worker.probe('/version', port, worker.digest(b'v2'))['ResponseMatched'])
                    wrong = worker.probe('/version', port, worker.digest(b'v1'))
                    self.assertEqual((wrong['Status'], wrong['ResponseMatched'], wrong['Attempts']), ('FAIL', False, 5))
                    unhealthy = worker.probe('/unhealthy', port)
                    self.assertEqual((unhealthy['Status'], unhealthy['HttpStatus'], unhealthy['Attempts']), ('FAIL', 503, 5))
            finally:
                server.shutdown()
                thread.join()

    @unittest.skipUnless(os.getenv('DEVOPS_T25_COMPOSE'), 'requires installed Docker Compose')
    def test_installed_compose_interpolation_and_runtime_file_hash(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            env_file = root / 'empty.env'
            env_file.touch()
            (root / '.env').write_text('VERSION=wrong\nPORT=12345\n')
            (root / 'compose.yaml').write_bytes(SOURCE)
            env = dict(os.environ, COMPOSE_DISABLE_ENV_FILE='1', DOCKER_CONFIG=directory)
            env.pop('VERSION', None)
            env.pop('PORT', None)
            compose = ['docker', 'compose', '--project-name', 'demo', '--project-directory', directory, '--env-file', str(env_file)]

            def config(filename, *options):
                return subprocess.run(compose + ['--file', filename, 'config', *options], env=env,
                                      input=SOURCE, capture_output=True, check=True, timeout=10).stdout

            effective = json.loads(config('-', '--format', 'json'))
            self.assertEqual(worker.validate_model(effective, 'demo', 'web', 'fixture/demo:v1')['Port'], 8080)
            self.assertEqual(config('-', '--hash', 'web'), config(str(root / 'compose.yaml'), '--hash', 'web'))


if __name__ == '__main__':
    unittest.main()
