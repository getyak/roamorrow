from datetime import datetime, timezone
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock

from testflight_feed import publish_update, read_update


class TestFlightFeedTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 12, 2, tzinfo=timezone.utc)
        self.apple = Mock()
        self.apple.build.return_value = {'id': 'exact-build', 'attributes': {
            'version': '21', 'processingState': 'VALID', 'expired': False,
            'expirationDate': '2026-12-30T12:30:00-08:00', 'minOsVersion': '17.0',
        }}
        self.apple.beta_detail.return_value = {'internalBuildState': 'IN_BETA_TESTING'}

    def test_only_an_exact_build_available_for_testing_can_be_announced(self):
        self.apple.beta_detail.return_value = {'internalBuildState': 'READY_FOR_BETA_TESTING'}
        self.assertIsNone(read_update(self.apple, '1.0.9', '21', now=self.now))
        self.apple.build.assert_called_once_with('1.0.9', '21')
        self.apple.beta_detail.assert_called_once_with('exact-build')

    def test_builds_with_an_expiry_in_the_past_are_ignored(self):
        self.apple.build.return_value['attributes']['expirationDate'] = '2026-12-01T00:00:00Z'
        self.assertIsNone(read_update(self.apple, '1.0.9', '21', now=self.now))

    def test_feed_is_idempotent_and_cannot_be_replaced_by_an_older_release(self):
        newer = read_update(self.apple, '1.0.10', '21', now=self.now)
        older = read_update(self.apple, '1.0.9', '21', now=self.now)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'latest.json'
            self.assertTrue(publish_update(path, newer))
            self.assertTrue(publish_update(path, newer))
            self.assertFalse(publish_update(path, older))
            self.assertEqual(json.loads(path.read_text()), {
                'version': '1.0.10', 'build': '21', 'minimumOS': '17.0', 'expiresAt': 1798662600,
            })
