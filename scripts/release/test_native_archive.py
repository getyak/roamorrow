import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class NativeArchiveTests(unittest.TestCase):
    def run_archive(self, fail_archive=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, output, tools = root / 'Source', root / 'Output', root / 'bin'
            for path in [source / 'scripts', source / 'apps/ios', output, tools]:
                path.mkdir(parents=True, exist_ok=True)
            (source / 'scripts/generate_secrets.sh').write_text('#!/bin/sh\nexit 0\n')
            (source / 'apps/ios/Package.resolved').write_text('{"pins":[]}\n')
            (tools / 'git').write_text('#!/bin/sh\nprintf "%040d\\n" 1\n')
            (tools / 'xcodegen').write_text('#!/bin/sh\nexit 0\n')
            (tools / 'xcodebuild').write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with Path(os.environ['ARCHIVE_FIXTURE_LOG']).open('a') as stream:
    stream.write(json.dumps(args) + '\\n')
if args[0] == 'archive':
    # Match Xcode's observed constraint: Automatic archive signing requires
    # a development identity, overriding the project's Distribution default.
    if ('CODE_SIGN_STYLE=Automatic' in args and
            'CODE_SIGN_IDENTITY=Apple Development' not in args):
        sys.exit(65)
    if os.environ['ARCHIVE_FIXTURE_FAIL'] == '1':
        sys.exit(66)
''')
            for path in tools.iterdir():
                path.chmod(0o700)
            log = root / 'calls.jsonl'
            env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ['PATH'],
                       ARCHIVE_FIXTURE_LOG=str(log), ARCHIVE_FIXTURE_FAIL='1' if fail_archive else '0')
            script = Path(__file__).with_name('native-archive.sh')
            result = subprocess.run(['bash', str(script), str(source), str(output), '0.1.333', '1859',
                                     '/fixture/key.p8', 'fixture-key', 'fixture-issuer', 'fixture-team'],
                                    env=env, text=True, capture_output=True)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            return result, calls

    def test_automatic_archive_can_reach_distribution_export(self):
        result, calls = self.run_archive()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in calls], ['archive', '-exportArchive'])
        self.assertIn('MARKETING_VERSION=0.1.333', calls[0])
        self.assertIn('CURRENT_PROJECT_VERSION=1859', calls[0])
        self.assertFalse(any(arg.startswith('CODE_SIGN_IDENTITY=') for arg in calls[1]))

    def test_archive_failure_stops_before_export(self):
        result, calls = self.run_archive(fail_archive=True)
        self.assertEqual(result.returncode, 66)
        self.assertEqual([call[0] for call in calls], ['archive'])
