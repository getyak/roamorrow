#!/usr/bin/env python3
"""Machine-configured TestFlight checks, isolated archives and explicit uploads."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import posixpath
import stat
import zipfile
import re
import shlex
import shutil
import subprocess
import tempfile
import sys

ROOT = Path(__file__).resolve().parents[2]
IDENTIFIER = 'com.solocompass.app'


def atomic_write(path, content):
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent,
                prefix='.' + path.name + '.', delete=False) as output:
            temporary = Path(output.name)
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def run(args, *, cwd=ROOT, env=None, capture=False):
    result = subprocess.run([str(x) for x in args], cwd=cwd, env=env, check=True,
                            stdout=subprocess.PIPE if capture else None, text=True)
    return result.stdout.strip() if capture else None


def read_config(path):
    if not path.is_file() or path.stat().st_mode & 0o077:
        raise ValueError('Private release configuration must exist with permissions 600')
    values = {}
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        key, separator, raw = line.removeprefix('export ').partition('=')
        if not separator or not re.fullmatch(r'[A-Z][A-Z0-9_]*', key):
            raise ValueError('Release configuration must contain literal KEY=value entries')
        words = shlex.split(raw, comments=True)
        values[key] = ' '.join(words)
    return values


def next_version(tags):
    versions = [tuple(map(int, t[1:].split('.'))) for t in tags.splitlines()
                if re.fullmatch(r'v\d+\.\d+\.\d+', t)]
    if not versions:
        raise ValueError('No semantic release tags; provide --version')
    major, minor, patch = max(versions)
    return f'{major}.{minor}.{patch + 1}'


def validate_bundle_info(info, identifier, version, build):
    if (info.get('CFBundleIdentifier'), info.get('CFBundleShortVersionString'), info.get('CFBundleVersion')) != (identifier, version, build):
        raise ValueError('Archived app/widget identity or version mismatch')


def verify_archive(archive, ipa, version, build):
    app = archive / 'Products/Applications/SoloCompass.app'
    for bundle, identifier in [(app, IDENTIFIER),
                               (app / 'PlugIns/SoloCompassWidgets.appex', IDENTIFIER + '.widgets')]:
        validate_bundle_info(plistlib.loads((bundle / 'Info.plist').read_bytes()), identifier, version, build)
    run(['codesign', '--verify', '--deep', '--strict', app])
    try:
        with zipfile.ZipFile(ipa) as exported:
            for item in exported.infolist():
                path = PurePosixPath(item.filename)
                if path.is_absolute() or '..' in path.parts:
                    raise ValueError('Unsafe IPA member path')
                if stat.S_ISLNK(item.external_attr >> 16):
                    link = exported.read(item).decode('utf-8')
                    target = posixpath.normpath(posixpath.join(str(path.parent), link))
                    if not target.startswith('Payload/SoloCompass.app/'):
                        raise ValueError('IPA symlink escapes the app bundle')
            for relative, identifier in [('Info.plist', IDENTIFIER),
                    ('PlugIns/SoloCompassWidgets.appex/Info.plist', IDENTIFIER + '.widgets')]:
                info = plistlib.loads(exported.read('Payload/SoloCompass.app/' + relative))
                validate_bundle_info(info, identifier, version, build)
    except (FileNotFoundError, zipfile.BadZipFile, KeyError, plistlib.InvalidFileException) as error:
        raise ValueError('IPA is not a valid export with the expected app and widget') from error
    with tempfile.TemporaryDirectory(prefix='verify-ipa-', dir=ipa.parent) as temporary:
        run(['ditto', '-x', '-k', ipa, temporary])
        run(['codesign', '--verify', '--deep', '--strict', Path(temporary) / 'Payload/SoloCompass.app'])


def verify_ipa_hash(ipa, expected):
    if hashlib.sha256(ipa.read_bytes()).hexdigest() != expected:
        raise ValueError('IPA changed after archive verification; refusing upload')


def archive_under_session(source, env):
    explicit = env.get('DEV_IOS_SESSION_BIN') or env.get('DEV_IOS_SESSION_HELPER')
    helper = explicit or shutil.which('dev-ios-session', path=env['PATH'])
    if not helper or not Path(helper).is_file() or not os.access(helper, os.X_OK):
        raise ValueError('A working dev-ios-session helper is required for archive builds')
    command = ('bash scripts/generate_secrets.sh && '
               'xcodegen generate --spec apps/ios/project.yml && '
               'bundle exec fastlane archive_beta')
    run([helper, 'run', '--profile', 'primary', '--timeout', '1800', '--', 'bash', '-c', command],
        cwd=source, env=env)


def finalize_publication(receipt, env):
    record = json.loads(receipt.read_text())
    version, sha = record.get('version', ''), record.get('source_commit', '')
    if not record.get('uploaded') or not record.get('archive_verified'):
        raise ValueError('Only a confirmed uploaded archive can finish tag registration')
    if not re.fullmatch(r'\d+\.\d+\.\d+', version) or not re.fullmatch(r'[0-9a-f]{40}', sha):
        raise ValueError('Invalid release record')
    tag = 'v' + version
    refs = run(['git', 'ls-remote', 'origin', 'refs/tags/' + tag, 'refs/tags/' + tag + '^{}'],
               cwd=ROOT, env=env, capture=True)
    rows = dict(reversed(line.split('\t')) for line in refs.splitlines() if line)
    remote_sha = rows.get('refs/tags/' + tag + '^{}') or rows.get('refs/tags/' + tag)
    if remote_sha and remote_sha != sha:
        raise ValueError('Remote release tag belongs to another source commit')
    if not remote_sha:
        local = run(['git', 'tag', '--list', tag], cwd=ROOT, capture=True)
        if local:
            actual = run(['git', 'rev-parse', tag + '^{commit}'], cwd=ROOT, capture=True)
            if actual != sha:
                raise ValueError('Local release tag belongs to another source commit')
        else:
            run(['git', 'tag', '-a', tag, sha, '-m', 'Roamorrow ' + version], cwd=ROOT, env=env)
        run(['git', 'push', 'origin', 'refs/tags/' + tag], cwd=ROOT, env=env)
    record['release_tag'] = tag
    atomic_write(receipt, json.dumps(record, indent=2) + '\n')
    return tag


def apply_status(receipt, result):
    record = json.loads(receipt.read_text())
    expected = {'app_id': '6766460734', 'bundle_id': IDENTIFIER,
                'version': record['version'], 'build': record['build']}
    if any(result.get(key) != value for key, value in expected.items()):
        raise ValueError('Apple status does not match this release record')
    if result.get('found') and not result.get('apple_build_id'):
        raise ValueError('Apple status has no exact build identifier')
    observation = {**result, 'observed_at': datetime.datetime.now(datetime.timezone.utc).isoformat()}
    record['apple'] = observation
    record.setdefault('apple_status_history', []).append(observation)
    if result.get('found') and record.get('upload_attempted') and record.get('archive_verified'):
        record['uploaded'] = True
    atomic_write(receipt, json.dumps(record, indent=2) + '\n')
    return observation


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    os.umask(0o077)
    parser.add_argument('action', choices=['check', 'build', 'publish', 'status', 'finalize'], nargs='?', default='check')
    parser.add_argument('--config', type=Path, default=Path.home() / '.config/roamorrow/testflight/release.env')
    parser.add_argument('--ref', default='origin/main')
    parser.add_argument('--version')
    parser.add_argument('--receipt', type=Path)
    parser.add_argument('--preserve-existing-accounts', action='store_true',
                        help='Build an internal beta using the production Supabase identity project')
    args = parser.parse_args()
    env = os.environ.copy()
    env.update(read_config(args.config.expanduser()))
    env['ROAMORROW_TESTFLIGHT_PRESERVE_ACCOUNTS'] = '1' if args.preserve_existing_accounts else '0'
    env['PATH'] = env.get('ROAMORROW_RUBY_BIN', '') + os.pathsep + env['PATH']
    env.update({'FASTLANE_SKIP_UPDATE_CHECK': '1', 'FASTLANE_HIDE_CHANGELOG': '1',
                'FASTLANE_SKIP_DOCS': '1', 'FASTLANE_OPT_OUT_USAGE': '1'})
    env['BUNDLE_GEMFILE'] = str(ROOT / 'Gemfile')
    # Scope headless Git settings to this release process, including public SPM clones.
    git_settings = {'credential.helper': '', 'http.version': 'HTTP/1.1',
                    'http.lowSpeedLimit': '1024', 'http.lowSpeedTime': '60'}
    ssh_host = env.get('ROAMORROW_GITHUB_SSH_HOST')
    if ssh_host:
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]*', ssh_host):
            raise ValueError('Invalid configured GitHub SSH host alias')
        git_settings[f'url.ssh://git@{ssh_host}/.insteadOf'] = 'https://github.com/'
    base = int(env.get('GIT_CONFIG_COUNT', '0'))
    for index, (key, value) in enumerate(git_settings.items(), base):
        env[f'GIT_CONFIG_KEY_{index}'] = key
        env[f'GIT_CONFIG_VALUE_{index}'] = value
    env['GIT_CONFIG_COUNT'] = str(base + len(git_settings))
    env['GIT_TERMINAL_PROMPT'] = '0'
    keychain = env.get('ROAMORROW_SIGNING_KEYCHAIN')
    password_file = env.get('ROAMORROW_KEYCHAIN_PASSWORD_FILE')
    state = Path.home() / '.local/state/roamorrow'
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    state.chmod(0o700)
    with (state / 'testflight.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('Another Roamorrow release is running on this machine') from None
        pending = state / 'pending-publication'
        if args.action == 'finalize':
            if not args.receipt:
                raise ValueError('finalize requires --receipt')
            finalize_publication(args.receipt, env)
            if pending.exists() and pending.read_text().strip() == str(args.receipt.resolve()):
                pending.unlink()
            print('Version tag finalized; no Apple upload was performed.')
            return
        if args.action == 'publish' and pending.exists():
            raise ValueError('A previous upload needs reconciliation; see ' + pending.read_text().strip())
        if args.action == 'status':
            if not args.receipt:
                raise ValueError('status requires --receipt')
            record = json.loads(args.receipt.read_text())
            with tempfile.TemporaryDirectory(prefix='status-', dir=state) as temporary:
                output = Path(temporary) / 'apple.json'
                env.update({'RELEASE_VERSION': record['version'], 'RELEASE_BUILD_NUMBER': record['build'],
                            'ROAMORROW_STATUS_OUTPUT': str(output)})
                run(['bundle', 'check'], env=env)
                run(['bundle', 'exec', 'fastlane', 'release_status'], env=env)
                observation = apply_status(args.receipt, json.loads(output.read_text()))
                print(json.dumps(observation, indent=2))
            return
        if password_file:
            password = Path(password_file).read_text().strip()
            unlocked = subprocess.run(['security', 'unlock-keychain', '-p', password, keychain],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if unlocked.returncode:
                raise ValueError('Could not unlock the selected signing keychain')
        run(['bundle', 'check'], env=env)
        run(['bundle', 'exec', 'fastlane', 'release_check'], env=env)
        if args.action == 'check':
            return
        processes = run(['ps', '-axo', 'comm='], capture=True)
        if any(Path(p.strip()).name == 'xcodebuild' for p in processes.splitlines()):
            raise ValueError('Another Xcode task is active; retry after it finishes')
        # Fetch updates refs only; the user's active checkout is never changed.
        env['GIT_TERMINAL_PROMPT'] = '0'
        run(['git', 'fetch', 'origin', '--tags'], env=env)
        sha = run(['git', 'rev-parse', '--verify', args.ref + '^{commit}'], capture=True)
        version = args.version or next_version(run(['git', 'tag', '--list', 'v*'], capture=True))
        if not re.fullmatch(r'\d+\.\d+\.\d+', version):
            raise ValueError('Version must be x.y.z')
        if run(['git', 'tag', '--list', 'v' + version], capture=True):
            raise ValueError('This release tag already exists; choose an unused version')
        if args.action == 'publish':
            run(['git', 'var', 'GIT_COMMITTER_IDENT'], env=env, capture=True)
            run(['git', 'push', '--dry-run', 'origin', sha + ':refs/tags/v' + version], env=env)
        build = run(['git', 'rev-list', '--count', sha], capture=True)
        artifact = Path(run(['dev-storage-guard', 'new-artifact', 'roamorrow-testflight'], capture=True))
        source = artifact / 'Source'
        run(['git', 'worktree', 'add', '--detach', source, sha])
        # Carry the release tooling while its change awaits repository integration.
        # The manifest records both application SHA and exact tooling hashes.
        archive_verifier = ROOT / 'scripts/travel-backend/archive_receipt.py'
        tooling = {'testflight.py': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                   'archive_receipt.py': hashlib.sha256(archive_verifier.read_bytes()).hexdigest(),
                   'probe.py': hashlib.sha256(archive_verifier.with_name('probe.py').read_bytes()).hexdigest()}
        for name in ['Fastfile', 'release_config.rb']:
            src = ROOT / 'fastlane' / name
            shutil.copy2(src, source / 'fastlane' / name)
            tooling[name] = hashlib.sha256(src.read_bytes()).hexdigest()
        runtime = Path(env['ROAMORROW_APP_ENV_FILE'])
        if args.preserve_existing_accounts:
            values = read_config(runtime)
            values.update(SOLO_FIRST_PARTY_AUTH='false', DEEPSEEK_API_KEY='', OPENAI_API_KEY='',
                          FOURSQUARE_API_KEY='', OPENWEATHER_API_KEY='')
            atomic_write(source / '.env', ''.join(f'{key}={value}\n' for key, value in values.items()))
        else:
            shutil.copyfile(runtime, source / '.env')
        (source / '.env').chmod(0o600)
        env.update({'RELEASE_VERSION': version, 'RELEASE_BUILD_NUMBER': build,
                    'RELEASE_SOURCE_REVISION': sha,
                    'ROAMORROW_ARCHIVE_VERIFIER': str(archive_verifier),
                    'ROAMORROW_OUTPUT_DIR': str(artifact / 'export'),
                    'ROAMORROW_DERIVED_DATA': str(artifact / 'DerivedData'),
                    'ROAMORROW_ARCHIVE_PATH': str(artifact / 'SoloCompass.xcarchive')})
        manifest = {'source_commit': sha, 'version': version, 'build': build,
                    'tooling_sha256': tooling, 'archive_verified': False, 'uploaded': False,
                    'created_at': datetime.datetime.now(datetime.timezone.utc).isoformat()}
        if args.preserve_existing_accounts:
            manifest['account_provider'] = 'supabase'
        receipt = artifact / 'release.json'
        atomic_write(receipt, json.dumps(manifest, indent=2) + '\n')
        archive_under_session(source, env)
        ipa = artifact / 'export/SoloCompass.ipa'
        verify_archive(artifact / 'SoloCompass.xcarchive', ipa, version, build)
        manifest['archive_verified'] = True
        manifest['ipa_sha256'] = hashlib.sha256(ipa.read_bytes()).hexdigest()
        atomic_write(receipt, json.dumps(manifest, indent=2) + '\n')
        if args.action == 'publish':
            verify_ipa_hash(ipa, manifest['ipa_sha256'])
            manifest['upload_attempted'] = True
            atomic_write(receipt, json.dumps(manifest, indent=2) + '\n')
            atomic_write(pending, str(receipt.resolve()) + '\n')
            env['ROAMORROW_IPA_PATH'] = str(ipa)
            run(['bundle', 'exec', 'fastlane', 'upload_beta'], cwd=source, env=env)
            manifest['uploaded'] = True
            atomic_write(receipt, json.dumps(manifest, indent=2) + '\n')
        if manifest['uploaded']:
            finalize_publication(receipt, env)
            pending.unlink()
        print(f'Release record: {receipt}')
        print('Upload accepted; verify Apple processing and tester availability separately.' if manifest['uploaded']
              else 'Signed archive and IPA verified. Nothing was uploaded.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, subprocess.CalledProcessError) as error:
        # CalledProcessError may contain private command arguments: do not echo it.
        print('Release stopped: ' + (str(error) if isinstance(error, ValueError)
                                    else 'a required setting or release command failed'), file=sys.stderr)
        sys.exit(1)
