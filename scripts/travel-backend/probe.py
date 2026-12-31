#!/usr/bin/env python3
"""Bounded readiness/source/auth-contract probe. No tokens or page body logged."""
import argparse
import json
import urllib.error
import urllib.parse
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def validated_origin(raw, loopback=False):
    u=urllib.parse.urlsplit(raw)
    if u.username or u.password or u.query or u.fragment or u.path not in ['', '/'] or not u.hostname:
        raise ValueError('Expected an origin without credentials, path, query or fragment')
    if loopback:
        if u.scheme!='http' or u.hostname!='127.0.0.1' or u.port!=4437:raise ValueError('Only the owned loopback listener is accepted')
    elif u.scheme!='https' or u.hostname in ['localhost','127.0.0.1','::1']:
        raise ValueError('Public release origin must use HTTPS')
    return raw.rstrip('/')


def check_footprint_discovery(origin, request):
    # Check metadata against the requested origin, including its port.
    # Never follow an advertised URL to decide whether it is trustworthy.
    resource = request('/.well-known/oauth-protected-resource/mcp/footprints')
    if (resource.get('resource') != origin + '/mcp/footprints'
            or resource.get('authorization_servers') != [origin]):
        raise RuntimeError('Footprint MCP resource does not match the release origin')
    metadata = request('/.well-known/oauth-authorization-server')
    expected = {
        'issuer': origin,
        'registration_endpoint': origin + '/oauth/footprints/register',
        'authorization_endpoint': origin + '/oauth/footprints/authorize',
        'token_endpoint': origin + '/oauth/footprints/token',
    }
    if any(metadata.get(key) != value for key, value in expected.items()):
        raise RuntimeError('Footprint MCP authorization does not match the release origin')


def run_probe(origin, revision, opener=None, first_party_auth=False, account_project_fingerprint=None):
    opener=opener or urllib.request.build_opener(NoRedirect())
    def request(path, body=None, expected=200):
        raw=None if body is None else json.dumps(body).encode()
        req=urllib.request.Request(origin+path,data=raw,headers={'Content-Type':'application/json'})
        try:
            response=opener.open(req,timeout=20)
        except urllib.error.HTTPError as e:
            response=e
        with response:
            if response.code!=expected:raise RuntimeError('Contract HTTP status mismatch at '+path)
            data=response.read(256_001)
            if len(data)>256_000:raise RuntimeError('Oversized probe response')
            return json.loads(data) if data else {}
    ready=request('/readyz')
    if ready.get('status')!='ready' or ready.get('revision')!=revision:raise RuntimeError('Backend readiness/revision does not match this release')
    request('/v1/travel/plans',expected=401)
    if first_party_auth:
        settings = request('/auth/v1/settings')
        capabilities = request('/v1/harness/capabilities')
        model_available = capabilities.get('model_provider') == 'openai_agents' or capabilities.get('deepseek') is True
        if settings.get('account_provider') != 'roamorrow' or not all(capabilities.get(key) for key in ('database', 'email_auth')) or not model_available:
            raise RuntimeError('First-party auth or the Companion model is unavailable')
        if origin.startswith('https://'):
            check_footprint_discovery(origin, request)
    if account_project_fingerprint:
        capabilities = request('/v1/harness/capabilities')
        if (capabilities.get('account_project_fingerprint') != account_project_fingerprint
                or capabilities.get('model_provider') != 'openai_agents'
                or not all(capabilities.get(key) for key in ('database', 'email_auth'))):
            raise RuntimeError('OpenAI Harness and the existing account project must match the archive')
        request('/v1/harness/model/completions', body={}, expected=401)
    result=request('/v1/travel/public-source',{'url':'https://www.japan.travel/en/destinations/kansai/kyoto/','maxSourceReads':1,'maxCharacters':1000})
    if result.get('contractVersion')!=1 or result.get('status') not in ['ok','partial'] or not result.get('data',{}).get('contentBlocks'):
        raise RuntimeError('Public source contract not usable')
    return {'ready':True,'sourceRevision':revision,'publicSourceContract':True,'unauthorizedPlansRejected':True}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin',required=True)
    parser.add_argument('--revision',required=True)
    parser.add_argument('--first-party-auth',action='store_true')
    parser.add_argument('--loopback',action='store_true')
    args=parser.parse_args()
    try:
        origin=validated_origin(args.origin,args.loopback)
        result=run_probe(origin,args.revision,first_party_auth=args.first_party_auth)
    except Exception as e:
        # Never print raw network/JSON/provider exceptions or signed URLs.
        raise SystemExit('Backend probe did not pass: '+type(e).__name__)
    print(json.dumps(result))


if __name__=='__main__':main()
