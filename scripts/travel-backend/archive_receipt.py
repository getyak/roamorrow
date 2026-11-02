#!/usr/bin/env python3
"""Verify the actual beta executable contains the expected public configuration."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import zipfile


def verify_archive(ipa, values, revision):
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('Full source revision required')
    fields = ['SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SOLO_HARNESS_BASE_URL']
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
        binary = archive.read(prefix + executable)
        if any(values[key].encode() not in binary for key in fields):
            raise ValueError('Beta executable is missing required public configuration')
    return {'sourceRevision': revision, 'bundleId': info['CFBundleIdentifier'],
            'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
            'ipaSHA256': hashlib.sha256(Path(ipa).read_bytes()).hexdigest(),
            'publicBackendOrigin': values['SOLO_HARNESS_BASE_URL'],
            'supabaseConfigurationPresent': True}


def main():
    root = Path(__file__).resolve().parents[2]
    values = dict(line.split('=', 1) for line in (root / '.env').read_text().splitlines()
                  if '=' in line and not line.startswith('#'))
    try:
        receipt = verify_archive(root / 'build/SoloCompass.ipa', values, os.environ.get('RELEASE_SOURCE_REVISION', os.environ.get('GITHUB_SHA', '')))
    except Exception as error:
        raise SystemExit('Beta archive verification failed: ' + type(error).__name__)
    (root / 'build/testflight-archive-receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt))


if __name__ == '__main__':
    main()
