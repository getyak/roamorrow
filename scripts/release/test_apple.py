import unittest
from unittest.mock import Mock

from apple import Apple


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
