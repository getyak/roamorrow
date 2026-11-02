"""Use verified official SDK mirrors without modifying global Git configuration."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def run_git(*args, timeout=90):
    return subprocess.check_output(['git', '-c', 'http.version=HTTP/1.1', '-c', 'http.lowSpeedLimit=1024',
        '-c', 'http.lowSpeedTime=20', *args], stderr=subprocess.DEVNULL, text=True, timeout=timeout).strip()


def prepare(pin_file, cache_root):
    cache = Path(cache_root).absolute()
    mirrors = cache / 'mirrors'
    mirrors.mkdir(parents=True, exist_ok=True, mode=0o700)
    pins = json.loads(Path(pin_file).read_text())['pins']
    for pin in pins:
        name, url = pin['identity'], pin['location']
        revision, version = pin['state']['revision'], pin['state']['version']
        if not re.fullmatch('[a-z0-9-]+', name) or not url.startswith('https://github.com/') or any(c in url for c in ['@', '?', '#']):
            raise ValueError('Unexpected SDK origin')
        target = mirrors / (name + '.git')
        if not target.exists():
            # Preserve the official version tag and its object; never create a
            # tag ourselves or substitute a different SDK/version.
            refs = run_git('ls-remote', '--tags', url, 'refs/tags/' + version, 'refs/tags/' + version + '^{}',
                           'refs/tags/v' + version, 'refs/tags/v' + version + '^{}', timeout=30)
            matching = [ref.removesuffix('^{}') for line in refs.splitlines()
                        for oid, ref in [line.split()] if oid == revision]
            if not matching:
                raise ValueError('Official SDK tag differs from pinned commit')
            with tempfile.TemporaryDirectory(dir=mirrors) as temporary:
                staged = Path(temporary) / 'mirror.git'
                run_git('init', '--bare', str(staged))
                run_git('--git-dir', str(staged), 'remote', 'add', 'origin', url)
                run_git('--git-dir', str(staged), 'fetch', '--depth=1', '--no-tags', 'origin', matching[0] + ':' + matching[0])
                if run_git('--git-dir', str(staged), 'rev-parse', revision + '^{commit}') != revision:
                    raise ValueError('Fetched SDK commit mismatch')
                os.rename(staged, target)
        if run_git('--git-dir', str(target), 'rev-parse', revision + '^{commit}') != revision:
            raise ValueError('SDK cache commit mismatch')
        if name == 'sentry-cocoa':
            manifest = run_git('--git-dir', str(target), 'show', revision + ':Package.swift')
            binaries = re.findall(r'url:\s*"([^"]+\.zip)",\s*checksum:\s*"([0-9a-f]{64})"', manifest)
            if not binaries:
                raise ValueError('Unrecognized pinned Sentry manifest')
            artifacts = cache / 'package-cache/artifacts'
            artifacts.mkdir(parents=True, exist_ok=True)
            for binary_url, expected in binaries:
                if not binary_url.startswith('https://github.com/getsentry/sentry-cocoa/releases/download/'):
                    raise ValueError('Unexpected binary SDK origin')
                entry = artifacts / re.sub(r'[^A-Za-z0-9_]', '_', binary_url)
                if not entry.exists():
                    with tempfile.TemporaryDirectory(dir=cache) as temporary:
                        part = Path(temporary) / 'artifact.zip'
                        subprocess.run(['curl', '--fail', '--silent', '--show-error', '--location', '--connect-timeout', '10',
                            '--max-time', '180', '--output', str(part), binary_url], check=True, stdout=subprocess.DEVNULL)
                        if hashlib.sha256(part.read_bytes()).hexdigest() != expected:
                            raise ValueError('Official binary SDK checksum mismatch')
                        os.replace(part, entry)
                if hashlib.sha256(entry.read_bytes()).hexdigest() != expected:
                    raise ValueError('Cached binary SDK checksum mismatch')
        print('Verified official SDK: ' + name + ' ' + version, flush=True)
    shutil.copy2(pin_file, cache / 'Package.resolved')


def environment(pin_file, cache_root, base_environment):
    env = dict(base_environment)
    if cache_root is None:
        return env
    cache = Path(cache_root).absolute()
    canonical = json.loads(Path(pin_file).read_text())['pins']
    if canonical != json.loads((cache / 'Package.resolved').read_text())['pins']:
        raise ValueError('SDK cache belongs to different dependency pins')
    count = int(env.get('GIT_CONFIG_COUNT', '0'))
    for pin in canonical:
        mirror = cache / 'mirrors' / (pin['identity'] + '.git')
        revision = pin['state']['revision']
        if run_git('--git-dir', str(mirror), 'rev-parse', revision + '^{commit}') != revision:
            raise ValueError('SDK mirror does not match the committed lock')
        for url in sorted({pin['location'], pin['location'].removesuffix('.git'), pin['location'].removesuffix('.git') + '.git'}):
            env['GIT_CONFIG_KEY_' + str(count)] = 'url.' + mirror.as_uri() + '.insteadOf'
            env['GIT_CONFIG_VALUE_' + str(count)] = url
            count += 1
    env['GIT_CONFIG_COUNT'] = str(count)
    env['ROAMORROW_SWIFT_PACKAGE_CACHE'] = str(cache / 'package-cache')
    env['IOS_XCODE_JOBS'] = '2'
    return env


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pins', required=True)
    parser.add_argument('--cache-root', required=True)
    args = parser.parse_args()
    try:
        prepare(args.pins, args.cache_root)
    except Exception as error:
        raise SystemExit('Official SDK cache preparation stopped: ' + type(error).__name__)
