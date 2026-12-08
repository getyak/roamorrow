"""Exact-build App Store Connect readback for local TestFlight publishing."""
import argparse
import json
from pathlib import Path
import stat
import os
import time
import urllib.parse
import urllib.request
import jwt
from credentials import validate


class Apple:
    def __init__(self, credential_path):
        path = Path(credential_path)
        if path.is_symlink() or path.stat().st_uid != os.getuid() or stat.S_IMODE(path.stat().st_mode) != 0o600:
            raise ValueError('Private publisher configuration required')
        self.values = validate(json.loads(path.read_text()))

    def request(self, path, query=None, body=None, method='GET'):
        now = int(time.time())
        token = jwt.encode({'iss': self.values['APP_STORE_CONNECT_ISSUER_ID'], 'iat': now,
            'exp': now + 600, 'aud': 'appstoreconnect-v1'}, self.values['APP_STORE_CONNECT_API_KEY_CONTENT'],
            algorithm='ES256', headers={'kid': self.values['APP_STORE_CONNECT_API_KEY_ID'], 'typ': 'JWT'})
        url = 'https://api.appstoreconnect.apple.com' + path
        if query:
            url += '?' + urllib.parse.urlencode(query)
        request = urllib.request.Request(url, method=method,
            headers={'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'},
            data=None if body is None else json.dumps(body).encode())
        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args):
                return None
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=30) as response:
            raw = response.read(5_000_001)
            if len(raw) > 5_000_000:
                raise ValueError('Oversized Apple response')
            return json.loads(raw) if raw else {}

    def app(self):
        apps = self.request('/v1/apps', {'filter[bundleId]': 'com.solocompass.app'})['data']
        if len(apps) != 1 or apps[0]['id'] != '6766460734':
            raise ValueError('Unexpected application ownership')
        return apps[0]['id']

    def build(self, version, number, *, platform='IOS'):
        result = self.request('/v1/builds', {'filter[app]': self.app(), 'filter[version]': number,
            'include': 'preReleaseVersion', 'fields[preReleaseVersions]': 'platform,version', 'limit': 100})
        versions = {entry['id']: entry['attributes']['version'] for entry in result.get('included', [])
                    if entry['type'] == 'preReleaseVersions' and entry['attributes'].get('platform') == platform}
        matches = [build for build in result['data']
                   if versions.get(build['relationships']['preReleaseVersion']['data']['id']) == version]
        if len(matches) > 1:
            raise ValueError('Ambiguous build identity')
        return matches[0] if matches else None

    def beta_detail(self, build_id):
        build_id = urllib.parse.quote(build_id, safe='')
        return self.request(f'/v1/builds/{build_id}/buildBetaDetail')['data']['attributes']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--credentials', required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--build', required=True)
    parser.add_argument('--platform', choices=['IOS', 'MAC_OS'], default='IOS')
    parser.add_argument('--output', required=True)
    parser.add_argument('--wait', action='store_true')
    args = parser.parse_args()
    apple = Apple(args.credentials)
    deadline = time.monotonic() + (1800 if args.wait else 0)
    while True:
        build = apple.build(args.version, args.build, platform=args.platform)
        state = build['attributes']['processingState'] if build else 'NOT_VISIBLE'
        receipt = {'appId': '6766460734', 'bundleId': 'com.solocompass.app',
            'version': args.version, 'build': args.build, 'platform': args.platform, 'processingState': state,
            'appleBuildId': build['id'] if build else None}
        Path(args.output).write_text(json.dumps(receipt, indent=2) + '\n')
        print(json.dumps(receipt), flush=True)
        if state == 'VALID':
            return
        if state in {'FAILED', 'INVALID'} or time.monotonic() >= deadline:
            raise SystemExit(2)
        time.sleep(30)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        raise SystemExit('Apple readback failed: ' + type(error).__name__ + '; credentials withheld')
