import unittest
import tempfile
import subprocess
from pathlib import Path
from apple import Apple
from publish import next_version, prepare_env, matching_archive, check_source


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
        release = {'sourceRevision': 'a'*40, 'version': '1.0.1', 'build': '10'}
        self.assertTrue(matching_archive(release, dict(release, ipaSHA256='fixture')))
        for key, value in [('sourceRevision', 'b'*40), ('version', '1.0.2'), ('build', '11')]:
            self.assertFalse(matching_archive(release, dict(release, **{key: value})))
    def test_version_uses_numeric_tags_and_ignores_other_names(self):
        self.assertEqual(next_version('v1.0.9\nv1.0.10\nother\nv1.0.2-extra'), '1.0.11')

    def test_distributable_config_excludes_private_provider_keys(self):
        env = prepare_env({'SUPABASE_URL': 'https://fixture.supabase.co', 'SUPABASE_ANON_KEY': 'public-fixture'},
                          {'AMAP_API_KEY': 'sdk-fixture', 'DEEPSEEK_API_KEY': 'private-fixture'}, 'https://api.example.test')
        self.assertIn('DEEPSEEK_API_KEY=\n', env)
        self.assertNotIn('private-fixture', env)

    def test_exact_marketing_version_is_required_even_when_build_number_matches(self):
        api = Apple.__new__(Apple)
        api.app = lambda: '6766460734'
        api.request = lambda *args: {'data': [{'id': 'old-build', 'attributes': {'version': '10'},
            'relationships': {'preReleaseVersion': {'data': {'id': 'old-version'}}}}],
            'included': [{'id': 'old-version', 'type': 'preReleaseVersions', 'attributes': {'version': '1.0.1'}}]}
        self.assertIsNone(api.build('1.0.2', '10'))
        self.assertEqual(api.build('1.0.1', '10')['id'], 'old-build')

    def test_another_application_is_never_used_as_fallback(self):
        api = Apple.__new__(Apple)
        api.request = lambda *args: {'data': [{'id': 'other-project'}]}
        with self.assertRaises(ValueError):
            api.app()
