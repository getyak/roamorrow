import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE_DIR = Path(__file__).resolve().parent
PINNED_BASE = 'alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf'

FAKE_DOCKER = '''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
with open(os.environ['DOCKER_LOG'], 'a') as trace:
    print(json.dumps(args), file=trace)

if args[:2] == ['image', 'inspect']:
    if args[2].startswith('roamorrow-travel-api:'):
        print('sha256:fixture')
    elif args[2] != os.environ['CACHED_BASE']:
        sys.exit('missing cached image: ' + args[2])
elif args[0] == 'info':
    print('aarch64')
elif args[0] == 'build':
    Path(os.environ['BUILT_DOCKERFILE']).write_bytes(Path(args[args.index('-f') + 1]).read_bytes())
elif args[0] not in {'compose', 'run'}:
    sys.exit('unexpected Docker command: ' + str(args))
'''


class PrebuiltDeploymentTests(unittest.TestCase):
    def run_prebuilt(self, dockerfile, cached_base=PINNED_BASE):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        repo = root / 'repo'
        backend = repo / 'scripts/travel-backend'
        backend.mkdir(parents=True)
        shutil.copyfile(SOURCE_DIR / 'up.sh', backend / 'up.sh')
        shutil.copyfile(SOURCE_DIR / 'config.py', backend / 'config.py')
        (backend / 'probe.py').write_text('# Fixture has no running backend\n')
        (repo / 'apps/api').mkdir(parents=True)
        (repo / 'apps/api/go.mod').write_text('module example.test/api\n\ngo 1.26.0\n')
        (repo / 'deploy').mkdir()
        (repo / 'deploy/Dockerfile.travel-prebuilt').write_text(dockerfile)

        runtime_env = root / 'runtime.env'
        password = 'A' * 32
        runtime_env.write_text(
            'POSTGRES_USER=travel\nPOSTGRES_DB=travel\n'
            f'POSTGRES_PASSWORD={password}\n'
            f'HARNESS_DATABASE_URL=postgres://travel:{password}@db:5432/travel?sslmode=disable\n'
            'SUPABASE_URL=https://fixture.supabase.co\nSUPABASE_ANON_KEY=public-fixture\n'
        )
        runtime_env.chmod(0o600)
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        (bin_dir / 'python3').symlink_to(sys.executable)
        tools = {
            'docker': FAKE_DOCKER,
            'dev-storage-guard': '#!/bin/bash\nif [[ "$1" == new-artifact ]]; then\n'
            '  mkdir "$BUILD_ROOT_FIXTURE" && printf "%s\\n" "$BUILD_ROOT_FIXTURE"\nfi\n',
            'go': '#!/bin/bash\nif [[ "$*" == "env GOVERSION" ]]; then echo go1.26.0; fi\n',
        }
        for name, script in tools.items():
            executable = bin_dir / name
            executable.write_text(script)
            executable.chmod(0o700)

        docker_log = root / 'docker.log'
        built_dockerfile = root / 'built.Dockerfile'
        env = dict(
            PATH=f'{bin_dir}:/usr/bin:/bin',
            GIT_CONFIG_NOSYSTEM='1',
            GIT_CONFIG_GLOBAL=os.devnull,
            TRAVEL_RUNTIME_ENV=str(runtime_env),
            TRAVEL_TESTFLIGHT_FEED_DIR=str(root / 'testflight-feed'),
            TRAVEL_GO_BIN=str(bin_dir / 'go'),
            TRAVEL_BACKUP_DIR=str(root / 'backups'),
            BUILD_ROOT_FIXTURE=str(root / 'artifact'),
            DOCKER_LOG=str(docker_log),
            CACHED_BASE=cached_base,
            BUILT_DOCKERFILE=str(built_dockerfile),
            RUNTIME_BASE='alpine@sha256:' + '0' * 64,
        )

        def git(*args):
            return subprocess.check_output(['git', *args], cwd=repo, env=env, text=True, stderr=subprocess.PIPE)

        git('init', '-q')
        git('add', '.')
        git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', 'commit', '-qm', 'Fixture')
        env['SOURCE_REVISION'] = git('rev-parse', 'HEAD').strip()
        result = subprocess.run(['bash', str(backend / 'up.sh')], env=env, capture_output=True, text=True, timeout=15)
        self.assertTrue((root / 'testflight-feed').is_dir())
        calls = [json.loads(line) for line in docker_log.read_text().splitlines()]
        return result, calls, built_dockerfile

    def test_requested_revision_supplies_base_for_inspection_certificate_check_and_build(self):
        for base in (PINNED_BASE, 'alpine@sha256:' + 'b' * 64):
            with self.subTest(base=base):
                dockerfile = f'# Fixture\nFROM {base}\nWORKDIR /app\n'
                result, calls, built_dockerfile = self.run_prebuilt(dockerfile, cached_base=base)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls[1], ['image', 'inspect', base])
                self.assertEqual(calls[2], ['run', '--rm', '--network', 'none', base, 'test', '-s', '/etc/ssl/cert.pem'])
                self.assertEqual(calls[4][:3], ['build', '--pull=false', '--network=none'])
                self.assertEqual(built_dockerfile.read_text(), dockerfile)

    def test_prebuilt_requires_one_literal_pinned_alpine_base(self):
        for dockerfile in (
            'FROM alpine:latest\n',
            'ARG BASE\nFROM ${BASE}\n',
            f'FROM {PINNED_BASE}\nFROM {PINNED_BASE}\n',
        ):
            with self.subTest(dockerfile=dockerfile):
                result, calls, built_dockerfile = self.run_prebuilt(dockerfile)
                self.assertEqual(result.returncode, 65, result.stderr)
                self.assertEqual(len(calls), 1)
                self.assertFalse(built_dockerfile.exists())

    def test_missing_cached_base_stops_before_certificate_check_and_build(self):
        result, calls, built_dockerfile = self.run_prebuilt(f'FROM {PINNED_BASE}\n', cached_base='')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls[1:], [['image', 'inspect', PINNED_BASE]])
        self.assertFalse(built_dockerfile.exists())
