import importlib.util
import errno
import io
import os
import signal
import sys
import unittest
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('worker', sys.argv[1])
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
real_identity = worker.identity
sys.argv = sys.argv[:1]


class ProcessWorkerTests(unittest.TestCase):
    def setUp(self):
        self.identity = patch.object(worker, 'identity', return_value='boot:100').start()
        self.open = patch.object(worker.os, 'pidfd_open', return_value=17, create=True).start()
        self.send = patch.object(worker.signal, 'pidfd_send_signal', create=True).start()
        self.close = patch.object(worker.os, 'close').start()
        patch.object(worker.select, 'POLLIN', 1, create=True).start()
        self.poll = patch.object(worker.select, 'poll', create=True).start().return_value
        self.poll.poll.return_value = [(17, 1)]
        self.addCleanup(patch.stopall)

    def test_changed_identity_sends_no_signal(self):
        result = worker.stop(42, 'boot:99')
        self.assertEqual(result['Status'], 'IdentityChanged')
        self.send.assert_not_called()
        self.close.assert_called_once_with(17)

    def test_missing_identity_sends_no_signal(self):
        self.identity.return_value = None
        self.assertEqual(worker.stop(42, 'boot:100')['Status'], 'Missing')
        self.send.assert_not_called()

    def test_unreadable_identity_sends_no_signal(self):
        self.identity.side_effect = PermissionError()
        with patch.object(sys, 'argv', ['worker', 'Stop', '42', 'boot:100']):
            self.assertEqual(worker.main()['Status'], 'PermissionDenied')
        self.send.assert_not_called()

    def test_permission_denied_signal(self):
        self.send.side_effect = PermissionError()
        with patch.object(sys, 'argv', ['worker', 'Stop', '42', 'boot:100']):
            self.assertEqual(worker.main()['Status'], 'PermissionDenied')
        self.send.assert_called_once_with(17, signal.SIGTERM)

    def test_verified_original_exit(self):
        self.assertEqual(worker.stop(42, 'boot:100')['Status'], 'Exited')
        self.send.assert_called_once_with(17, signal.SIGTERM)
        self.poll.poll.assert_called_once_with(3000)

    def test_delivery_without_exit(self):
        self.poll.poll.return_value = []
        result = worker.stop(42, 'boot:100')
        self.assertEqual(result['Status'], 'StillRunning')
        self.assertTrue(result['SignalDelivered'])
        self.send.assert_called_once_with(17, signal.SIGTERM)

    def test_verification_failure_after_delivery(self):
        self.poll.poll.side_effect = OSError()
        with patch.object(sys, 'argv', ['worker', 'Stop', '42', 'boot:100']):
            self.assertEqual(worker.main()['Status'], 'Unknown')
        self.send.assert_called_once_with(17, signal.SIGTERM)

    def test_pidfd_unavailable_sends_no_signal(self):
        with patch.object(worker.os, 'pidfd_open', create=True):
            saved = worker.os.pidfd_open
            del worker.os.pidfd_open
            try:
                self.assertEqual(worker.stop(42, 'boot:100')['Status'], 'Unavailable')
                self.send.assert_not_called()
            finally:
                worker.os.pidfd_open = saved

    def test_kernel_pidfd_unavailable_sends_no_signal(self):
        self.open.side_effect = OSError(errno.ENOSYS, 'unsupported')
        self.assertEqual(worker.stop(42, 'boot:100')['Status'], 'Unavailable')
        self.send.assert_not_called()

    def test_process_vanished_before_pidfd(self):
        self.open.side_effect = ProcessLookupError()
        with patch.object(sys, 'argv', ['worker', 'Stop', '42', 'boot:100']):
            self.assertEqual(worker.main()['Status'], 'Missing')
        self.send.assert_not_called()

    def test_inspect_rejects_reused_identity(self):
        self.identity.side_effect = ['boot:100', 'boot:101']
        with patch.object(worker, 'rows', return_value=[dict(PID=42)]), patch.object(sys, 'argv', ['worker', 'Inspect', '42']):
            self.assertEqual(worker.main()['Status'], 'IdentityChanged')
        self.send.assert_not_called()

    def test_ps_parser_and_fixed_arguments(self):
        result = Mock(returncode=0, stdout=' 42 1 alice 2.5 1.0 S 100 Sun Nov 29 12:00:00 2026 demo name\n')
        with patch.object(worker.subprocess, 'run', return_value=result) as run:
            row = worker.rows()[0]
            self.assertEqual(row['Name'], 'demo name')
            self.assertEqual(row['StartTime'], 'Sun Nov 29 12:00:00 2026')
            self.assertEqual(row['CPU'], 2.5)
            self.assertNotIn('args', run.call_args.args[0])
            self.assertNotIn('shell', run.call_args.kwargs)

    def test_ps_failure_is_not_empty(self):
        with patch.object(worker.subprocess, 'run', return_value=Mock(returncode=2, stdout='')):
            with self.assertRaises(RuntimeError):
                worker.rows()

    def test_malformed_ps_is_not_empty(self):
        with patch.object(worker.subprocess, 'run', return_value=Mock(returncode=0, stdout='broken')):
            with self.assertRaises(ValueError):
                worker.rows()

    def test_proc_start_ticks_with_parentheses_in_name(self):
        self.identity.side_effect = real_identity
        stat = '42 (demo ) name) ' + ' '.join(['S'] + ['0'] * 18 + ['98765'])
        with patch('builtins.open', side_effect=[io.StringIO(stat), io.StringIO('boot-id\n')]):
            self.assertEqual(worker.identity(42), 'boot-id:98765')

    def test_poll_error_does_not_claim_exit(self):
        self.poll.poll.return_value = [(17, 32)]
        result = worker.stop(42, 'boot:100')
        self.assertEqual(result['Status'], 'Unknown')
        self.assertTrue(result['SignalDelivered'])

    def test_remote_guard_rejects_pid_one(self):
        with patch.object(sys, 'argv', ['worker', 'Stop', '1', 'boot:100']):
            self.assertEqual(worker.main()['Status'], 'Unknown')
        self.open.assert_not_called()
        self.send.assert_not_called()

    def test_empty_list(self):
        with patch.object(worker.subprocess, 'run', return_value=Mock(returncode=0, stdout='')):
            self.assertEqual(worker.rows(), [])


unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout, verbosity=2))
