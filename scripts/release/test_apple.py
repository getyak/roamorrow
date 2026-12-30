import unittest
import tempfile
import subprocess
import os
import sys
from types import SimpleNamespace
from unittest.mock import Mock, patch
from pathlib import Path
import publish
from apple import Apple
from publish import next_version, prepare_env, probe_backend, matching_archive, check_source


class LocalPublisherTests(unittest.TestCase):
    def test_untracked_swift_cannot_enter_an_archive_with_a_clean_revision(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            def git(*args):
                return subprocess.check_output(['git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', *args], cwd=root, text=True, stderr=subprocess.DEVNULL).strip()
            git('init')
            (root / '.gitignore').write_text('.env\nGeneratedSecrets.swift\n')
            git('add', '.gitignore')
            git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', 'commit', '-m', 'fixture')
            revision = git('rev-parse', 'HEAD')
            (root / '.env').write_text('PUBLIC_FIXTURE=1\n')
            check_source(root, revision)
            (root / 'Scratch.swift').write_text('// untracked compile input\n')
            with self.assertRaises(ValueError):
                check_source(root, revision)
    def test_retained_archive_must_match_source_version_and_build(self):
        release = {'sourceRevision': 'a' * 40, 'version': '1.0.1', 'build': '10',
                   'origin': 'https://api.example.test'}
        actual = dict(release, publicBackendOrigin=release['origin'], ipaSHA256='fixture')
        self.assertTrue(matching_archive(release, actual))
        for key, value in [('sourceRevision', 'b' * 40), ('version', '1.0.2'), ('build', '11'),
                           ('publicBackendOrigin', 'https://wrong.example.test')]:
            self.assertFalse(matching_archive(release, dict(actual, **{key: value})))
    def test_version_uses_numeric_tags_and_ignores_other_names(self):
        self.assertEqual(next_version('v1.0.9\nv1.0.10\nother\nv1.0.2-extra'), '1.0.11')

    def test_distribution_requires_first_party_model_access(self):
        revision = 'a' * 40
        origin = 'https://api.example.test'
        probe_record = {'ready': True, 'sourceRevision': revision}
        backend = SimpleNamespace(validated_origin=Mock(return_value=origin),
                                  run_probe=Mock(return_value=probe_record))
        with patch.object(publish, 'module', return_value=backend):
            self.assertEqual(probe_backend(origin, revision), (origin, probe_record))
            backend.run_probe.assert_called_once_with(origin, revision, first_party_auth=True)
            backend.run_probe.side_effect = RuntimeError('First-party model unavailable')
            with self.assertRaisesRegex(RuntimeError, 'First-party'):
                probe_backend(origin, revision)

    def test_distributable_config_uses_only_roamorrow_model_access(self):
        env = prepare_env('https://api.example.test')
        self.assertIn('SOLO_FIRST_PARTY_AUTH=true\n', env)
        self.assertIn('SOLO_HARNESS_BASE_URL=https://api.example.test\n', env)
        self.assertIn('DEEPSEEK_API_KEY=\n', env)
        self.assertIn('SUPABASE_ANON_KEY=\n', env)
        self.assertEqual({line for line in env.splitlines() if not line.endswith('=')}, {
            'SOLO_FIRST_PARTY_AUTH=true', 'SOLO_HARNESS_BASE_URL=https://api.example.test',
            'DEVELOPMENT_TEAM=6RG2F8YY59',
        })

    def test_exact_marketing_version_is_required_even_when_build_number_matches(self):
        api = Apple.__new__(Apple)
        api.app = lambda: '6766460734'
        api.request = lambda *args: {'data': [{'id': 'old-build', 'attributes': {'version': '10'},
            'relationships': {'preReleaseVersion': {'data': {'id': 'old-version'}}}}],
            'included': [{'id': 'old-version', 'type': 'preReleaseVersions', 'attributes': {'version': '1.0.1', 'platform': 'IOS'}}]}
        self.assertIsNone(api.build('1.0.2', '10'))
        self.assertEqual(api.build('1.0.1', '10')['id'], 'old-build')

    def test_another_application_is_never_used_as_fallback(self):
        api = Apple.__new__(Apple)
        api.request = lambda *args: {'data': [{'id': 'other-project'}]}
        with self.assertRaises(ValueError):
            api.app()


class LocalPublisherResourceTests(unittest.TestCase):
    def run_preflight(self, resource_exit=0, audit_exit=0, paused=False, free_gib=41, free_bytes=None):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            tools = home / 'bin'
            tools.mkdir()
            marker = home / 'source-validation-reached'
            scripts = {
                'dev-storage-guard': '''#!/bin/sh
if [ "$1" = resources ]; then
    printf 'Resources: synthetic fixture\\n'
    if [ "$ROAMORROW_RESOURCE_FIXTURE_EXIT" = 2 ]; then
        printf 'RESOURCE WARNING: synthetic diagnostic warning\\n'
    fi
    exit "$ROAMORROW_RESOURCE_FIXTURE_EXIT"
fi
if [ "$1" = audit ]; then exit "$ROAMORROW_AUDIT_FIXTURE_EXIT"; fi
exit 19
''',
                'git': '''#!/bin/sh
if [ "$1" = status ]; then exit 0; fi
if [ "$1" = fetch ]; then
    : > "$ROAMORROW_RESOURCE_FIXTURE_MARKER"
    exit 17
fi
exit 18
''',
            }
            for name, content in scripts.items():
                path = tools / name
                path.write_text(content)
                path.chmod(0o700)
            if paused:
                (home / '.agent-pause').write_text('fixture pause')
            fixture = {
                'PATH': str(tools) + os.pathsep + os.environ.get('PATH', ''),
                'ROAMORROW_RESOURCE_FIXTURE_EXIT': str(resource_exit),
                'ROAMORROW_AUDIT_FIXTURE_EXIT': str(audit_exit),
                'ROAMORROW_RESOURCE_FIXTURE_MARKER': str(marker),
            }
            opened = []
            original_open = Path.open
            def tracked_open(path, *args, **kwargs):
                stream = original_open(path, *args, **kwargs)
                opened.append(stream)
                return stream
            error = None
            try:
                with patch.object(Path, 'home', return_value=home), \
                        patch.object(Path, 'open', tracked_open), \
                        patch.object(publish.shutil, 'disk_usage', return_value=SimpleNamespace(free=free_gib * 1024**3 if free_bytes is None else free_bytes)), \
                        patch.dict(os.environ, fixture), \
                        patch.object(sys, 'argv', ['publish.py', '--app-env', str(home / 'app.env'), '--backend-origin', 'https://api.example.test']), \
                        patch.object(publish, 'Apple') as apple:
                    try:
                        publish.main()
                    except Exception as caught:
                        error = caught
                    apple.assert_not_called()
            finally:
                for stream in opened:
                    if not stream.closed:
                        stream.close()
            return error, marker.exists()

    def test_healthy_resources_reach_source_validation(self):
        error, reached = self.run_preflight()
        self.assertIsInstance(error, subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 17)
        self.assertTrue(reached)

    def test_resource_diagnostic_exit_reaches_source_validation(self):
        error, reached = self.run_preflight(resource_exit=2)
        self.assertIsInstance(error, subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 17)
        self.assertTrue(reached)

    def test_resource_and_audit_diagnostics_reach_source_validation(self):
        error, reached = self.run_preflight(resource_exit=2, audit_exit=2)
        self.assertIsInstance(error, subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 17)
        self.assertTrue(reached)

    def test_resource_warning_at_disk_minimum_reaches_source_validation(self):
        error, reached = self.run_preflight(resource_exit=2, free_gib=10)
        self.assertIsInstance(error, subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 17)
        self.assertTrue(reached)

    def test_resource_inspection_failure_stops_before_source_validation(self):
        for code in [1, 3, 127]:
            with self.subTest(code=code):
                error, reached = self.run_preflight(resource_exit=code)
                self.assertIsInstance(error, (RuntimeError, subprocess.CalledProcessError))
                self.assertFalse(reached)

    def test_resource_warning_does_not_bypass_pause(self):
        error, reached = self.run_preflight(resource_exit=2, paused=True)
        self.assertIsInstance(error, RuntimeError)
        self.assertIn('pause', str(error).lower())
        self.assertFalse(reached)

    def test_resource_warning_does_not_bypass_disk_minimum(self):
        error, reached = self.run_preflight(resource_exit=2, free_gib=9)
        self.assertIsInstance(error, (RuntimeError, subprocess.CalledProcessError))
        self.assertFalse(reached)

    def test_one_byte_below_disk_minimum_stops_before_source_validation(self):
        error, reached = self.run_preflight(resource_exit=2, free_bytes=10 * 1024**3 - 1)
        self.assertIsInstance(error, RuntimeError)
        self.assertFalse(reached)

    def test_audit_failure_still_stops_before_source_validation(self):
        error, reached = self.run_preflight(audit_exit=1)
        self.assertIsInstance(error, RuntimeError)
        self.assertFalse(reached)


def build(build_id, prerelease_id):
    return {'id': build_id, 'relationships': {'preReleaseVersion': {'data': {'id': prerelease_id}}}}


def version(version_id, platform):
    return {'type': 'preReleaseVersions', 'id': version_id,
            'attributes': {'version': '0.1.355', 'platform': platform}}


class AppleBuildTests(unittest.TestCase):
    def setUp(self):
        self.apple = Apple.__new__(Apple)
        self.apple.app = Mock(return_value='6766460734')
        self.apple.request = Mock(return_value={
            'data': [build('mac-build', 'mac-version'), build('ios-build', 'ios-version')],
            'included': [version('mac-version', 'MAC_OS'), version('ios-version', 'IOS')],
        })

    def test_same_version_and_number_resolve_by_platform(self):
        self.assertEqual(self.apple.build('0.1.355', '2046')['id'], 'ios-build')
        self.assertEqual(self.apple.build('0.1.355', '2046', platform='MAC_OS')['id'], 'mac-build')

    def test_mac_build_cannot_be_reported_by_the_ios_update_feed(self):
        self.apple.request.return_value['data'].pop()
        self.assertIsNone(self.apple.build('0.1.355', '2046'))
