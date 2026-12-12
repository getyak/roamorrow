#!/usr/bin/env python3
"""Verify the actual beta executable contains the expected public configuration."""
import hashlib
import argparse
import base64
import json
import os
from pathlib import Path
import plistlib
import re
import urllib.parse
import zipfile


def load_app_config(path):
    values = {}
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        key, separator, value = line.partition('=')
        if not separator or not re.fullmatch(r'[A-Z][A-Z0-9_]*', key) or key in values:
            raise ValueError('Invalid or duplicate distribution configuration field')
        values[key] = value
    return values


def public_account_key(key):
    if re.fullmatch(r'sb_publishable_[A-Za-z0-9_-]{16,200}', key):
        return True
    try:
        _, payload, _ = key.split('.')
        return json.loads(base64.urlsafe_b64decode(payload + '=' * (-len(payload) % 4))).get('role') == 'anon'
    except (ValueError, AttributeError):
        return False


def validate_app_config(values, preserve_accounts=False):
    expected_auth = 'false' if preserve_accounts else 'true'
    if values.get('SOLO_FIRST_PARTY_AUTH') != expected_auth:
        raise ValueError('A first-party Roamorrow backend is required')
    if any(values.get(key) for key in ('DEEPSEEK_API_KEY', 'OPENAI_API_KEY', 'FOURSQUARE_API_KEY', 'OPENWEATHER_API_KEY')):
        raise ValueError('Distribution config contains a model or provider secret')
    if preserve_accounts:
        provider = urllib.parse.urlsplit(values.get('SUPABASE_URL', ''))
        if (provider.scheme != 'https' or not provider.hostname or not provider.hostname.endswith('.supabase.co')
                or provider.username is not None or provider.password is not None or provider.port is not None
                or provider.path not in ('', '/') or provider.query or provider.fragment
                or not public_account_key(values.get('SUPABASE_ANON_KEY', ''))):
            raise ValueError('A public Supabase account configuration is required')
        legacy_api = urllib.parse.urlsplit(values.get('SOLO_API_BASE_URL', ''))
        if (legacy_api.scheme != 'https' or not legacy_api.hostname or legacy_api.username is not None
                or legacy_api.password is not None or legacy_api.query or legacy_api.fragment):
            raise ValueError('The existing public app backend must be HTTPS')
    elif any(values.get(key) for key in ('SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SOLO_API_BASE_URL')):
        raise ValueError('Distribution config contains an older endpoint or a provider credential')
    origin = values.get('SOLO_HARNESS_BASE_URL', '')
    endpoint = urllib.parse.urlsplit(origin)
    if (endpoint.scheme != 'https' or not endpoint.hostname or endpoint.username is not None
            or endpoint.password is not None or endpoint.path or '?' in origin or '#' in origin
            or any(character.isspace() for character in origin)
            or endpoint.hostname in {'localhost', '127.0.0.1', '::1'}):
        raise ValueError('An explicit HTTPS Roamorrow origin is required')
    return origin


def verify_archive(ipa, values, revision, preserve_accounts=False):
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('Full source revision required')
    origin = validate_app_config(values, preserve_accounts)
    with zipfile.ZipFile(ipa) as archive:
        prefix = 'Payload/SoloCompass.app/'
        info = plistlib.loads(archive.read(prefix + 'Info.plist'))
        executable = info['CFBundleExecutable']
        if info['CFBundleIdentifier'] != 'com.solocompass.app' or '/' in executable:
            raise ValueError('Unexpected app identity')
        if info.get('RoamorrowSourceRevision') != revision:
            raise ValueError('Archive source revision mismatch')
        if info.get('RoamorrowFirstPartyAuth') != values['SOLO_FIRST_PARTY_AUTH']:
            raise ValueError('Archive account provider does not match build config')
        binary = archive.read(prefix + executable)
        if origin.encode() not in binary:
            raise ValueError('Beta executable is missing required public configuration')
        if preserve_accounts and any(values[key].encode() not in binary for key in ('SUPABASE_URL', 'SUPABASE_ANON_KEY')):
            raise ValueError('Beta executable is missing the existing account project')
    return {'sourceRevision': revision, 'bundleId': info['CFBundleIdentifier'],
            'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
            'ipaSHA256': hashlib.sha256(Path(ipa).read_bytes()).hexdigest(),
            'publicBackendOrigin': origin,
            'supabaseConfigurationPresent': preserve_accounts}


def main():
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ipa', type=Path, default=root / 'build/SoloCompass.ipa')
    parser.add_argument('--receipt', type=Path, default=root / 'build/testflight-archive-receipt.json')
    preflight = parser.add_mutually_exclusive_group()
    preflight.add_argument('--check-config', action='store_true', help='Validate the app configuration')
    preflight.add_argument('--check-backend', action='store_true',
                           help='Verify the configured model backend at the expected revision')
    parser.add_argument('--env-file', type=Path, default=root / '.env')
    parser.add_argument('--revision', default=os.environ.get('RELEASE_SOURCE_REVISION', os.environ.get('GITHUB_SHA', '')))
    args = parser.parse_args()
    try:
        values = load_app_config(args.env_file)
        preserve_accounts = os.environ.get('ROAMORROW_TESTFLIGHT_PRESERVE_ACCOUNTS') == '1'
        if args.check_config:
            validate_app_config(values, preserve_accounts)
            print('App and account configuration verified')
            return
        if args.check_backend:
            from probe import run_probe
            origin = validate_app_config(values, preserve_accounts)
            if not re.fullmatch(r'[0-9a-f]{40}', args.revision):
                raise ValueError('Full source revision required')
            if preserve_accounts:
                binding = values['SUPABASE_URL'].rstrip('/') + '\n' + values['SUPABASE_ANON_KEY']
                print(json.dumps(run_probe(origin, args.revision, account_project_fingerprint=hashlib.sha256(binding.encode()).hexdigest())))
            else:
                print(json.dumps(run_probe(origin, args.revision, first_party_auth=True)))
            return
        receipt = verify_archive(args.ipa, values, args.revision, preserve_accounts)
    except Exception as error:
        raise SystemExit('Beta archive verification failed: ' + type(error).__name__)
    args.receipt.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt))


if __name__ == '__main__':
    main()
