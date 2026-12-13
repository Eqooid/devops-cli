import contextlib
import base64
import gzip
import copy
import importlib.util
import io
import json
import lzma
import os
from pathlib import Path
import select
import subprocess
import sys
import tarfile
import tempfile
import threading
from types import SimpleNamespace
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
packer_spec = importlib.util.spec_from_file_location('pack_context', worker_file.with_name('PackQuickDeployContext.py'))
packer = importlib.util.module_from_spec(packer_spec)
packer_spec.loader.exec_module(packer)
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
    def test_finished_redeploy_with_an_unchanged_file_identifies_the_actual_image(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Project='demo', Service='web',
                                        Token='a' * 32, Recovery=True))
        identity = dict(Uid=deploy.uid, Daemon='fixture')
        image = 'fixture/demo:shared'
        older, newer = IMAGE_ID, 'sha256:' + 'b' * 64
        model = dict(FileHash=worker.digest(SOURCE), Image=image)
        old = dict(Type='Update', Model=model, Runtime=dict(ImageId=older), Release=dict(ReleaseId='c' * 32))
        approved = dict(Identity=identity, Previous=old, Model=dict(model, ImageId=newer))
        pending = dict(Token='d' * 32, Approved=approved, Pins={}, Inputs=dict(BackupId='e' * 32))

        with patch.object(deploy, 'identity', return_value=identity), \
                patch.object(worker.Deployment, 'verified_archive', return_value=(None, SOURCE)), \
                patch.object(worker.Deployment, 'verify_archive_manifest'), \
                patch.object(deploy, 'running', side_effect=lambda current, *_args, **_kw: dict(ImageId=current)):
            for actual, expected in ((older, old['Release']['ReleaseId']), (newer, pending['Token'])):
                with self.subTest(actual=actual):
                    state = dict(Model=model)
                    deploy.inspect_finished_state(pending, SOURCE, state, actual)
                    self.assertEqual(state['ActiveReleaseId'], expected)
                    self.assertEqual(state['Runtime']['ImageId'], actual)
            with self.assertRaisesRegex(worker.Rejected, 'RunningImageMismatch'):
                deploy.inspect_finished_state(pending, SOURCE, dict(Model=model), 'sha256:' + 'f' * 64)

    def test_final_docker_health_failure_does_not_imply_runtime_drift(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Project='demo', Service='web', Token='test'))
        runtime = dict(Container='id', StartedAt='now', ImageId=IMAGE_ID)
        before = {'web': {'Id': 'id', 'State': {'Health': {'Status': 'healthy'}}}}
        after = {'web': {'Id': 'id', 'State': {'Health': {'Status': 'unhealthy'}}}}
        with patch.object(deploy, 'containers_by_service', side_effect=[before, after]), \
                patch.object(worker.Deployment, 'running', return_value=runtime):
            with self.assertRaisesRegex(worker.Rejected, 'DockerHealthFailed'):
                deploy.verify_release({}, dict(Runtime=runtime), {'web': {'DockerHealthRequired': True}})

    def test_interactive_progress_names_the_service_before_its_health_check(self):
        request = dict(Directory='/srv/demo', Project='demo', Service='api', Token='test', ShowProgress=True)
        deploy = worker.Deployment(request)
        runtime = dict(Container='id', StartedAt='now', ImageId=IMAGE_ID)
        containers = {'api': {'Id': 'id', 'State': {'Health': {'Status': 'healthy'}}}}
        stderr, stdout = io.StringIO(), io.StringIO()

        def health(*_args):
            self.assertEqual(stderr.getvalue(), '  Checking api health\n' if request['ShowProgress'] else '')
            self.assertEqual(stdout.getvalue(), '')
            return 'healthy'

        with contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(stdout), \
                patch.object(deploy, 'containers_by_service', return_value=containers), \
                patch.object(worker.Deployment, 'running', return_value=runtime), \
                patch.object(deploy, 'docker_health', side_effect=health):
            for request['ShowProgress'] in (True, False):
                stderr.seek(0)
                stderr.truncate()
                result = deploy.verify_release({'Image': 'fixture/api:v2'}, dict(Runtime=runtime), {'api': {}})
                self.assertEqual(result['api']['DockerHealth'], 'healthy')

    def test_apply_rejects_an_update_without_rollback_before_touching_the_project(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Project='demo', Service='web', Token='test', Recovery=True,
            Approved=dict(Previous=dict(Type='Update'), Rollback=dict(Status='MANUAL REQUIRED'))))
        with patch.object(deploy, 'check_previous') as inspect:
            with self.assertRaisesRegex(worker.Rejected, 'RollbackNotReady'):
                deploy.apply()
            inspect.assert_not_called()
        self.assertFalse(deploy.published)

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux deployment locks and metadata')
    def test_known_good_reference_unlocks_only_after_matching_storage_and_review(self):
        with tempfile.TemporaryDirectory() as directory:
            token = uuid.uuid4().hex
            request = dict(Directory=directory, Project='demo', Service='web', Image='fixture/demo:v1',
                           Token=token, ProjectServices=[dict(Service='web')])
            deploy = worker.ProjectDeployment(request)
            deploy.pending.write_text(token)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            current = dict(Type='Update', Model=dict(ModelHash='expected', FileHash='active'),
                           Runtime={'web': dict(ImageId=IMAGE_ID)})
            model = dict(ModelHash='expected', Services=[dict(Service='web', ImageId=IMAGE_ID)], BindPlan={})
            def storage(_previous, candidate, action='Reuse'):
                candidate['BindPlan'] = {'server.js': {'Action': action}}

            with patch.object(deploy, 'snapshot', return_value=current), patch.object(deploy, 'identity', return_value=identity), \
                    patch.object(deploy, 'config', return_value=model), patch.object(deploy, 'resolve_images'), \
                    patch.object(deploy, 'plan_storage', side_effect=lambda old, candidate: storage(old, candidate, 'Replace')) as plan, \
                    patch.object(deploy, 'verify_release', return_value={'web': {'DockerHealth': 'Not configured'}}), \
                    patch.object(deploy, 'record_release') as record:
                with self.assertRaisesRegex(worker.Rejected, 'RecoveryReferenceMismatch'):
                    deploy.verify_pending_release(SOURCE, identity)
                plan.side_effect = storage
                deploy.active.write_bytes(SOURCE)
                review = deploy.verify_pending_release(SOURCE, identity)['PendingReview']
                self.assertTrue(deploy.pending.exists())
                request['PendingReview'] = 'stale'
                with self.assertRaisesRegex(worker.Rejected, 'PendingReviewChanged'):
                    deploy.verify_pending_release(SOURCE, identity)
                record.assert_not_called()
                request['PendingReview'] = review
                deploy.verify_pending_release(SOURCE, identity)
                record.assert_called_once()
                self.assertFalse(deploy.pending.exists())
                self.assertEqual(deploy.active.read_bytes(), SOURCE)
                request.pop('PendingReview')
                self.assertFalse(deploy.verify_pending_release(SOURCE, identity)['HadPendingMarker'])

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux deployment locks and metadata')
    def test_pending_recovery_requires_a_matching_review_and_verified_release(self):
        with tempfile.TemporaryDirectory() as directory:
            token = uuid.uuid4().hex
            request = dict(Action='pending_inspect', Directory=directory, Project='demo', Service='web', Token=token)
            deploy = worker.Deployment(request)
            deploy.pending.write_text(token)
            deploy.active.write_bytes(SOURCE)
            deploy.stage.mkdir(mode=0o700)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            approved = dict(Identity=identity, Previous=dict(Type='First'), Model=dict(FileHash=worker.digest(SOURCE)))
            journal = dict(Token=token, Tracked=True, Approved=approved, Inputs=dict(Service='web'), Pins={})
            (deploy.stage / 'pending.json').write_bytes(worker.serialized(journal))
            receipt = deploy.stage / 'compose-operation'
            receipt.write_bytes(b'unknown')
            with patch.object(worker.Deployment, 'inspect_access', return_value=identity), \
                    patch.object(worker.Deployment, 'identity', return_value=identity), \
                    patch.object(worker.ProjectDeployment, 'container', return_value={}), \
                    patch.object(worker.Deployment, 'verify', return_value={'Health': {'Status': 'FAIL'}}) as verify, \
                    patch.object(worker.Deployment, 'save_verified') as save:
                with self.assertRaisesRegex(worker.Rejected, 'OperationCompletionUnknown'):
                    deploy.pending_operation()
                receipt.write_bytes(b'not-started')
                self.assertEqual(deploy.pending_operation()['Disposition'], 'MANUAL REQUIRED')
                self.assertTrue(deploy.pending.exists())
                receipt.write_bytes(b'finished')
                verify.return_value = {'Health': {'Status': 'PASS'}}
                reviewed = deploy.pending_operation()
                self.assertEqual(reviewed['Disposition'], 'UNLOCK')
                self.assertTrue(deploy.pending.exists())
                request.update(Action='pending_apply', Review='incorrect')
                with self.assertRaisesRegex(worker.Rejected, 'PendingReviewChanged'):
                    deploy.pending_operation()
                save.assert_not_called()
                self.assertTrue(deploy.pending.exists())
                request['Review'] = reviewed['Review']
                self.assertEqual(deploy.pending_operation()['Disposition'], 'VERIFIED')
                self.assertFalse(deploy.pending.exists())
                save.assert_called_once()

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux deployment locks and metadata')
    def test_pending_recovery_restores_only_after_a_fresh_approved_review(self):
        with tempfile.TemporaryDirectory() as directory:
            token = uuid.uuid4().hex
            request = dict(Action='pending_inspect', Directory=directory, Project='demo', Service='web', Token=token)
            deploy = worker.Deployment(request)
            deploy.pending.write_text(token)
            deploy.active.write_bytes(SOURCE)
            deploy.stage.mkdir(mode=0o700)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            approved = dict(Identity=identity, Previous=dict(Type='Update', Model=dict(FileHash='old'), Runtime=dict(ImageId=IMAGE_ID)),
                            Model=dict(FileHash=worker.digest(SOURCE)), Rollback=dict(Status='READY'))
            journal = dict(Token=token, Tracked=True, Approved=approved, Inputs=dict(Service='web'), Pins={})
            (deploy.stage / 'pending.json').write_bytes(worker.serialized(journal))
            (deploy.stage / 'compose-operation').write_bytes(b'finished')
            with patch.object(worker.Deployment, 'inspect_access', return_value=identity), \
                    patch.object(worker.Deployment, 'identity', return_value=identity), \
                    patch.object(worker.ProjectDeployment, 'container', return_value={}), \
                    patch.object(worker.Deployment, 'verify', return_value={'Health': {'Status': 'FAIL'}}), \
                    patch.object(worker.Deployment, 'affected_services', return_value=['web']), \
                    patch.object(worker.Deployment, 'recovery_inputs') as inspect, \
                    patch.object(worker.Deployment, 'recover', side_effect=worker.Rejected('HttpHealthFailed')) as restore:
                reviewed = deploy.pending_operation()
                self.assertEqual(reviewed['Disposition'], 'RESTORE')
                self.assertEqual(reviewed['RestoreImages'], {'web': IMAGE_ID})
                restore.assert_not_called()
                request.update(Action='pending_apply', Review=reviewed['Review'])
                with self.assertRaisesRegex(worker.Rejected, 'HttpHealthFailed'):
                    deploy.pending_operation()
                self.assertTrue(deploy.pending.exists())
                restore.assert_called_once()
                self.assertEqual(inspect.call_count, 2)
                (deploy.stage / 'recovery-attempt').touch()
                request['Action'] = 'pending_inspect'
                self.assertEqual(deploy.pending_operation()['Disposition'], 'MANUAL REQUIRED')

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux deployment locks and metadata')
    def test_legacy_pending_marker_requires_trusted_previous_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            token, backup_id = uuid.uuid4().hex, uuid.uuid4().hex
            request = dict(Action='pending_inspect', Directory=directory, Project='demo', Service='web', Token=token)
            deploy = worker.Deployment(request)
            deploy.pending.write_text(token)
            deploy.active.write_bytes(SOURCE)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            checksum = worker.digest(SOURCE)
            record = dict(Identity=identity, Directory=directory, Project='demo', FileHash=checksum,
                          Images={'web': IMAGE_ID}, Pins={}, Checks={'web': {'HealthPath': '/health', 'Port': 8080}})
            previous = dict(Model=dict(FileHash=checksum), Runtime=dict(ImageId=IMAGE_ID), Release=record)
            deploy.env['HOME'] = directory
            root = Path(directory) / '.devops-cli-backups'
            root.mkdir(mode=0o700)

            def write_backup(identifier):
                evidence = dict(Identity=identity, Directory=directory, Project='demo', BackupId=identifier, Previous=previous)
                backup = root / identifier
                backup.mkdir(mode=0o700)
                (backup / 'recovery.json').write_bytes(worker.serialized(evidence))

            with patch.object(worker.Deployment, 'inspect_access', return_value=identity), \
                    patch.object(worker.Deployment, 'identity', return_value=identity), \
                    patch.object(worker.Deployment, 'snapshot', side_effect=worker.Rejected('PreviousChecksUnavailable')), \
                    patch.object(worker.Deployment, 'container', return_value=None), \
                    patch.object(worker.ProjectDeployment, 'container', return_value={}), \
                    patch.object(worker.Deployment, 'verified_archive', return_value=(Path(directory), SOURCE)), \
                    patch.object(worker.Deployment, 'verify_release') as verify:
                result = deploy.pending_operation()
                self.assertEqual((result['Disposition'], result['Reason']), ('MANUAL REQUIRED', 'RecoveryEvidenceUnavailable'))
                verify.assert_not_called()
                write_backup(backup_id)
                result = deploy.pending_operation()
                self.assertEqual((result['Disposition'], result['Reason'], result['BackupId']),
                                 ('MANUAL REQUIRED', 'OperationCompletionUnknown', backup_id), result)
                second_id = uuid.uuid4().hex
                write_backup(second_id)
                result = deploy.pending_operation()
                self.assertEqual(result['Reason'], 'PendingBackupAmbiguous', result)
                self.assertEqual(set(result['CandidateBackupIds']), {backup_id, second_id})
                request['BackupId'] = backup_id
                result = deploy.pending_operation()
                self.assertEqual(result['Reason'], 'OperationCompletionUnknown', result)
                self.assertTrue(deploy.pending.exists())
                self.assertEqual(verify.call_count, 2)

    @unittest.skipUnless(sys.platform.startswith('linux'), 'requires Linux Unix socket credentials')
    def test_terminal_bootstrap_receives_the_worker_over_the_authenticated_relay(self):
        baseline = dict(Session=uuid.uuid4().hex, Token=uuid.uuid4().hex, Directory='/srv/demo',
                        Project='demo', Service='api', Image='fixture/api:v1', Recovery=True)
        command = worker_file.parent.parent / 'Invoke-QuickDeploy.ps1'
        launcher = command.read_text(encoding='utf-8').split("$bootstrap = @'\n", 1)[1].split("\n'@", 1)[0]
        docker = worker_file.parent.parent / 'Docker' / 'RemoteDocker.py'
        payload = base64.b64encode(gzip.compress(worker.serialized(baseline))).decode()
        envelope = 'x' + base64.b64encode(lzma.compress(docker.read_bytes() + b'\0' + worker_file.read_bytes())).decode()
        with subprocess.Popen([sys.executable, '-I', '-c', launcher, payload], stderr=subprocess.PIPE) as terminal:
            try:
                with patch.object(sys, 'argv', ['fixture', envelope]):
                    reply = worker.session_client(dict(baseline, Action='close', StartingSession=True))
                status = terminal.wait(timeout=5)
                diagnostic = terminal.stderr.read().decode()
                self.assertEqual(status, 0, diagnostic)
                self.assertEqual(reply, {'Status': 'OK', 'Published': False}, diagnostic)
            finally:
                if terminal.poll() is None:
                    terminal.kill()

    def test_transaction_recovers_once_after_health_failure_and_preserves_update_result(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Service='api', Token='fixture', Project='demo',
            Approved=dict(Previous=dict(Type='Update'), Model={}, Rollback=dict(Status='READY'))))
        deploy.published = True
        with patch.object(deploy, 'lock', contextlib.nullcontext), patch.object(deploy, 'affected_services', return_value=['api']), \
                patch.object(deploy, 'apply'), patch.object(deploy, 'verify', return_value={'Health': {'Status': 'FAIL'}}), \
                patch.object(deploy, 'recover', return_value=[{'Service': 'api', 'ImageId': IMAGE_ID}]) as recover:
            result = deploy.transaction()
        self.assertEqual((result['FailureStage'], result['Failure'], result['FailureServices']),
                         ('Health', 'HttpHealthFailed', ['api']))
        self.assertEqual(result['Rollback']['Status'], 'VERIFIED')
        recover.assert_called_once()

    def test_unverified_recovery_preserves_the_first_failure_and_observes(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Service='api', Token='fixture', Project='demo',
            Approved=dict(Previous=dict(Type='Update'), Model={}, Rollback=dict(Status='READY'))))
        deploy.published = True

        def fail_recovery(*_args):
            deploy.recovery_started = True
            raise worker.Rejected('HttpVersionFailed', ['api'])

        with patch.object(deploy, 'lock', contextlib.nullcontext), patch.object(deploy, 'affected_services', return_value=['api']), \
                patch.object(deploy, 'apply', side_effect=worker.Rejected('ComposeUpFailed')), \
                patch.object(deploy, 'recover', side_effect=fail_recovery) as recover, \
                patch.object(deploy, 'observe', return_value={'StoragePending': True}):
            result = deploy.transaction()
        self.assertEqual(result['Failure'], 'ComposeUpFailed')
        self.assertEqual((result['Rollback']['Status'], result['Rollback']['Reason']), ('FAILED', 'HttpVersionFailed'))
        self.assertTrue(result['Observation']['StoragePending'])
        recover.assert_called_once()

    def test_transaction_skips_invalid_backup_and_inspects_after_unconfirmed_apply(self):
        for failure, published, compose_published, expected in [
                ('BackupContentMismatch', False, False, 'SKIPPED'),
                ('StateUnverified', True, False, 'MANUAL REQUIRED'),
                ('ComposeUnconfirmed', True, True, 'MANUAL REQUIRED')]:
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                deploy = worker.Deployment(dict(Directory=directory, Service='api', Token='fixture', Project='demo',
                    Approved=dict(Previous=dict(Type='Update'), Model={}, Rollback=dict(Status='READY'))))
                deploy.published = published
                deploy.compose_published = compose_published
                with patch.object(deploy, 'lock', contextlib.nullcontext), patch.object(deploy, 'affected_services', return_value=['api']), \
                        patch.object(deploy, 'apply', side_effect=worker.Rejected(failure)), patch.object(deploy, 'recover') as recover, \
                        patch.object(deploy, 'observe', return_value={'ActiveFile': 'Approved'}) as inspect:
                    result = deploy.transaction()
                self.assertEqual(result['Rollback']['Status'], expected)
                self.assertEqual(result['ComposePublished'], compose_published)
                recover.assert_not_called()
                self.assertEqual(inspect.call_count, int(published))
                self.assertEqual(result.get('Observation'), {'ActiveFile': 'Approved'} if published else None)

    def test_rollback_readiness_checks_previous_image_id_and_writable_volume_policy(self):
        deploy = worker.Deployment(dict(Directory='/srv/demo', Service='api', Token='fixture', Project='demo'))
        identity = {'Uid': 1, 'Daemon': 'fixture'}
        prior = dict(Type='Update', Model=dict(ServiceHash='prior'), Runtime=dict(ImageId=IMAGE_ID),
                     Release=dict(Identity=identity, Images={'api': IMAGE_ID}))
        candidate = dict(ServiceHash='incoming', ImageId='sha256:' + 'b' * 64)
        with patch.object(deploy, 'local_image', side_effect=worker.Rejected('ImageUnavailable')) as lookup:
            plan = deploy.rollback_plan(identity, prior, candidate)
        lookup.assert_called_once_with(IMAGE_ID, set())
        self.assertEqual((plan['Status'], plan['Blocker'], plan['BlockedServices']),
                         ('MANUAL REQUIRED', 'PreviousImageUnavailable', ['api']))
        prior['Model']['Mounts'] = [dict(Type='volume', ReadOnly=False)]
        self.assertEqual(deploy.rollback_plan(identity, prior, candidate)['Blocker'], 'PersistentDataCompatibilityUnverified')

    def test_finished_unhealthy_or_unverified_release_can_accept_a_fix(self):
        identity = dict(Uid=1, Daemon='fixture')
        with patch.object(os, 'geteuid', return_value=1, create=True):
            deploy = worker.Deployment(dict(Directory='/srv/demo', Service='web', Project='demo', Token='test'))
        old = dict(Type='Update', Model=dict(ServiceHash='old'), Runtime=dict(ImageId=IMAGE_ID))
        candidate = dict(ServiceHash='new', ImageId='sha256:' + 'b' * 64)
        for field, reason in [('NeedsFix', 'PreviousReleaseUnhealthy'), ('Pending', 'PreviousReleaseUnverified')]:
            with self.subTest(field=field), patch.object(deploy, 'check_recovery_images') as images:
                self.assertEqual(deploy.rollback_plan(identity, dict(old, **{field: True}), candidate),
                                 dict(Status='FIX ONLY', Blocker=reason, Services=['web']))
                images.assert_not_called()

    def test_history_discovery_does_not_require_ownership_of_the_placeholder_directory(self):
        request = dict(Action='history_projects', Directory='/', Service='web', Project='discovery', Token='fixture')
        identity = dict(Uid=1000, Daemon='fixture')
        checks = [dict(Status='OK')] * 3
        with patch.object(os, 'geteuid', return_value=identity['Uid'], create=True), \
                patch.object(worker.Deployment, 'directory_checks') as directory, \
                patch.object(worker.docker_diagnostics, 'check_docker', return_value=checks), \
                patch.object(worker.Deployment, 'identity', return_value=identity), \
                patch.object(worker.Deployment, 'managed_projects', return_value=dict(Projects=[])) as projects:
            result = worker.execute(request, io.BytesIO())
            self.assertEqual(result['Status'], 'OK')
            directory.assert_not_called()
            projects.assert_called_once_with(identity)

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux file ownership and project locks')
    def test_saved_history_reopens_by_id_and_checks_archive_and_exact_images(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, HOME=directory):
            request = dict(Directory=directory, Service='web', Project='demo', Token=uuid.uuid4().hex, Recovery=True)
            deploy = worker.Deployment(request)
            deploy.active.write_bytes(SOURCE)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            model = dict(FileHash=worker.digest(SOURCE), Image='demo:v1', Bindings=[])
            record = dict(Project='demo', Directory=directory, FileHash=model['FileHash'], Identity=identity,
                          Images={'web': IMAGE_ID}, Checks={'web': {'HealthPath': '/health'}}, Pins={},
                          Compatibility='initial')
            ids = [uuid.uuid4().hex, uuid.uuid4().hex]
            mask = os.umask(0o077)
            try:
                for release_id in ids:
                    deploy.save_history(dict(Model=model), dict(record, ReleaseId=release_id), SOURCE)
            finally:
                os.umask(mask)
            reopened = worker.Deployment(dict(request, Token=uuid.uuid4().hex))
            entries = reopened.history_entries()
            self.assertEqual([entry['ReleaseId'] for entry in entries], ids[::-1])
            self.assertEqual(entries[0]['Label'], entries[1]['Label'])
            current = dict(Model=model, Runtime=dict(ImageId=IMAGE_ID))
            with patch.object(reopened, 'config', side_effect=lambda data: dict(model)), \
                    patch.object(reopened, 'check_container_names'), \
                    patch.object(reopened, 'local_image', return_value=IMAGE_ID) as image:
                reopened.history_candidate(entries[1], current, identity)
                image.assert_called_once_with(IMAGE_ID, set())
                with self.assertRaisesRegex(worker.Rejected, 'PersistentDataCompatibilityUnverified'):
                    reopened.history_candidate(entries[1], dict(current, Compatibility='migration'), identity)
                image.side_effect = worker.Rejected('ImageUnavailable')
                with self.assertRaisesRegex(worker.Rejected, 'PreviousImageUnavailable'):
                    reopened.history_candidate(entries[1], current, identity)
                payload = Path(directory) / '.devops-cli-backups' / entries[1]['BackupId'] / 'archive'
                (payload / 'manifest.tsv').write_bytes(b'bad')
                with self.assertRaisesRegex(worker.Rejected, 'BackupContentMismatch'):
                    reopened.history_candidate(entries[1], current, identity)
                self.assertEqual(reopened.active.read_bytes(), SOURCE)

    def test_recovery_state_comparison_ignores_docker_mount_order(self):
        container = dict(Id='container', Image=IMAGE_ID, Config=dict(Image='fixture/api:v1', Labels={}),
                         State=dict(Status='running', StartedAt='before'), Mounts=[{'Destination': '/a'}, {'Destination': '/b'}])
        before = worker.Deployment.recovery_runtime({'api': container})
        container['Mounts'].reverse()
        self.assertEqual(worker.Deployment.recovery_runtime({'api': container}), before)
        container['State']['StartedAt'] = 'after'
        self.assertNotEqual(worker.Deployment.recovery_runtime({'api': container}), before)

    @unittest.skipUnless(sys.platform == 'linux', 'requires a real project lock and private archive')
    def test_rollback_supersedes_a_pending_marker_without_a_completion_receipt(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, HOME=directory):
            target = Path(directory) / 'project'
            target.mkdir(mode=0o700)
            request = dict(Action='history_inspect', Directory=str(target), Service='web', Project='demo',
                           Token=uuid.uuid4().hex, Recovery=True)
            deploy = worker.Deployment(request)
            identity = dict(Uid=deploy.uid, Daemon='fixture')
            newer = SOURCE.replace(b'v1', b'v2')
            older_id = uuid.uuid4().hex
            newer_id = uuid.uuid4().hex
            previous_token = uuid.uuid4().hex
            old_model = dict(FileHash=worker.digest(SOURCE), Image='demo:v1', Bindings=[], ServiceHash='old')
            new_model = dict(FileHash=worker.digest(newer), Image='demo:v2', Bindings=[], ServiceHash='new')
            checks = {'web': {'HealthPath': '/health'}}
            record = dict(Project='demo', Directory=str(target), FileHash=old_model['FileHash'], Identity=identity,
                          Images={'web': IMAGE_ID}, Checks=checks, Pins={}, Compatibility='initial', ReleaseId=older_id)
            deploy.active.write_bytes(SOURCE)
            deploy.save_history(dict(Model=old_model), record, SOURCE)
            deploy.record_release(new_model, identity, checks, {'web': 'sha256:' + 'b' * 64}, {}, newer_id, 'initial')
            deploy.active.write_bytes(newer)
            # The new file was published, but the old container is still the only project container.
            deploy.pending.write_text(previous_token)
            labels = {f'com.docker.compose.{key}': value for key, value in dict(
                project='demo', service='web', oneoff='False').items()}
            labels.update({'com.docker.compose.project.working_dir': str(target),
                           'com.docker.compose.project.config_files': str(deploy.active),
                           'com.docker.compose.config-hash': 'old'})
            container = dict(Id='old-container', Image=IMAGE_ID, Config=dict(Image='demo:v1', Labels=labels),
                             State=dict(Status='running', StartedAt='before'), Mounts=[],
                             NetworkSettings=dict(Ports={}, Networks={'demo_default': {}}))

            def verify_restore(instance, previous, model, actual_identity, names, data, rows, containers):
                self.assertEqual((data, names, actual_identity), (SOURCE, ['web'], identity))
                journal = json.loads((instance.stage / 'pending.json').read_bytes())
                self.assertEqual(journal['SupersedesPending'], previous_token)
                self.assertEqual(instance.pending.read_text(), request['Token'])
                archive = Path(directory) / '.devops-cli-backups' / request['Token'] / 'archive/files'
                self.assertEqual((archive / instance.active.relative_to('/')).read_bytes(), newer)
                instance.active.write_bytes(data)
                instance.pending.unlink()
                return [dict(Service='web', ImageId=previous['Release']['Images']['web'])]

            with patch.object(worker.Deployment, 'identity', return_value=identity), \
                    patch.object(worker.Deployment, 'config', side_effect=lambda data: dict(old_model if data == SOURCE else new_model)), \
                    patch.object(worker.Deployment, 'container', return_value=container), \
                    patch.object(worker.Deployment, 'local_image', return_value=IMAGE_ID), \
                    patch.object(worker.Deployment, 'pinned_config', side_effect=lambda data, model, pins: (data, model)), \
                    patch.object(worker.Deployment, 'docker', side_effect=[b'', b'demo_default\n', b'demo_default\n',
                        b'{"com.docker.compose.project":"demo","com.docker.compose.network":"default"}'] * 4), \
                    patch.object(worker.Deployment, 'check_container_names'), \
                    patch.object(worker.Deployment, 'restore_release', autospec=True, side_effect=verify_restore) as restore:
                with self.assertRaisesRegex(worker.Rejected, 'OperationCompletionUnknown'):
                    deploy.finished_operation()
                with deploy.lock():
                    blocked = worker.Deployment(request)
                    with self.assertRaisesRegex(worker.Rejected, 'DeploymentBusy'):
                        blocked.historical_operation(identity)
                history = deploy.historical_operation(identity)
                self.assertTrue(history['PreviousCompletionUnconfirmed'])
                self.assertFalse(history['CanVerify'])
                self.assertTrue(history['Releases'][0]['Available'])
                request['ReleaseId'] = older_id
                plan = deploy.historical_operation(identity)
                self.assertEqual(plan['CurrentImages'], {'web': IMAGE_ID})
                self.assertEqual(deploy.pending.read_text(), previous_token)
                restore.assert_not_called()
                request.update(Action='history_apply', Review=plan['Review'])
                result = deploy.historical_operation(identity)
                self.assertEqual(result['Runtime'][0]['ImageId'], IMAGE_ID)
                self.assertFalse(deploy.pending.exists())

    def test_pull_pins_the_registry_digest_and_rejects_a_retargeted_tag(self):
        image = 'fixture/demo:v1'
        registry_digest = 'sha256:' + 'b' * 64
        approved = dict(Identity={'Uid': 1000}, Model=dict(Image=image, ImageId=None))
        request = dict(Directory='/srv/demo', Project='demo', Service='web', Token='fixture',
                       PullImage=image, Approved=approved)
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(request)
        with patch.multiple(deploy, check_previous=lambda: None, identity=lambda: approved['Identity']), \
                patch.object(deploy, 'docker', return_value=f'Digest: {registry_digest}\n'.encode()) as docker:
            with patch.object(deploy, 'local_image', side_effect=[worker.Rejected('ImageUnavailable'), IMAGE_ID, IMAGE_ID]) as lookup:
                self.assertEqual(deploy.pull_image(), {'ImageId': IMAGE_ID})
                self.assertEqual([call.args[0] for call in lookup.call_args_list],
                                 [image, 'fixture/demo@' + registry_digest, image])
            docker.assert_called_once_with('pull', '--', image, seconds=300, code='ImagePullFailed')
            with patch.object(deploy, 'local_image', side_effect=[worker.Rejected('ImageUnavailable'), IMAGE_ID, registry_digest]):
                with self.assertRaisesRegex(worker.Rejected, 'PulledImageMismatch'):
                    deploy.pull_image()

    def test_project_image_lookup_and_topology(self):
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(dict(Directory='/srv/demo', Project='demo', Service='front', Token='fixture'))
        rows = [dict(Service=name, Image='fixture/shared:v1', Bindings=[], Dependencies={}) for name in ('front', 'back')]
        model = dict(Services=rows)
        with patch.object(deploy, 'local_image', side_effect=worker.Rejected('ImageUnavailable')) as lookup:
            deploy.resolve_images(model, allow_missing=True)
            lookup.assert_called_once_with('fixture/shared:v1')
            self.assertTrue(all(row['ImageStatus'] == 'ImageUnavailable' for row in rows))
        with patch.object(deploy, 'local_image', side_effect=worker.Rejected('DaemonConnectionFailed')):
            with self.assertRaisesRegex(worker.Rejected, 'DaemonConnectionFailed'):
                deploy.resolve_images(model, allow_missing=True)
        with self.assertRaisesRegex(worker.Rejected, 'ServiceRemovalBlocked') as failure:
            deploy.check_topology({'Model': model}, dict(Services=rows[:1]))
        self.assertEqual(failure.exception.changed, ['back'])
        old = copy.deepcopy(model)
        old['Services'][0]['Bindings'] = [dict(Port=8000, HostIP='127.0.0.1')]
        rows[1]['Bindings'] = old['Services'][0]['Bindings']
        with self.assertRaisesRegex(worker.Rejected, 'UpdateAddressChanged'):
            deploy.check_topology({'Model': old}, model)

    def test_project_verification_keeps_individual_results_and_checks_unchanged_container(self):
        model = dict(FileHash=worker.digest(SOURCE), Services=[])
        previous = dict(Model={'Services': []}, Runtime={})
        checks, containers = [], {}
        for name in ('front', 'back'):
            row = dict(Service=name, ConfigDigest=name, Image='fixture/'+name+':v1', ImageId=IMAGE_ID, Bindings=[])
            model['Services'].append(row)
            previous['Model']['Services'].append(row.copy())
            previous['Runtime'][name] = dict(Container=name, ImageId=IMAGE_ID, StartedAt='then')
            checks.append(dict(Service=name))
            containers[name] = dict(State={})
        request = dict(Directory='/srv/demo', Service='front', Token='fixture', Project='demo', ProjectServices=checks,
                       Approved=dict(Model=model, Previous=previous, Identity={'Uid':1000}))
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(request)
        def running(_, container, row, image):
            return previous['Runtime'][row['Service']].copy() | (
                {'Container':'replaced'} if row['Service'] == 'back' else {})
        with patch.multiple(deploy, lock=contextlib.nullcontext, container=lambda: containers,
                            identity=lambda: {'Uid':1000}, file_bytes=lambda _: SOURCE), patch.object(worker.Deployment, 'running', running):
            front, back = deploy.verify()['Services']
            self.assertEqual((front['Status'], front['Container'], front['Health']), ('PASS', 'front', None))
            self.assertEqual((back['Status'], back['Reason']), ('FAIL', 'UnchangedContainerReplaced'))

    def test_project_update_checks_previous_archive_and_every_image_before_one_compose_up(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(os, 'geteuid', return_value=1000, create=True):
            directory = Path(temp, 'target')
            old, new = b'previous remote configuration', b'reviewed project'
            rows = [dict(Service=name, Image='fixture/'+name+':v1') for name in ('front','api')]
            model = dict(Image=rows[0]['Image'], Services=rows, FileHash=worker.digest(new), Bindings=[])
            previous = dict(Type='Update', Model=dict(FileHash=worker.digest(old), Bindings=[]))
            approved = dict(Model=copy.deepcopy(model), Previous=previous, Identity=dict(Uid=1000))
            deploy = worker.ProjectDeployment(dict(Directory=str(directory), Service='front', Project='demo', Token='fixture',
                Approved=approved, Image=model['Image'], ProjectServices=rows, BackupId='test'))
            deploy.env['HOME'] = temp
            deploy.stage.mkdir(parents=True)
            deploy.active.write_bytes(old)
            deploy.staged.write_bytes(new)
            archived = Path(temp,'.devops-cli-backups/test/archive/files') / deploy.active.relative_to(deploy.active.anchor)
            archived.parent.mkdir(parents=True)
            with patch.multiple(deploy, lock=contextlib.nullcontext, identity=lambda: approved['Identity'],
                                file_bytes=Path.read_bytes, check_previous=lambda **_: None,
                                config=lambda *_: copy.deepcopy(model)), patch.object(deploy,'compose') as compose:
                with patch.object(deploy, 'local_image', return_value=IMAGE_ID):
                    deploy.resolve_images(approved['Model'], False)
                archived.write_bytes(new)
                with self.assertRaisesRegex(worker.Rejected,'BackupContentMismatch'):
                    deploy.apply()
                archived.write_bytes(old)
                with patch.object(deploy, 'local_image', side_effect=[IMAGE_ID,'sha256:'+'c'*64]):
                    with self.assertRaisesRegex(worker.Rejected,'EffectivePlanChanged'):
                        deploy.apply()
                self.assertEqual(deploy.active.read_bytes(), old)
                compose.assert_not_called()
                with patch.object(deploy, 'local_image', return_value=IMAGE_ID):
                    deploy.apply()
                compose.assert_called_once_with(deploy.active,'up','--detach','--no-build','--pull','never',
                                                seconds=90,code='ComposeUpFailed')
                self.assertEqual(deploy.active.read_bytes(), new)
                self.assertEqual(archived.read_bytes(), old)

    @unittest.skipUnless(os.name == 'nt' and os.getenv('DEVOPS_T25_COMPOSE'), 'requires Windows Compose discovery')
    def test_project_release_hashes_and_storage_discovery(self):
        spec = importlib.util.spec_from_file_location('reader', worker_file.with_name('ResolveQuickDeployCompose.py'))
        reader = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reader)
        fixture = Path(__file__).resolve().parents[2] / 'fixtures' / 't25c'
        releases = []
        for version in ('v1','v2'):
            result = reader.resolve(fixture / f'compose-{version}.yaml', 'demo')
            data = base64.b64decode(result['Runtime'])
            with patch.object(os, 'geteuid', return_value=1000, create=True):
                deploy = worker.ProjectDeployment(dict(Directory=str(fixture), Project='demo', Service='web', Token='test',
                                                        ProjectServices=result['Services']))
            def compose(source, *args, data, code):
                return subprocess.run(['docker', 'compose', '-p', 'demo', '-f', source, *args], input=data,
                                      capture_output=True, check=True, timeout=15).stdout
            with patch.object(deploy, 'compose', compose):
                model = deploy.config(data, 'fixture/web:v1')
            releases.append({row['Service']: row for row in model['Services']})
        self.assertEqual(releases[0]['web'], releases[1]['web'])
        self.assertNotEqual(releases[0]['api']['ServiceHash'], releases[1]['api']['ServiceHash'])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'compose.yaml'
            path.write_text('services: {app: {image: fixture/app:v1, volumes: [data:/data], ports: ["8080:80"]}}\nvolumes: {data: {}}')
            runtime = json.loads(base64.b64decode(reader.resolve(path, 'demo')['Runtime']))
            self.assertEqual(runtime['volumes'], {'data': {}})
            path.write_text(path.read_text().replace('data: {}', 'data: {name: other}'))
            with self.assertRaisesRegex(reader.Rejected, 'UnsupportedVolumeDefinition'):
                reader.resolve(path, 'demo')
            base = ('services:\n  api:\n    image: fixture/api:v1\n  front:\n'
                    '    image: fixture/front:v1\n')
            path.write_text(base + '    profiles: [optional]\n')
            with self.assertRaisesRegex(ValueError, 'front.profiles'):
                reader.resolve(path, 'demo')
            path.write_text(base + '    depends_on: [api]\n')
            resolved = reader.resolve(path, 'demo')
            service = json.loads(base64.b64decode(resolved['Runtime']))['services']['front']
            self.assertEqual(service['depends_on']['api']['condition'], 'service_started')
            path.write_text(base + '    depends_on: {api: {condition: service_completed_successfully}}\n')
            self.assertIn('front.depends_on.api', reader.resolve(path, 'demo')['Blockers'][0])

    @unittest.skipUnless(os.name == 'posix', 'requires Ubuntu filesystem semantics')
    def test_bind_rejects_links_special_files_and_conflicting_destinations(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'assets').mkdir()
            (root / 'private').write_bytes(b'outside assets')
            (root / 'assets/link').symlink_to(root / 'private')
            with self.assertRaisesRegex(worker.Rejected, 'UnsafeBindPath'):
                worker.bind_tree(root, 'assets')
            (root / 'assets/link').unlink()
            os.mkfifo(root / 'assets/pipe')
            with self.assertRaisesRegex(worker.Rejected, 'UnsafeBindPath'):
                worker.bind_tree(root, 'assets')
            os.unlink(root / 'assets/pipe')
            mount = dict(Type='bind', Source='assets', Target='/assets', ReadOnly=True)
            request = dict(Directory=folder, Project='demo', Service='web', Token='test',
                           BindInputs={'assets': worker.bind_tree(root, 'assets')})
            deploy = worker.ProjectDeployment(request)
            model = dict(Services=[dict(Service='web', Mounts=[mount])])
            with self.assertRaisesRegex(worker.Rejected, 'BindDestinationConflict'):
                deploy.plan_storage(dict(Type='Update', Model={}), model)
            request['BindInputs']['assets']['Kind'] = 'File'
            with self.assertRaisesRegex(worker.Rejected, 'BindSourceTypeChanged'):
                deploy.plan_storage(dict(Type='Update', Model={}, BindState={'assets': {'Kind': 'Directory'}}), model)

    @unittest.skipUnless(os.name == 'posix', 'requires Ubuntu filesystem semantics')
    def test_bind_backup_and_stage_validation_keep_active_files_and_preserve_empty_directories(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            project = worker.ProjectDeployment(dict(Directory=str(home / 'app'), Project='demo', Service='web',
                                                    Token='test', BackupId='b' * 32))
            project.env['HOME'] = folder
            archive = home / '.devops-cli-backups' / ('b' * 32)
            archive.parent.mkdir(mode=0o700)
            archive.mkdir(mode=0o700)
            old = project.directory / 'public files'
            old.mkdir(parents=True)
            (old / 'empty').mkdir()
            (old / 'index').write_bytes(b'previous')
            reviewed = home / 'reviewed'
            new = reviewed / old.name
            new.mkdir(parents=True)
            (new / 'index').write_bytes(b'candidate')
            plan = {old.name: dict(Action='Replace', **worker.bind_tree(reviewed, old.name))}
            previous = dict(BindState={old.name: worker.bind_tree(project.directory, old.name, project.uid, stamps=True)})
            model = dict(BindPlan=plan)
            project.request['Approved'] = dict(Model=model, Previous=previous)
            with patch.object(project, 'check_previous'):
                project.backup_binds()
            saved = archive / 'binds' / old.name
            self.assertTrue((saved / 'empty').is_dir())
            self.assertEqual((saved / 'index').read_bytes(), b'previous')
            (saved / 'index').write_bytes(b'bad backup')
            with self.assertRaisesRegex(worker.Rejected, 'BackupContentMismatch'):
                project.prepare_storage(model, previous)
            self.assertEqual((old / 'index').read_bytes(), b'previous')
            (saved / 'index').write_bytes(b'previous')
            project.stage.mkdir(mode=0o700)
            with tarfile.open(project.stage / 'binds.tar', 'w') as staged:
                staged.add(new, arcname=old.name)
            changes = project.prepare_storage(model, previous)
            project.promote_binds(changes)
            self.assertEqual((old / 'index').read_bytes(), b'candidate')
            self.assertEqual((saved / 'index').read_bytes(), b'previous')

    def test_named_volume_identity_and_attachment_are_required_before_reuse(self):
        name = 'demo_data'
        volume = dict(Name=name, Driver='local', Scope='local', Mountpoint='/var/lib/docker/volumes/demo_data/_data',
                      CreatedAt='2026-12-07T00:00:00Z', Options=None,
                      Labels={'com.docker.compose.project': 'demo', 'com.docker.compose.volume': 'data'})
        mount = dict(Type='volume', Source=name, Target='/data', ReadOnly=False)
        model = dict(Volumes={'data': name}, Services=[dict(Service='web', Mounts=[mount])])
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            project = worker.ProjectDeployment(dict(Directory='/srv/demo', Project='demo', Service='web', Token='test'))
        with patch.object(project, 'docker', side_effect=[json.dumps([volume]).encode(), b'old-id\n',
                                                         json.dumps([volume]).encode(), b'new-id\n']) as docker:
            old = project.volume_state(model, {'web': {'Id': 'old-id'}}, [name])
            current = project.volume_state(model, {'web': {'Id': 'new-id'}}, [name])
            self.assertEqual(old, current)
            with self.assertRaisesRegex(worker.Rejected, 'VolumeIdentityUnverified'):
                project.volume_state(model, {'web': {'Id': 'old-id'}}, [])
            self.assertEqual(docker.call_count, 4)
        with self.assertRaisesRegex(worker.Rejected, 'VolumeTopologyChanged'):
            project.plan_storage(dict(Type='Update', Model=model), dict(Services=[dict(Service='web')]))
        with patch.object(project, 'docker', return_value=(name + '\n').encode()):
            with self.assertRaisesRegex(worker.Rejected, 'UnexpectedVolume'):
                project.plan_storage(dict(Type='First'), model)

    def test_release_config_adds_nocopy_only_for_volume_reuse(self):
        volume = dict(type='volume', source='data', target='/data', read_only=True)
        bind = dict(type='bind', source='./server.js', target='/server.js', read_only=True,
                    bind={'create_host_path': False})
        data = worker.serialized(dict(services={'web': {'volumes': [volume, bind]}}, volumes={'data': {}}))
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(dict(Directory='/srv/demo', Project='demo', Service='web', Token='test',
                                                    ProjectServices=[{'Service': 'web'}], Image='fixture/demo:v1'))
        with patch.object(deploy, 'config', side_effect=lambda config, *_args, **_kwargs: {'FileHash': worker.digest(config)}) as config:
            first, model = deploy.release_config(data, {'Type': 'First'})
            self.assertEqual(first, data)
            self.assertNotIn('InputHash', model)
            config.assert_called_once_with(data, 'fixture/demo:v1')

            update, model = deploy.release_config(data, {'Type': 'Update', 'Model': {'Volumes': {'data': 'demo_data'}}})
            self.assertEqual(json.loads(update)['services']['web']['volumes'], [dict(volume, volume={'nocopy': True}), bind])
            self.assertEqual(model, {'FileHash': worker.digest(update), 'InputHash': worker.digest(data)})
            config.assert_called_with(update, 'fixture/demo:v1', volume_nocopy={'data'})

    def test_new_service_can_add_a_named_volume_but_cannot_take_over_existing_storage(self):
        request = dict(Directory='/srv/demo', Project='demo', Service='web', Token='test', ProjectServices=[{'Service': 'web'}])
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(request)
        previous = dict(Type='Update', Model=dict(Services=[dict(Service='web', Dependencies={}, Bindings=[])]))
        db = dict(Service='db', Bindings=[], Dependencies={},
                  Mounts=[dict(Type='volume', Source='demo_data', Target='/data', ReadOnly=False)])
        required = {'condition': 'service_healthy', 'required': True}
        web = dict(Service='web', Dependencies={'db': required}, Bindings=[])
        model = dict(Volumes={'data': 'demo_data'}, Services=[web, db])
        with patch.object(deploy, 'docker', return_value=b''):
            deploy.check_topology(previous, model)
            deploy.plan_storage(previous, model)
        with patch.object(deploy, 'docker', return_value=b'demo_data\n'):
            with self.assertRaisesRegex(worker.Rejected, 'UnexpectedVolume'):
                deploy.plan_storage(previous, model)
        web['Mounts'] = db['Mounts']
        with self.assertRaisesRegex(worker.Rejected, 'VolumeTopologyChanged'):
            deploy.plan_storage(previous, model)

    def test_image_declared_volumes_must_be_covered_for_every_consumer(self):
        image = 'fixture/db:v1'
        request = dict(Directory='/srv/demo', Project='demo', Service='db', Token='test')
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(request)
        consumer = dict(Image=image, Mounts=[dict(Type='volume', Target='/data')])
        inspection = worker.serialized(dict(Id=IMAGE_ID, Config=dict(Volumes={'/data': {}})))
        with patch.object(deploy, 'docker', return_value=inspection):
            self.assertEqual(deploy.image_for_model(image, dict(Services=[consumer])), IMAGE_ID)
            with self.assertRaisesRegex(worker.Rejected, 'ImageDeclaresVolumes'):
                deploy.image_for_model(image, dict(Services=[consumer, dict(Image=image)]))

    def test_fixed_container_names_cannot_be_adopted_or_renamed(self):
        request = dict(Directory='/srv/demo', Project='demo', Service='web', Token='test')
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(request)
        model = dict(ContainerName='demo.web')
        previous = dict(Type='Update', Model=model, Runtime={'Container': 'id'})
        with patch.object(deploy, 'docker', return_value=b'id\n') as docker:
            deploy.check_container_names(previous, model)
            docker.assert_called_with('container', 'ls', '-aq', '--no-trunc', '--filter', r'name=^/demo\.web$')
            with self.assertRaisesRegex(worker.Rejected, 'ContainerNameConflict'):
                deploy.check_container_names(dict(Type='First'), model)
        with self.assertRaisesRegex(worker.Rejected, 'ContainerNameChangeBlocked'):
            deploy.check_container_names(previous, dict(ContainerName='demo.new'))

    def test_failed_http_probe_does_not_leave_a_storage_lock_after_mounts_are_verified(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(os, 'geteuid', return_value=1000, create=True):
            mount = dict(Type='volume', Source='demo_data', Target='/data', ReadOnly=False)
            row = dict(Service='web', ConfigDigest='config', Image='fixture/demo:v1', ImageId=IMAGE_ID,
                       Port=8080, Bindings=[{}], Mounts=[mount])
            request = dict(Directory=folder, Project='demo', Service='web', Token='token',
                           ProjectServices=[dict(Service='web', HealthPath='/')],
                           Approved=dict(Identity={'Uid': 1000}, Previous={'Type': 'First'},
                                         Model=dict(FileHash=worker.digest(SOURCE), Services=[row], Volumes={'data': 'demo_data'})))
            deploy = worker.ProjectDeployment(request)
            deploy.pending.write_text('token')
            deploy.active.write_bytes(SOURCE)
            with patch.multiple(deploy, lock=contextlib.nullcontext, identity=lambda: {'Uid': 1000},
                                file_bytes=Path.read_bytes, container=lambda: {'web': {'State': {}}}), \
                    patch.object(deploy, 'verify_storage', return_value={'VolumeState': {}}), \
                    patch.object(worker, 'probe', return_value={'Status': 'FAIL', 'HttpStatus': 404}), \
                    patch.object(worker.Deployment, 'running', return_value={'Container': 'app', 'ImageId': IMAGE_ID, 'StartedAt': 'time'}):
                result = deploy.verify()
                self.assertEqual(result['Services'][0]['Reason'], 'HttpHealthFailed')
                self.assertTrue(result['StorageVerified'])
                self.assertFalse(deploy.pending.exists())

    @unittest.skipUnless(os.name == 'posix' and os.getenv('DEVOPS_T25D_LIVE'), 'requires disposable Ubuntu Docker')
    def test_live_bind_updates_and_named_volume_persistence(self):
        import runpy
        import socket

        reader = runpy.run_path(str(worker_file.with_name('ResolveQuickDeployCompose.py')))
        backup = (worker_file.parent.parent / 'Backup' / 'RemoteBackup.sh').read_text(encoding='utf-8')
        demo = (Path(__file__).resolve().parents[2] / 'fixtures' / 't25c' / 'server.js').read_bytes()
        docker = ['docker', '--host', 'unix:///var/run/docker.sock']
        image = os.environ['DEVOPS_T25D_IMAGE']
        image_v2 = os.environ['DEVOPS_T25D_IMAGE_V2']
        postgres = os.environ.get('DEVOPS_QUICK_DEPLOY_POSTGRES_IMAGE')
        self.assertNotEqual(subprocess.check_output([*docker, 'image', 'inspect', '-f', '{{.Id}}', image]),
                            subprocess.check_output([*docker, 'image', 'inspect', '-f', '{{.Id}}', image_v2]))
        stamp = uuid.uuid4().hex[:10]
        with tempfile.TemporaryDirectory(prefix='t25d-live-', dir=Path.home()) as directory:
            home = Path(directory)
            project_dir = home / 'release files'
            project_dir.mkdir()
            previous_mask = os.umask(0o077)
            self.addCleanup(os.umask, previous_mask)
            with patch.dict(os.environ, HOME=directory):
                def release(project, services, volumes=None, health=None, expected=None, rollback=False, manual=False):
                    target = home / (project + ' target')
                    candidate = project_dir / 'release.yaml'
                    candidate.write_text(json.dumps(dict(services=services, **({'volumes': volumes} if volumes else {}))))
                    model = reader['resolve'](candidate, project)
                    data = base64.b64decode(model['Runtime'])
                    specs = [dict(Service=name, Image=settings['image'], **({'DockerHealthOnly': True} if name == 'db' else {}))
                             for name, settings in services.items()]
                    if health:
                        specs[0].update(HealthPath='/health', ProbePort=health, VersionPath='/version',
                                        VersionHash=worker.digest(expected))
                    request = dict(Directory=str(target), Project=project, Service=specs[0]['Service'], Image=specs[0]['Image'],
                                   Token=uuid.uuid4().hex, ProjectServices=specs, BindInputs=model['BindInputs'], Length=len(data),
                                   Recovery=True, ManualRecovery=manual)

                    def run(action):
                        request['Action'] = action
                        result = worker.execute(request, io.BytesIO(data))
                        self.assertEqual(result['Status'], 'OK', (action, result))
                        return result

                    checked = run('inspect')
                    request['Approved'] = {key: checked[key] for key in ('Identity', 'Previous', 'Model', 'Rollback')}
                    archive = None
                    if checked['Previous']['Type'] == 'Update':
                        request['BackupId'] = uuid.uuid4().hex
                        active = target / 'compose.yaml'
                        for op in ('Create', 'Verify'):
                            args = [request['BackupId'], '', ''] + ([str(active)] if op == 'Create' else [])
                            result = subprocess.check_output(['bash', '-c', backup, 't23b', op, *args])
                            self.assertIn(b'DEVOPS_BACKUP RESULT U3VjY2Vzcw==', result)
                        archive = home / '.devops-cli-backups' / request['BackupId']
                        if any(item['Action'] == 'Replace' for item in checked['Model'].get('BindPlan', {}).values()):
                            run('backup_binds')
                    run('prepare')
                    stage = target / ('.devops-quick-' + request['Token'])
                    (stage / 'compose.yaml').write_bytes(data)
                    if model['BindInputs']:
                        packed = str(stage / 'binds.tar')
                        self.assertEqual(reader['bind_inputs'](candidate, model['BindInputs'], packed), model['BindInputs'])
                    applied = run('apply')
                    if rollback:
                        self.assertEqual(checked['Rollback']['Status'], 'READY', checked['Rollback'])
                        self.assertEqual(applied.get('Failure'), 'HttpHealthFailed', applied)
                        self.assertEqual(applied['Rollback']['Status'], 'VERIFIED', applied)
                        run('cleanup')
                        return applied['Rollback']['Runtime'], archive, target
                    verified = applied['Verification']
                    self.assertEqual({row['Status'] for row in verified['Services']}, {'PASS'}, verified)
                    run('cleanup')
                    return {row['Service']: row['Container'] for row in verified['Services']}, archive, data, verified.get('Storage', [])

                bind_project, volume_project = 't25d-bind-' + stamp, 't25d-volume-' + stamp
                recovery_project = 't26-restore-' + stamp
                db_project = 'quick-deploy-db-' + stamp
                try:
                    with socket.socket() as listener:
                        listener.bind(('127.0.0.1', 0))
                        port = listener.getsockname()[1]
                    server = project_dir / 'server.js'
                    assets = project_dir / 'demo assets'
                    assets.mkdir()
                    (assets / 'empty').mkdir()
                    message = assets / 'message.txt'
                    first_bytes = demo.replace(b'`${process.env.SERVICE}-${process.env.RELEASE}`', b"'v1'")
                    server.write_bytes(first_bytes)
                    message.write_text('previous')
                    bind_services = {'web': dict(image=image, working_dir='/app', command=['node', 'server.js'],
                                      ports=[f'127.0.0.1:{port}:3000'], volumes=['./server.js:/app/server.js:ro',
                                      dict(type='bind', source='./demo assets', target='/app/assets', read_only=True)]),
                                     'peer': dict(image=image, command=['sleep', '300'])}
                    a, _, previous_compose, _ = release(bind_project, bind_services, health=port, expected=b'v1')
                    server.write_bytes(first_bytes.replace(b"'v1'", b"'v2-' + require('node:fs').readFileSync('/app/assets/message.txt', 'utf8')"))
                    message.write_text('new')
                    b, archive, _, mounts = release(bind_project, bind_services, health=port, expected=b'v2-new')
                    self.assertNotEqual(a['web'], b['web'])
                    self.assertEqual(a['peer'], b['peer'])
                    self.assertTrue(all(mount['ReadOnly'] for mount in mounts))
                    write = subprocess.run([*docker, 'exec', b['web'], 'sh', '-c',
                                            '! touch /app/assets/new && ! touch /app/server.js'], capture_output=True)
                    self.assertEqual(write.returncode, 0, write.stderr)
                    self.assertIn(b'Read-only file system', write.stderr)
                    self.assertEqual((archive / 'binds/server.js').read_bytes(), first_bytes)
                    self.assertEqual((archive / 'binds/demo assets/message.txt').read_text(), 'previous')
                    self.assertTrue((archive / 'binds/demo assets/empty').is_dir())
                    self.assertEqual(next((archive / 'archive/files').rglob('compose.yaml')).read_bytes(), previous_compose)
                    c, _, _, _ = release(bind_project, bind_services, health=port, expected=b'v2-new')
                    self.assertEqual(b, c)

                    server.write_bytes(first_bytes)
                    message.write_text('recovery baseline')
                    with socket.socket() as listener:
                        listener.bind(('127.0.0.1', 0))
                        port = listener.getsockname()[1]
                    bind_services['web']['ports'] = [f'127.0.0.1:{port}:3000']
                    bind_services['web']['volumes'].append('empty:/t25d-empty:ro')
                    first, _, previous_compose, _ = release(recovery_project, bind_services, {'empty': {}}, health=port, expected=b'v1')
                    named = recovery_project + '_empty'
                    identity = subprocess.check_output([*docker, 'volume', 'inspect', named])
                    previous_image = subprocess.check_output([*docker, 'inspect', '-f', '{{.Image}}', first['web']]).decode().strip()
                    server.write_bytes(first_bytes.replace(b"response.end('ok')", b"response.writeHead(503).end('unhealthy')"))
                    message.write_text('failed update')
                    bind_services['web']['image'] = image_v2
                    recovered, archive, target = release(recovery_project, bind_services, {'empty': {}}, health=port,
                                                         expected=b'v2', rollback=True)
                    runtime = {row['Service']: row for row in recovered}
                    self.assertEqual(runtime['peer']['Container'], first['peer'])
                    self.assertEqual(runtime['web']['ImageId'], previous_image)
                    self.assertEqual((target / 'compose.yaml').read_bytes(), previous_compose)
                    self.assertEqual((target / 'server.js').read_bytes(), first_bytes)
                    self.assertEqual((target / 'demo assets/message.txt').read_text(), 'recovery baseline')
                    self.assertTrue((target / 'demo assets/empty').is_dir())
                    self.assertEqual(subprocess.check_output([*docker, 'volume', 'inspect', named]), identity)
                    self.assertEqual(subprocess.check_output([*docker, 'exec', runtime['web']['Container'], 'ls', '-A', '/t25d-empty']), b'')
                    self.assertEqual(worker.probe('/version', port, worker.digest(b'v1'))['Status'], 'PASS')
                    self.assertTrue((archive / 'recovery.json').is_file())

                    volume_services = {'app': dict(image=image, command=['sleep', '300'],
                                                   volumes=['data:/data', 'empty:/t25d-empty:ro']),
                                       'peer': dict(image=image, command=['sleep', '300'])}
                    volumes = {'data': {}, 'empty': {}}
                    names = [volume_project + suffix for suffix in ('_data', '_empty')]
                    seed = subprocess.check_output([*docker, 'run', '--rm', '--network', 'none', '--entrypoint', 'cat',
                                                    image_v2, '/t25d-empty/seed.txt'])
                    self.assertEqual(seed, b'image seed\n')
                    a, _, first_compose, _ = release(volume_project, volume_services, volumes)
                    identity = subprocess.check_output([*docker, 'volume', 'inspect', *names])
                    self.assertEqual(subprocess.check_output([*docker, 'exec', a['app'], 'ls', '-A', '/t25d-empty']), b'')
                    first_mounts = json.loads(first_compose)['services']['app']['volumes']
                    self.assertTrue(all(not mount.get('volume', {}).get('nocopy') for mount in first_mounts))
                    subprocess.check_call([*docker, 'exec', a['app'], 'sh', '-c', 'printf T25d-persisted >/data/fixture'])
                    volume_services['app']['image'] = image_v2
                    b, archive, _, verified = release(volume_project, volume_services, volumes, manual=True)
                    self.assertNotEqual(a['app'], b['app'])
                    self.assertEqual(a['peer'], b['peer'])
                    self.assertEqual(subprocess.check_output([*docker, 'volume', 'inspect', *names]), identity)
                    self.assertEqual(subprocess.check_output([*docker, 'exec', b['app'], 'cat', '/data/fixture']), b'T25d-persisted')
                    self.assertEqual(subprocess.check_output([*docker, 'exec', b['app'], 'ls', '-A', '/t25d-empty']), b'')
                    self.assertEqual({item['Action'] for item in verified}, {'Reused and verified'})
                    actual = json.loads(subprocess.check_output([*docker, 'inspect', '-f', '{{json .HostConfig.Mounts}}', b['app']]))
                    self.assertEqual({(mount['Source'], mount['Target'], mount.get('ReadOnly', False)) for mount in actual},
                                     {(names[0], '/data', False), (names[1], '/t25d-empty', True)})
                    self.assertTrue(all(mount['VolumeOptions']['NoCopy'] for mount in actual))
                    self.assertEqual(next((archive / 'archive/files').rglob('compose.yaml')).read_bytes(), first_compose)

                    if postgres:
                        with socket.socket() as listener:
                            listener.bind(('127.0.0.1', 0))
                            pg_port = listener.getsockname()[1]
                        app = {'api': dict(image=image, command=['sleep', '300']),
                               'peer': dict(image=image, command=['sleep', '300'])}
                        before_db, _, _, _ = release(db_project, app)
                        (project_dir / '.env').write_text('POSTGRES_PASSWORD=disposable-fixture-only\n')
                        app['db'] = dict(image=postgres, container_name=db_project + '-db', shm_size='128m',
                                         environment={'POSTGRES_PASSWORD': '${POSTGRES_PASSWORD}'},
                                         ports=[f'127.0.0.1:{pg_port}:5432'], volumes=['data:/var/lib/postgresql/data'],
                                         healthcheck=dict(test=['CMD', 'pg_isready', '-h', '127.0.0.1', '-U', 'postgres'],
                                                          interval='1s', timeout='2s', retries=20))
                        app['api'].update(image=image_v2, depends_on={'db': {'condition': 'service_healthy'}})
                        after_add, _, _, storage = release(db_project, app, {'data': {}}, manual=True)
                        self.assertEqual(after_add['peer'], before_db['peer'])
                        self.assertNotEqual(after_add['api'], before_db['api'])
                        self.assertEqual(storage[0]['Action'], 'Verified')
                        cid = after_add['db']
                        shared = subprocess.check_output([*docker, 'inspect', '-f', '{{.HostConfig.ShmSize}} {{.Name}}', cid])
                        self.assertEqual(shared.decode().strip(), f'134217728 /{db_project}-db')
                        query = [*docker, 'exec', cid, 'psql', '-U', 'postgres', '-Atc']
                        subprocess.check_output([*query, "CREATE TABLE fixture (value text); INSERT INTO fixture VALUES ('retained');"])
                        volume_name = db_project + '_data'
                        db_identity = subprocess.check_output([*docker, 'volume', 'inspect', volume_name])
                        app['api']['image'] = image
                        after_update, _, _, storage = release(db_project, app, {'data': {}}, manual=True)
                        self.assertEqual(after_update['peer'], before_db['peer'])
                        self.assertNotEqual(after_update['api'], after_add['api'])
                        query[len(docker) + 1] = after_update['db']
                        self.assertEqual(subprocess.check_output([*query, 'SELECT value FROM fixture;']), b'retained\n')
                        self.assertEqual(subprocess.check_output([*docker, 'volume', 'inspect', volume_name]), db_identity)
                        self.assertEqual(storage[0]['Action'], 'Reused and verified')
                finally:
                    for project in (bind_project, volume_project, recovery_project, db_project):
                        filter_arg = 'label=com.docker.compose.project=' + project
                        for resource in ('container', 'network'):
                            ids = subprocess.check_output([*docker, resource, 'ls', '-q', '--filter', filter_arg]).decode().split()
                            if ids:
                                flags = ['-f'] if resource == 'container' else []
                                subprocess.check_call([*docker, resource, 'rm', *flags, *ids], stdout=subprocess.DEVNULL)

    @unittest.skipUnless(sys.platform == 'linux' and os.getenv('DEVOPS_T26A_IMAGES'), 'requires three fixture images on disposable Ubuntu Docker')
    def test_live_selectable_rollback_and_interrupted_fix(self):
        import runpy
        import signal
        import socket
        import time

        reader = runpy.run_path(str(worker_file.with_name('ResolveQuickDeployCompose.py')))
        backup = (worker_file.parent.parent / 'Backup' / 'RemoteBackup.sh').read_text(encoding='utf-8')
        demo = (Path(__file__).resolve().parents[2] / 'fixtures' / 't25c' / 'server.js').read_bytes()
        demo = demo.replace(b"process.env.FAIL_HEALTH === '1'",
                            b"process.env.FAIL_HEALTH === '1' || require('node:fs').existsSync('/tmp/t26a-unhealthy')")
        demo += b"\nprocess.on('SIGTERM', () => process.exit(0));"
        docker = ['docker', '--host', 'unix:///var/run/docker.sock']
        images = os.environ['DEVOPS_T26A_IMAGES'].split(',')
        image_ids = [subprocess.check_output([*docker, 'image', 'inspect', '-f', '{{.Id}}', image]).decode().strip()
                     for image in images]
        self.assertEqual(len(set(image_ids)), 3)
        project = 't26a-' + uuid.uuid4().hex[:12]
        with tempfile.TemporaryDirectory(prefix='t26a-live-', dir=Path.home()) as directory, \
                patch.dict(os.environ, HOME=directory):
            root = Path(directory)
            target = root / 'active'
            active = target / 'compose.yaml'
            candidate = root / 'candidate.yaml'
            server = root / 'server.js'
            volume = project + '_data'
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                port = listener.getsockname()[1]
            mask = os.umask(0o077)
            self.addCleanup(os.umask, mask)

            def run(request, action, data=b'', expected='OK'):
                result = worker.execute(dict(request, Action=action), io.BytesIO(data))
                self.assertEqual(result['Status'], expected, (action, result))
                return result

            def stage(index, unhealthy=False):
                version = f'v{index + 1}'
                server.write_bytes(demo + b'\n// ' + (b'v1' if unhealthy else version.encode()))
                settings = dict(image=images[index], working_dir='/app', command=['node', 'server.js'],
                                environment=dict(SERVICE='web', RELEASE=version, FAIL_HEALTH='1' if unhealthy else '0'),
                                ports=[f'127.0.0.1:{port}:3000'],
                                volumes=['./server.js:/app/server.js:ro', 'data:/history-data:ro'])
                candidate.write_text(json.dumps(dict(services={'web': settings}, volumes={'data': {}})))
                model = reader['resolve'](candidate, project)
                data = base64.b64decode(model['Runtime'])
                spec = dict(Service='web', Image=images[index], HealthPath='/health', ProbePort=port,
                            VersionPath='/version', VersionHash=worker.digest(f'web-{version}'.encode()))
                request = dict(Directory=str(target), Project=project, Service='web', Image=images[index],
                               Token=uuid.uuid4().hex, ProjectServices=[spec], BindInputs=model['BindInputs'],
                               Length=len(data), Recovery=True)
                checked = run(request, 'inspect', data)
                request['Approved'] = {key: checked[key] for key in ('Identity', 'Previous', 'Model', 'Rollback')}
                if checked['Previous']['Type'] == 'Update':
                    backup_id = request['BackupId'] = uuid.uuid4().hex
                    for action, paths in [('Create', [str(active)]), ('Verify', [])]:
                        output = subprocess.check_output(['bash', '-c', backup, 't23b', action, backup_id, '', '', *paths])
                        self.assertIn(b'DEVOPS_BACKUP RESULT U3VjY2Vzcw==', output)
                    if any(item['Action'] == 'Replace' for item in checked['Model']['BindPlan'].values()):
                        run(request, 'backup_binds')
                run(request, 'prepare')
                staging = target / ('.devops-quick-' + request['Token'])
                (staging / 'compose.yaml').write_bytes(data)
                reader['bind_inputs'](candidate, model['BindInputs'], str(staging / 'binds.tar'))
                return request, data, staging

            def deploy(index, expected_policy=None):
                request, _, _ = stage(index)
                if expected_policy:
                    self.assertEqual(request['Approved']['Rollback']['Status'], expected_policy)
                result = run(request, 'apply')
                verified = (result.get('Verification') or {}).get('Services', [])
                self.assertEqual([(row['Status'], row.get('ImageId')) for row in verified], [('PASS', image_ids[index])], result)
                run(request, 'cleanup')
                return request

            def history_request():
                return dict(Directory=str(target), Project=project, Service='web', Token=uuid.uuid4().hex, Recovery=True)

            def rollback(request, release_id):
                request['ReleaseId'] = release_id
                preview = run(request, 'history_inspect')
                request['Review'] = preview['Review']
                restored = run(request, 'history_apply')
                self.assertEqual(restored['Runtime'][0]['ImageId'], image_ids[0])
                self.assertEqual(worker.probe('/version', port, worker.digest(b'web-v1'))['Status'], 'PASS')
                self.assertEqual(worker.probe('/health', port)['Status'], 'PASS')
                self.assertEqual((target / 'server.js').read_bytes(), demo + b'\n// v1')
                output = subprocess.check_output(['bash', '-c', backup, 't23b', 'Verify', restored['BackupId'], '', ''])
                self.assertIn(b'DEVOPS_BACKUP RESULT U3VjY2Vzcw==', output)

            try:
                first = deploy(0)
                volume_id = subprocess.check_output([*docker, 'volume', 'inspect', volume])
                deploy(1)
                third = deploy(2)
                request = history_request()
                listed = run(request, 'history_inspect')['Releases']
                self.assertEqual([row['ReleaseId'] for row in listed][::2], [third['Token'], first['Token']])
                self.assertTrue(listed[0]['Active'])
                self.assertTrue(listed[-1]['Available'])
                requested = dict(request, ReleaseId=first['Token'])
                before = active.read_bytes()
                plan = run(requested, 'history_inspect')
                self.assertEqual(active.read_bytes(), before)
                manifest = (root / '.devops-cli-backups' / plan['SelectedBackupId'] / 'archive/manifest.tsv')
                original_manifest = manifest.read_bytes()
                manifest.write_bytes(b'bad')
                run(dict(requested, Review=plan['Review']), 'history_apply', expected='BackupContentMismatch')
                self.assertEqual(active.read_bytes(), before)
                manifest.write_bytes(original_manifest)
                saved_image = root / 'v1-image.tar'
                subprocess.check_call([*docker, 'image', 'save', '-o', str(saved_image), images[0]])
                try:
                    subprocess.check_call([*docker, 'image', 'rm', image_ids[0]], stdout=subprocess.DEVNULL)
                    missing = subprocess.run([*docker, 'image', 'inspect', image_ids[0]], capture_output=True)
                    self.assertNotEqual(missing.returncode, 0)
                    unavailable = run(history_request(), 'history_inspect')['Releases'][-1]
                    self.assertEqual(unavailable['Reason'], 'PreviousImageUnavailable')
                    run(dict(requested, Review=plan['Review']), 'history_apply', expected='PreviousImageUnavailable')
                finally:
                    subprocess.check_call([*docker, 'image', 'load', '-i', str(saved_image)], stdout=subprocess.DEVNULL)
                self.assertEqual(active.read_bytes(), before)
                rollback(history_request(), first['Token'])
                self.assertEqual(run(history_request(), 'history_inspect')['CurrentReleaseId'], first['Token'])
                deploy(2, 'READY')
                rollback(history_request(), first['Token'])

                interrupted, data, staging = stage(1, unhealthy=True)
                gate = root / 'allow-compose'
                started = root / 'compose-started'
                child_result = root / 'interrupted-result.json'
                original_docker = worker.Deployment.docker

                def pause_compose(deployment, *args, **options):
                    if options.get('code') == 'ComposeUpFailed':
                        started.touch()
                        for _ in range(900):
                            if gate.exists():
                                break
                            time.sleep(0.05)
                    return original_docker(deployment, *args, **options)

                with patch.object(worker.Deployment, 'docker', pause_compose):
                    pid = os.fork()
                    if pid == 0:
                        try:
                            result = worker.execute(dict(interrupted, Action='apply'), io.BytesIO())
                            child_result.write_bytes(worker.serialized(result))
                        finally:
                            os._exit(0)
                    try:
                        receipt = staging / 'compose-operation'
                        for _ in range(600):
                            if started.exists() or child_result.exists():
                                break
                            time.sleep(0.1)
                        self.assertTrue(started.exists(), child_result.read_text() if child_result.exists() else
                                        'Compose did not reach the interruption gate')
                        self.assertEqual(receipt.read_bytes(), b'unknown')
                        os.kill(pid, signal.SIGKILL)
                        os.waitpid(pid, 0)
                        pid = None
                        run(interrupted, 'inspect', data, expected='DeploymentBusy')
                        run(history_request(), 'history_inspect', expected='DeploymentBusy')
                    finally:
                        if pid:
                            os.kill(pid, signal.SIGKILL)
                            os.waitpid(pid, 0)
                        gate.touch()
                for _ in range(600):
                    if receipt.read_bytes() == b'finished':
                        break
                    time.sleep(0.05)
                self.assertEqual(receipt.read_bytes(), b'finished')
                self.assertEqual(worker.probe('/health', port)['Status'], 'FAIL')
                self.assertTrue(run(history_request(), 'history_inspect')['Pending'])
                inspection = run(interrupted, 'inspect', data)
                self.assertEqual(inspection['Rollback']['Status'], 'FIX ONLY')
                receipt.unlink()
                incomplete = run(history_request(), 'history_inspect')
                self.assertTrue(incomplete['PreviousCompletionUnconfirmed'])
                self.assertTrue(next(row for row in incomplete['Releases'] if row['ReleaseId'] == first['Token'])['Available'])
                rollback(history_request(), first['Token'])
                deploy(2, 'READY')
                cid = subprocess.check_output([*docker, 'container', 'ls', '-q', '--filter',
                                               'label=com.docker.compose.project=' + project]).decode().strip()
                subprocess.check_call([*docker, 'exec', cid, 'touch', '/tmp/t26a-unhealthy'])
                deploy(1, 'FIX ONLY')

                verified_later, _, _ = stage(2)
                with patch.object(worker.ProjectDeployment, 'verify', side_effect=KeyboardInterrupt):
                    self.assertEqual(run(verified_later, 'apply')['Failure'], 'OperatorCancelled')
                verify = history_request()
                reviewed = run(verify, 'pending_inspect')
                self.assertEqual(reviewed['Disposition'], 'UNLOCK')
                verify['Review'] = reviewed['Review']
                self.assertEqual(run(verify, 'pending_apply')['Disposition'], 'VERIFIED')
                self.assertEqual(run(history_request(), 'history_inspect')['CurrentReleaseId'], verified_later['Token'])
                self.assertEqual(subprocess.check_output([*docker, 'container', 'ls', '-q', '--filter',
                                                         'label=com.docker.compose.project=' + project]).decode().strip(),
                                 reviewed['Services'][0]['Container'][:12])
                self.assertEqual(subprocess.check_output([*docker, 'volume', 'inspect', volume]), volume_id)
            finally:
                selector = 'label=com.docker.compose.project=' + project
                for resource in ('container', 'network', 'volume'):
                    ids = subprocess.check_output([*docker, resource, 'ls', '-q', '--filter', selector]).decode().split()
                    if ids:
                        flags = ['-f'] if resource == 'container' else []
                        subprocess.check_call([*docker, resource, 'rm', *flags, *ids], stdout=subprocess.DEVNULL)

    def test_project_docker_health_wait_is_bounded_and_checks_container_identity(self):
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.ProjectDeployment(dict(Directory='/srv/demo', Project='demo', Service='app', Token='fixture'))
        starting = dict(Id='same', State={'Health': {'Status':'starting'}})
        with patch.object(worker.time, 'sleep') as sleep:
            with self.assertRaisesRegex(worker.Rejected, 'DockerHealthFailed'):
                deploy.docker_health(starting, lambda: starting)
            self.assertEqual(sleep.call_count, 10)
            with self.assertRaisesRegex(worker.Rejected, 'ServiceChangedDuringVerification'):
                deploy.docker_health(starting, lambda: dict(Id='different'))
            self.assertEqual(deploy.docker_health(starting, lambda: dict(Id='same', State={'Health':{'Status':'healthy'}})), 'healthy')

    def test_archive_preserves_nested_context_and_applies_dockerfile_specific_ignore_rules(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'context'
            (root / 'docker').mkdir(parents=True)
            (root / 'assets' / 'deep').mkdir(parents=True)
            files = {
                'docker/demo.Dockerfile': 'FROM scratch\nCOPY assets /',
                '.dockerignore': 'assets\n',
                'docker/demo.Dockerfile.dockerignore': '\ufeff# comment\n/assets/\n!assets/deep/keep.txt\n'
                                                     '**.secret\n**/cache?.log\n[ab].tmp\n'
                                                     '.dockerignore\ndocker/demo.Dockerfile.dockerignore\n',
                'assets/deep/keep.txt': 'keep',
                'assets/deep/no.txt': 'ignored',
                'credentials.secret': 'private',
                'docker/cache1.log': 'ignored',
                'a.tmp': 'ignored',
                'default.conf': 'include me',
            }
            for name, content in files.items():
                (root / name).write_text(content, encoding='utf-8')
            fractional_time = 1700000000123456700
            os.utime(root / 'default.conf', ns=(fractional_time, fractional_time))
            output = root.parent / 'context.tar.gz'
            first = packer.pack(root, 'docker/demo.Dockerfile', output)
            self.assertEqual(output.read_bytes()[:3], b'\x1f\x8b\x08')
            with gzip.open(output, 'rb') as raw_tar:
                self.assertEqual(raw_tar.read(512)[156:157], b'x')
            with tarfile.open(output) as archive:
                self.assertEqual({entry.name for entry in archive if entry.isfile()},
                                 {'docker/demo.Dockerfile', 'assets/deep/keep.txt', 'default.conf'})
            self.assertEqual(first, packer.pack(root, 'docker/demo.Dockerfile', output))
            (root / 'default.conf').write_text('changed', encoding='utf-8')
            self.assertNotEqual(first, packer.pack(root, 'docker/demo.Dockerfile', output))

    def test_archive_rejects_excluded_dockerfile_and_included_credentials(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'context'
            root.mkdir()
            (root / 'Dockerfile').write_text('FROM scratch', encoding='utf-8')
            (root / '.env').write_text('private', encoding='utf-8')
            ignore = root / '.dockerignore'
            output = root.parent / 'context.tar.gz'
            for rules, code in [('Dockerfile', 'DockerfileExcluded'), ('', 'ContextCredentialFile'),
                                ('[invalid', 'InvalidDockerignore')]:
                ignore.write_text(rules, encoding='utf-8')
                with self.subTest(code=code), self.assertRaisesRegex(packer.InvalidContext, code):
                    packer.pack(root, 'Dockerfile', output)
            ignore.write_text('.env', encoding='utf-8')
            packer.pack(root, 'Dockerfile', output)
            with tarfile.open(output) as archive:
                self.assertNotIn('.env', archive.getnames())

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
            identity = dict(Uid=1000, Daemon='fixture')
            deploy.request['Approved'] = dict(Model=model, Previous=previous, Identity=identity)
            deploy.staged.write_bytes(b'changed after approval')
            with patch.multiple(deploy, lock=lambda: contextlib.nullcontext(), check_previous=lambda **_: None,
                                config=lambda *_: dict(model), file_bytes=Path.read_bytes,
                                local_image=lambda _: IMAGE_ID, check_free_port=lambda _: None,
                                identity=lambda: identity), patch.object(deploy, 'compose') as compose:
                if update:
                    payload.write_bytes(new)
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

    def test_snapshot_classifies_running_v1_from_active_remote_file(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory=directory, Project='stable', Service='gateway', Token='fixture'))
            old = SOURCE.replace(b'web:', b'gateway:')
            deploy.active.write_bytes(old)
            model = {'Image': 'fixture/demo:v1', 'FileHash': worker.digest(old)}
            outputs = [b'', b'stable_default\n', b'stable_default\n',
                       b'{"com.docker.compose.project":"stable","com.docker.compose.network":"default"}']
            with patch.object(deploy, 'directory_checks'), patch.object(deploy, 'container', return_value={'Id': 'existing'}), \
                    patch.object(deploy, 'docker', side_effect=outputs), patch.object(deploy, 'file_bytes', Path.read_bytes), \
                    patch.object(deploy, 'config', return_value=model) as config, \
                    patch.object(deploy, 'running', return_value={'ImageId': IMAGE_ID}):
                previous = deploy.snapshot()
            self.assertEqual(previous['Type'], 'Update')
            self.assertEqual(previous['Model'], model)
            config.assert_called_once_with(old)

    def test_multiple_ports_preserve_entire_model_and_select_probe(self):
        model = copy.deepcopy(MODEL)
        model['services']['web']['ports'].append({'published': '9090', 'target': 90})
        selected = worker.validate_model(model, 'demo', 'web', probe_port='9090')
        self.assertEqual(selected['ContainerPort'], 90)
        self.assertEqual([item['Port'] for item in selected['Bindings']], [8080, 9090])
        with self.assertRaisesRegex(worker.Rejected, 'UnsupportedPortBinding'):
            worker.validate_model(model, 'demo', 'web', probe_port='1234')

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
            (b'Error response from daemon: No such image: fixture/demo:v2', 'ImageLookupFailed'),
            (b'Error: failed lookup, no such image: fixture/demo:v2', 'ImageLookupFailed'),
            (b'Error response from daemon: authorization denied', 'ImageAccessDenied'),
            (b'sudo: a password is required', 'SudoAuthenticationRequired'),
            (b'Error response from daemon: failed to read metadata', 'ImageLookupFailed'),
            (b'sudo: unable to execute /usr/bin/docker: No such file or directory', 'SudoCommandFailed'),
        )
        with patch.object(worker.docker_diagnostics, 'socket_identity', return_value=fingerprint), patch.object(
                worker.subprocess, 'Popen') as popen:
            process = popen.return_value.__enter__.return_value
            records = iter([
                (1, b'\n', b'Error response from daemon: No such image: fixture/demo:v2'),
                (0, b'', b''),
            ])

            def cache_miss(*_, **__):
                process.returncode, stdout, stderr = next(records)
                return stdout, stderr

            process.communicate.side_effect = cache_miss
            with self.assertRaisesRegex(worker.Rejected, '^ImageUnavailable$'):
                deploy.local_image('fixture/demo:v2')
            process.communicate.side_effect = None
            process.returncode = 1
            for diagnostic, reason in cases:
                with self.subTest(reason=reason), self.assertRaisesRegex(worker.Rejected, f'^{reason}$'):
                    process.communicate.return_value = (b'', diagnostic)
                    deploy.local_image('fixture/demo:v2')
            process.returncode = 0
            for output in (b'', b'null', b'{}', b'\xff'):
                with self.subTest(output=output), self.assertRaisesRegex(worker.Rejected, '^InvalidImageOutput$'):
                    process.communicate.return_value = (output, b'')
                    deploy.local_image('fixture/demo:v2')
            self.assertEqual(popen.call_args.args[0][1], '-n')
            self.assertEqual(popen.call_args.args[0][-1], 'fixture/demo:v2')

    def test_absence_requires_a_successful_empty_listing_after_an_explicit_miss(self):
        image = 'fixture/demo:v2'
        with patch.object(os, 'geteuid', return_value=1000, create=True):
            deploy = worker.Deployment(dict(Directory='/tmp/quick', Project='demo', Service='web', Token='test'))
        for listing, expected in ((b'', 'ImageUnavailable'), (IMAGE_ID.encode(), 'ImageLookupFailed'),
                                  (worker.Rejected('ImageAccessDenied'), 'ImageAccessDenied')):
            with self.subTest(expected=expected), patch.object(
                    deploy, 'docker', side_effect=[worker.Rejected('ImageUnavailable'), listing]) as docker:
                with self.assertRaisesRegex(worker.Rejected, '^' + expected + '$'):
                    deploy.local_image(image)
                self.assertEqual(docker.call_args.args[-2:], ('--filter', 'reference=' + image))

    def test_build_streams_only_the_approved_archive_and_verifies_the_reported_id(self):
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            archive = stage / 'context.tar.gz'
            result = stage / 'build-result-fixture.json'
            archive.write_bytes(b'tar fixture')
            uid = archive.stat().st_uid
            identity = dict(Uid=uid, Daemon='pinned')
            image = 'fixture/demo:v2'
            request = dict(Directory='/srv/demo', Project='demo', Service='web', Token='fixture', Image=image,
                           Approved=dict(Identity=identity, Model=dict(Image=image)), Dockerfile='docker/App.Dockerfile',
                           BuildArgs=['APP_VERSION=v2'], ArchiveHash=worker.digest(archive.read_bytes()))
            with patch.object(os, 'geteuid', return_value=uid, create=True):
                deploy = worker.Deployment(request)

            def build(*args, stdin, **_):
                self.assertEqual(args, ('build', '--quiet', '--metadata-file', str(result), '--tag', image, '--file',
                                        'docker/App.Dockerfile', '--build-arg', 'APP_VERSION=v2', '-'))
                self.assertEqual(stdin.read(), b'tar fixture')
                result.write_text(json.dumps({'containerimage.config.digest': IMAGE_ID,
                                              'containerimage.digest': manifest_id}), encoding='utf-8')
                return IMAGE_ID.encode() + b'\n'

            manifest_id = 'sha256:' + 'b' * 64
            fstat = os.fstat

            def archive_stat(fd):
                meta = fstat(fd)
                return SimpleNamespace(st_uid=meta.st_uid, st_mode=meta.st_mode & ~0o022, st_size=meta.st_size)

            with patch.multiple(os, O_NOFOLLOW=getattr(os, 'O_NOFOLLOW', 0),
                                O_NONBLOCK=getattr(os, 'O_NONBLOCK', 0), fstat=archive_stat, create=True), patch.multiple(
                    deploy, identity=lambda: identity, build_stage=lambda: stage, verify_build_stage=lambda _: None,
                    check_previous=lambda: None), \
                    patch.object(deploy, 'local_image', side_effect=worker.Rejected('ImageUnavailable')), \
                    patch.object(deploy, 'docker', side_effect=build) as docker:
                self.assertEqual(deploy.build_image(), dict(BuildDigests=[IMAGE_ID, manifest_id]))
                result.unlink()
                archive.write_bytes(b'changed archive')
                with self.assertRaisesRegex(worker.Rejected, '^BuildArchiveMismatch$'):
                    deploy.build_image()
                docker.assert_called_once()
            request['BuildDigests'] = [IMAGE_ID, manifest_id]
            with patch.object(deploy, 'identity', return_value=identity), patch.object(deploy, 'local_image') as lookup:
                for expected in request['BuildDigests']:
                    lookup.return_value = expected
                    self.assertEqual(deploy.verify_image(), dict(ImageId=expected))
                lookup.return_value = 'sha256:' + 'c' * 64
                with self.assertRaisesRegex(worker.Rejected, '^BuiltImageMismatch$'):
                    deploy.verify_image()

    def test_interrupt_during_sudo_returns_cancellation_without_a_traceback(self):
        request = dict(Action='inspect', Directory='/tmp/quick', Project='demo', Service='web', Token='test',
                       SudoSocket='f' * 64, Length=len(SOURCE))
        with patch.object(os, 'geteuid', return_value=1000, create=True), patch.object(
                worker.Deployment, 'inspect', side_effect=KeyboardInterrupt):
            result = worker.execute(request, io.BytesIO(SOURCE), prompt_for_sudo=True)
        self.assertEqual(result, dict(Status='OperatorCancelled', Published=False))

    @unittest.skipUnless(sys.platform == 'linux', 'requires a controlling Linux PTY')
    def test_confirmation_reads_the_controlling_terminal(self):
        import fcntl
        import pty
        import signal
        import struct
        import termios

        prompt = ('Apply rollback to release ' + 'a' * 32 +
                  ' on fixture / customer-notifications-platform-production-release-candidate?')
        for answer, expected in ((b'YES\r', dict(Status='OK', Published=False, Approved=True)),
                                 (b'n\n', dict(Status='OK', Published=False, Approved=False)),
                                 (b'd\n', dict(Status='OK', Published=False, Approved=False, Details=True)),
                                 (b'yes' + b' ' * 32 + b'no\n', dict(Status='OK', Published=False, Approved=False)),
                                 (b'\x03', dict(Status='OperatorCancelled', Published=False)),
                                 (None, dict(Status='ConfirmationTimedOut', Published=False))):
            with self.subTest(answer=answer):
                pid, master = pty.fork()
                if pid == 0:
                    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
                    subprocess.run(['stty', '-echo', 'opost', 'onlcr', '-ocrnl'], check=True)
                    if answer is None:
                        wait_for_input = select.select
                        worker.select.select = lambda readers, writers, errors, _: wait_for_input(readers, writers, errors, 0.1)
                    result = worker.confirm_on_terminal(prompt, allow_details=True)
                    os._exit(0 if result == expected else 1)
                try:
                    self.assertTrue(select.select([master], [], [], 5)[0])
                    terminal_bytes = os.read(master, 1024)
                    self.assertIn(b'\r\n', terminal_bytes)
                    self.assertNotIn(b'\r\r\n', terminal_bytes)
                    self.assertNotIn(b'\n', terminal_bytes.replace(b'\r\n', b''))
                    visible = terminal_bytes.splitlines()
                    self.assertGreater(len(visible), 1)
                    self.assertTrue(all(len(line) < 80 for line in visible))
                    self.assertEqual(b' '.join(b' '.join(visible).split()), (prompt + ' [y/N]').encode('ascii'))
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
        inspection = json.dumps(dict(Id=IMAGE_ID, Config={})).encode()
        with patch.object(deploy, 'docker', side_effect=[b'pinned', b'docker', b'compose', b'version',
                                                         inspection, b'pinned']) as docker:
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

    @unittest.skipUnless(os.name == 'nt' and os.getenv('DEVOPS_T25_COMPOSE'), 'requires Windows Compose discovery')
    def test_rendered_runtime_preserves_compose_hash_and_literal_dollars(self):
        spec = importlib.util.spec_from_file_location('reader', worker_file.with_name('ResolveQuickDeployCompose.py'))
        reader = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reader)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'custom.yaml'
            path.write_bytes(SOURCE.replace(b'MODE: fixture', b'MODE: "$$HOME"'))
            resolved = reader.resolve(path, 'stable')
            runtime = base64.b64decode(resolved['Runtime'])
            worker.validate_source(runtime)
            rendered = root / 'published.yaml'
            rendered.write_bytes(runtime)
            empty = root / 'empty.env'
            empty.touch()
            common = ['docker', 'compose', '--env-file', str(empty), '-p', 'stable', '-f']
            hashes = [subprocess.run(common + [str(file), 'config', '--hash', 'web'], check=True, capture_output=True,
                                     env=dict(os.environ, DOCKER_CONFIG=directory), timeout=10).stdout for file in (path, rendered)]
            self.assertEqual(*hashes)


if __name__ == '__main__':
    unittest.main()
