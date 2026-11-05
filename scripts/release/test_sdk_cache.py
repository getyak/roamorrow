import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import sdk_cache


class SDKCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.pins = {'pins': [{'identity': 'sentry-cocoa', 'location': 'https://github.com/getsentry/sentry-cocoa',
            'state': {'version': '8.58.2', 'revision': 'a' * 40}}]}
        self.pin_file = self.root / 'pins.json'
        self.pin_file.write_text(json.dumps(self.pins))
        (self.root / 'Package.resolved').write_text(json.dumps(self.pins))

    def test_sdk_mapping_preserves_existing_git_configuration(self):
        original = {'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': 'fixture.setting', 'GIT_CONFIG_VALUE_0': 'retained'}
        with patch.object(sdk_cache, 'run_git', return_value='a' * 40):
            env = sdk_cache.environment(self.pin_file, self.root, original)
        self.assertEqual(env['GIT_CONFIG_VALUE_0'], 'retained')
        self.assertEqual(env['GIT_CONFIG_COUNT'], '3')
        self.assertEqual(env['IOS_XCODE_JOBS'], '2')
        self.assertEqual(original['GIT_CONFIG_COUNT'], '1')

    def test_changed_pins_or_missing_exact_commit_are_rejected(self):
        (self.root / 'Package.resolved').write_text(json.dumps({'pins': []}))
        with self.assertRaises(ValueError):
            sdk_cache.environment(self.pin_file, self.root, {})
        (self.root / 'Package.resolved').write_text(json.dumps(self.pins))
        with patch.object(sdk_cache, 'run_git', return_value='b' * 40), self.assertRaises(ValueError):
            sdk_cache.environment(self.pin_file, self.root, {})

    def test_corrupt_binary_cache_is_rejected_without_overwrite_or_download(self):
        (self.root / 'mirrors/sentry-cocoa.git').mkdir(parents=True)
        url = 'https://github.com/getsentry/sentry-cocoa/releases/download/8.58.2/Fixture.zip'
        expected = hashlib.sha256(b'expected fixture ZIP').hexdigest()
        manifest = 'url: "' + url + '", checksum: "' + expected + '"'
        entry = self.root / 'package-cache/artifacts/https___github_com_getsentry_sentry_cocoa_releases_download_8_58_2_Fixture_zip'
        entry.parent.mkdir(parents=True)
        entry.write_bytes(b'corrupt fixture ZIP')
        def git(*args, **kwargs):
            return manifest if 'show' in args else 'a' * 40
        with patch.object(sdk_cache, 'run_git', side_effect=git), patch.object(sdk_cache.subprocess, 'run') as download:
            with self.assertRaises(ValueError):
                sdk_cache.prepare(self.pin_file, self.root)
        download.assert_not_called()
        self.assertEqual(entry.read_bytes(), b'corrupt fixture ZIP')
