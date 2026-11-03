"""Read-only Web smoke test; no AI calls, auth mutations or refresh-queue writes."""
import argparse
import json
import re
from urllib.parse import urlsplit
import urllib.error
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def origin_url(raw):
    u = urlsplit(raw)
    if u.username or u.password or u.query or u.fragment or u.path not in ('', '/'):
        raise ValueError('Use an origin only')
    if raw.rstrip('/') not in ('http://127.0.0.1:14300', 'http://127.0.0.1:14301', 'https://roamorrow.com'):
        raise ValueError('Use this project\'s Web origin')
    return raw.rstrip('/')


def run_probe(origin, revision, config_hash, opener=None):
    origin = origin_url(origin)
    if not re.fullmatch('[0-9a-f]{40}', revision) or not re.fullmatch('[0-9a-f]{64}', config_hash):
        raise ValueError('Exact source and public configuration hashes are required')
    opener = opener or urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def get(path, expected=200):
        request = urllib.request.Request(origin + path, headers={'Cache-Control': 'no-cache'})
        try:
            response = opener.open(request, timeout=20)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            if response.code != expected:
                raise RuntimeError('Web HTTP status mismatch at ' + path.split('?')[0])
            data = response.read(2_000_001)
            if len(data) > 2_000_000:
                raise RuntimeError('Oversized Web probe response')
            return data

    health = json.loads(get('/api/health'))
    if health != {'status': 'ready', 'revision': revision, 'publicConfigSha256': config_hash}:
        raise RuntimeError('Web source/configuration does not match this release')
    home = get('/').decode()
    app = get('/app').decode()
    if '<html' not in home or '<html' not in app:
        raise RuntimeError('Web entry did not return HTML')
    asset = re.search(r'(?<![A-Za-z0-9])(/_next/static/[^"<>\s]+?\.js)', app)
    if not asset or not get(asset[1]):
        raise RuntimeError('Built Web JavaScript is not served')
    if b'<svg' not in get('/brand/roamorrow-mark.svg'):
        raise RuntimeError('Public brand asset is not served')
    # No coordinates: validation terminates before database lookup/queue writes.
    get('/api/experiences/nearby', expected=400)
    if b'<html' not in get('/nomads/'):
        raise RuntimeError('Nomads rewrite is not serving HTML')
    return {'sourceRevision': revision, 'publicConfigSha256': config_hash,
            'origin': origin, 'entryPages': True, 'staticAssets': True,
            'apiValidation': True, 'nomadsRewrite': True}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin', required=True)
    parser.add_argument('--revision', required=True)
    parser.add_argument('--config-hash', required=True)
    args = parser.parse_args()
    try:
        result = run_probe(args.origin, args.revision, args.config_hash)
    except (ValueError, OSError, RuntimeError) as error:
        raise SystemExit('Web probe did not pass: ' + type(error).__name__)
    print(json.dumps(result, sort_keys=True))
