"""CI output filtering must retain failures, full logs and observable progress."""
import importlib.util
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HELPER = Path(__file__).with_name('ci-build-progress.py')
SPEC = importlib.util.spec_from_file_location('ci_build_progress', HELPER)
progress = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(progress)


class BuildProgressTests(unittest.TestCase):
    def test_continuous_output_does_not_starve_heartbeat_or_echo_content(self):
        clock = [0.0]

        def ready(*args):
            clock[0] += 1
            return [42], [], []

        out = io.StringIO()
        chunks = [b'SYNTHETIC_PRIVATE_OUTPUT'] * 12 + [b'']
        with mock.patch.object(progress.time, 'monotonic', side_effect=lambda: clock[0]), \
             mock.patch.object(progress.select, 'select', side_effect=ready), \
             mock.patch.object(progress.os, 'read', side_effect=chunks):
            progress.consume(42, out, interval=3, inspect=lambda: [])
        self.assertGreaterEqual(out.getvalue().count('Build heartbeat:'), 3)
        self.assertNotIn('SYNTHETIC_PRIVATE_OUTPUT', out.getvalue())
        self.assertIn(f'{12 * len(chunks[0])} bytes', out.getvalue())

    def test_quiet_command_remains_observable_until_eof(self):
        clock = [0.0]
        calls = [0]

        def ready(*args):
            clock[0] += 3
            calls[0] += 1
            return ([42] if calls[0] == 4 else []), [], []

        out = io.StringIO()
        with mock.patch.object(progress.time, 'monotonic', side_effect=lambda: clock[0]), \
             mock.patch.object(progress.select, 'select', side_effect=ready), \
             mock.patch.object(progress.os, 'read', return_value=b''):
            progress.consume(42, out, interval=3, inspect=lambda: ['synthetic process snapshot'])
        self.assertEqual(out.getvalue().count('Build heartbeat:'), 3)
        self.assertIn('synthetic process snapshot', out.getvalue())
        self.assertIn('captured: 0 bytes', out.getvalue())

    def test_real_pipeline_preserves_success_failure_and_complete_log(self):
        with tempfile.TemporaryDirectory(prefix='ci-build-progress-') as root:
            for status in [0, 7]:
                with self.subTest(status=status):
                    log = Path(root) / str(status)
                    result = subprocess.run(['bash', '-c',
                        'set -o pipefail; bash -c "$1" 2>&1 | tee "$2" | "$3" "$4"',
                        'test', f'echo stdout-fixture; echo stderr-fixture >&2; exit {status}',
                        str(log), sys.executable, str(HELPER)], capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, status, result.stderr)
                    self.assertEqual(log.read_text(), 'stdout-fixture\nstderr-fixture\n')
                    self.assertNotIn('stdout-fixture', result.stdout)
                    self.assertNotIn('stderr-fixture', result.stdout)

    def test_unexpected_read_failure_is_not_reported_as_success(self):
        with mock.patch.object(progress.select, 'select', return_value=([42], [], [])), \
             mock.patch.object(progress.os, 'read', side_effect=OSError('synthetic read failure')):
            with self.assertRaises(OSError):
                progress.consume(42, io.StringIO(), inspect=lambda: [])


if __name__ == '__main__':
    unittest.main()
