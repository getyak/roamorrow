#!/usr/bin/env python3
"""Verify the actual beta executable contains the expected public configuration."""
import hashlib
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import zipfile


def verify_archive(ipa, values, revision):
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('Full source revision required')
    local_auth = values.get('SOLO_FIRST_PARTY_AUTH') == 'true'
    fields = ['SOLO_HARNESS_BASE_URL'] if local_auth else ['SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SOLO_HARNESS_BASE_URL']
    if any(not values.get(key) for key in fields):
        raise ValueError('Required public configuration missing')
    with zipfile.ZipFile(ipa) as archive:
        prefix = 'Payload/SoloCompass.app/'
        info = plistlib.loads(archive.read(prefix + 'Info.plist'))
        executable = info['CFBundleExecutable']
        if info['CFBundleIdentifier'] != 'com.solocompass.app' or '/' in executable:
            raise ValueError('Unexpected app identity')
        if info.get('RoamorrowSourceRevision') != revision:
            raise ValueError('Archive source revision mismatch')
        if (info.get('RoamorrowFirstPartyAuth') == 'true') != local_auth:
            raise ValueError('Archive account provider does not match build config')
        binary = archive.read(prefix + executable)
        if any(values[key].encode() not in binary for key in fields):
            raise ValueError('Beta executable is missing required public configuration')
    return {'sourceRevision': revision, 'bundleId': info['CFBundleIdentifier'],
            'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
            'ipaSHA256': hashlib.sha256(Path(ipa).read_bytes()).hexdigest(),
            'publicBackendOrigin': values['SOLO_HARNESS_BASE_URL'],
            'supabaseConfigurationPresent': not local_auth}


def main():
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ipa', type=Path, default=root / 'build/SoloCompass.ipa')
    parser.add_argument('--receipt', type=Path, default=root / 'build/testflight-archive-receipt.json')
    parser.add_argument('--env-file', type=Path, default=root / '.env')
    parser.add_argument('--revision', default=os.environ.get('RELEASE_SOURCE_REVISION', os.environ.get('GITHUB_SHA', '')))
    args = parser.parse_args()
    values = dict(line.split('=', 1) for line in args.env_file.read_text().splitlines()
                  if '=' in line and not line.startswith('#'))
    try:
        receipt = verify_archive(args.ipa, values, args.revision)
    except Exception as error:
        raise SystemExit('Beta archive verification failed: ' + type(error).__name__)
    args.receipt.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt))


if __name__ == '__main__':
    main()
