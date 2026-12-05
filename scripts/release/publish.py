"""Local backend -> signed archive -> exact TestFlight build, with durable evidence."""
import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
from apple import Apple
from credentials import private_write
from sdk_cache import environment as sdk_environment
from testflight_feed import sync_update

ROOT = Path(__file__).resolve().parents[2]
ORIGIN = 'https://smile-m4-minimac-mini.tail25e61f.ts.net:10000'


def command(args, cwd=ROOT, env=None, log=None):
    if log:
        with Path(log).open('w') as stream:
            subprocess.run(args, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT, check=True)
        return ''
    return subprocess.check_output(args, cwd=cwd, env=env, text=True).strip()


def module(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


def next_version(tags):
    versions = [tuple(map(int, match.groups())) for tag in tags.splitlines()
                if (match := re.fullmatch(r'v(\d+)\.(\d+)\.(\d+)', tag))]
    latest = max(versions) if versions else (1, 0, 0)
    return '.'.join(map(str, (*latest[:2], latest[2] + 1)))


def prepare_env(runtime, app_config, origin):
    # Deliberately exclude private provider keys from a distributable client.
    values = {key: '' for key in ['DEEPSEEK_API_KEY', 'SENTRY_DSN', 'FOURSQUARE_API_KEY',
        'OPENWEATHER_API_KEY', 'SOLO_API_BASE_URL']}
    first_party = runtime.get('HARNESS_FIRST_PARTY_AUTH') == 'true'
    values.update(DEEPSEEK_BASE_URL='https://api.deepseek.com/v1', DEEPSEEK_MODEL='deepseek-flash',
        SUPABASE_URL='' if first_party else runtime['SUPABASE_URL'],
        SUPABASE_ANON_KEY='' if first_party else runtime['SUPABASE_ANON_KEY'],
        SOLO_FIRST_PARTY_AUTH='true' if first_party else 'false',
        SOLO_HARNESS_BASE_URL=origin, AMAP_API_KEY=app_config.get('AMAP_API_KEY', ''),
        DEVELOPMENT_TEAM='6RG2F8YY59')
    if any('\n' in value or '\r' in value for value in values.values()):
        raise ValueError('Nonliteral application configuration')
    return ''.join(key + '=' + value + '\n' for key, value in values.items())


def matching_archive(receipt, actual):
    return all(receipt.get(key) == actual.get(key) for key in ['sourceRevision', 'version', 'build'])


def check_source(source, revision):
    if source.is_symlink() or command(['git', 'rev-parse', 'HEAD'], cwd=source) != revision or command(['git', 'status', '--porcelain'], cwd=source):
        raise ValueError('Build source changed; existing work is preserved')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--credentials', default=str(Path.home() / '.config/roamorrow/release/publisher.json'))
    parser.add_argument('--runtime-env', default=str(Path.home() / '.config/roamorrow/travel-backend/runtime.env'))
    parser.add_argument('--app-env', required=True, help='Existing project .env; only the public Amap SDK key is read')
    parser.add_argument('--go', help='Verified Go executable when deploying the Mac beta backend')
    parser.add_argument('--backend-origin', help='Already deployed HTTPS backend at the reviewed source revision')
    parser.add_argument('--artifact-dir', help='Reuse an existing registered local-release artifact')
    parser.add_argument('--upload', action='store_true')
    parser.add_argument('--sdk-cache', help='Verified task-owned official SDK cache; versions must match the committed lock')
    args = parser.parse_args()
    lock_path = Path.home() / '.local/share/roamorrow/local-publish.lock'
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock = lock_path.open('a')
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if (Path.home() / '.agent-pause').exists():
        raise RuntimeError('Host resource pause is active')
    resources = subprocess.run(['dev-storage-guard', 'resources'], text=True, capture_output=True)
    # The host helper uses exit 2 for diagnostic warnings. Preserve them in
    # the receipt; the pause, disk and shared-session gates remain mandatory.
    if resources.returncode not in (0, 2):
        raise RuntimeError('Host resource inspection could not run')
    resource_report = resources.stdout.strip()
    if resources.stderr.strip():
        resource_report += '\n' + resources.stderr.strip()
    audit = subprocess.run(['dev-storage-guard', 'audit'], text=True, capture_output=True)
    if audit.returncode not in (0, 2):
        raise RuntimeError('Host audit could not run')
    if shutil.disk_usage(ROOT).free < 10 * 1024**3:
        raise RuntimeError('Local release needs at least 10 GiB free before building')
    if command(['git', 'status', '--porcelain']):
        raise ValueError('Use a clean reviewed checkout')
    command(['git', 'fetch', '--prune', 'origin'])
    revision = command(['git', 'rev-parse', 'HEAD'])
    if revision != command(['git', 'rev-parse', 'origin/main']):
        raise ValueError('Local publishing requires the reviewed merged main revision')
    apple = Apple(args.credentials)
    apple.app()  # Real read-only ownership check before any build or upload.
    values = apple.values
    runtime = module(ROOT / 'scripts/travel-backend/config.py', 'runtime_config').load_runtime(args.runtime_env)
    first_party = runtime.get('HARNESS_FIRST_PARTY_AUTH') == 'true'
    probe = module(ROOT / 'scripts/travel-backend/probe.py', 'backend_probe')
    origin = probe.validated_origin(args.backend_origin or ORIGIN)
    if first_party and (args.backend_origin is None or origin == ORIGIN):
        raise ValueError('First-party releases require the independently deployed backend origin')
    if not args.backend_origin and not args.go:
        raise ValueError('--go is required when deploying the Mac beta backend')
    app_config = dict(line.split('=', 1) for line in Path(args.app_env).read_text().splitlines()
                      if '=' in line and not line.startswith('#'))
    out = Path(args.artifact_dir or command(['dev-storage-guard', 'new-artifact', 'roamorrow-local-testflight'])).resolve()
    out.mkdir(exist_ok=True, mode=0o700)
    if not out.name.startswith('ai-test-roamorrow-local-testflight.') or out.stat().st_uid != os.getuid():
        raise ValueError('Reuse only a task-owned registered release artifact')
    (out / 'host-resources.txt').write_text(resource_report + '\n' + audit.stdout)
    metadata = out / 'local-publish.json'
    if metadata.exists():
        receipt = json.loads(metadata.read_text())
        if receipt['sourceRevision'] != revision or receipt['origin'] != origin:
            raise ValueError('Artifact belongs to another revision or backend')
    else:
        receipt = {'sourceRevision': revision, 'version': next_version(command(['git', 'tag', '--list', 'v*'])),
                   'build': command(['git', 'rev-list', '--count', 'HEAD']), 'origin': origin}
        metadata.write_text(json.dumps(receipt, indent=2) + '\n')
    if not args.backend_origin:
        backend_source = Path.home() / '.local/share/roamorrow/backend-releases' / revision
        if not backend_source.exists():
            backend_source.parent.mkdir(parents=True, exist_ok=True)
            command(['git', 'worktree', 'add', '--detach', str(backend_source), revision])
        env = dict(os.environ, TRAVEL_RUNTIME_ENV=args.runtime_env, SOURCE_REVISION=revision,
                   TRAVEL_PUBLIC_ORIGIN=origin, TRAVEL_GO_BIN=str(Path(args.go).resolve()))
        command(['bash', 'scripts/travel-backend/up.sh'], cwd=backend_source, env=env, log=out / 'backend-deploy.log')
    probe_args = [sys.executable, 'scripts/travel-backend/probe.py', '--origin', origin, '--revision', revision]
    if first_party:
        probe_args.append('--first-party-auth')
    command(probe_args, log=out / 'public-probe.log')
    source = out / 'Source'
    if not source.exists():
        command(['git', 'worktree', 'add', '--detach', str(source), revision])
    check_source(source, revision)
    source.chmod(0o700)
    expected_env = prepare_env(runtime, app_config, origin)
    if (source / '.env').exists():
        if (source / '.env').is_symlink() or (source / '.env').read_text() != expected_env:
            raise ValueError('Build configuration changed')
    else:
        private_write(source / '.env', expected_env.encode())
    auth_dir = Path(args.credentials).resolve().parent / 'apple-key'
    auth_dir.mkdir(exist_ok=True, mode=0o700)
    key_path = auth_dir / ('AuthKey_' + values['APP_STORE_CONNECT_API_KEY_ID'] + '.p8')
    if not key_path.exists():
        private_write(key_path, values['APP_STORE_CONNECT_API_KEY_CONTENT'].encode())
    elif key_path.is_symlink() or key_path.read_text() != values['APP_STORE_CONNECT_API_KEY_CONTENT']:
        raise ValueError('Unexpected existing signing-key file')
    (out / 'ExportOptions.plist').write_bytes(plistlib.dumps({'method': 'app-store-connect',
        'destination': 'export', 'signingStyle': 'automatic', 'teamID': values['DEVELOPMENT_TEAM'],
        'stripSwiftSymbols': True, 'uploadSymbols': True}))
    ipa = source / 'build/SoloCompass.ipa'
    archive_receipt_path = out / 'testflight-archive-receipt.json'
    previous_archive = json.loads(archive_receipt_path.read_text()) if archive_receipt_path.exists() else None
    if ipa.exists() and previous_archive is None:
        raise ValueError('Existing IPA has no retained provenance receipt')
    if not ipa.exists():
        command(['dev-ios-session', 'run', '--', 'bash', str(source / 'scripts/release/native-archive.sh'),
            str(source), str(out), receipt['version'], receipt['build'], str(key_path),
            values['APP_STORE_CONNECT_API_KEY_ID'], values['APP_STORE_CONNECT_ISSUER_ID'], values['DEVELOPMENT_TEAM']],
            cwd=source, env=sdk_environment(source / 'apps/ios/Package.resolved', args.sdk_cache, os.environ), log=out / 'native-archive.log')
        exported = list((out / 'Export').glob('*.ipa'))
        if len(exported) != 1:
            raise ValueError('Expected exactly one exported IPA')
        ipa.parent.mkdir(exist_ok=True)
        shutil.copy2(exported[0], ipa)
    archive = module(source / 'scripts/travel-backend/archive_receipt.py', 'archive_receipt')
    archive_receipt = archive.verify_archive(ipa, dict(line.split('=', 1) for line in (source / '.env').read_text().splitlines()), revision)
    check_source(source, revision)
    if not matching_archive(receipt, archive_receipt):
        raise ValueError('Archive version or controlled source does not match this release')
    if previous_archive and previous_archive != archive_receipt:
        raise ValueError('Reused IPA differs from the retained archive receipt')
    archive_receipt_path.write_text(json.dumps(archive_receipt, indent=2) + '\n')
    if not args.upload:
        print(json.dumps(dict(archive_receipt, uploaded=False)), flush=True)
        return
    if not receipt.get('uploaded'):
        if receipt.get('uploadStarted'):
            # A transport error is not permission to upload a second time.
            if apple.build(receipt['version'], receipt['build']) is None:
                raise RuntimeError('Upload outcome is uncertain; await exact Apple readback')
            receipt['uploaded'] = True
        else:
            receipt['uploadStarted'] = True
            metadata.write_text(json.dumps(receipt, indent=2) + '\n')
            command(['xcrun', 'altool', '--upload-app', '-f', str(ipa), '-t', 'ios', '--apiKey',
                values['APP_STORE_CONNECT_API_KEY_ID'], '--apiIssuer', values['APP_STORE_CONNECT_ISSUER_ID'],
                '--p8-file-path', str(key_path)], cwd=source, log=out / 'apple-upload.log')
            receipt['uploaded'] = True
        metadata.write_text(json.dumps(receipt, indent=2) + '\n')
    if not receipt.get('tagPublished'):
        tag = 'v' + receipt['version']
        if command(['git', 'tag', '--list', tag]):
            if command(['git', 'rev-parse', tag + '^{}']) != revision:
                raise ValueError('Existing version tag points at another revision')
        else:
            command(['git', 'tag', '-a', tag, '-m', 'Roamorrow TestFlight ' + tag, revision])
        command(['git', 'push', 'origin', tag])
        remote = command(['git', 'ls-remote', '--tags', 'origin', 'refs/tags/' + tag + '^{}'])
        if remote.split()[0] != revision:
            raise ValueError('Published tag readback mismatch')
        receipt['tagPublished'] = True
        metadata.write_text(json.dumps(receipt, indent=2) + '\n')
    subprocess.run([sys.executable, str(ROOT / 'scripts/release/apple.py'), '--credentials', args.credentials,
        '--version', receipt['version'], '--build', receipt['build'], '--output', str(out / 'apple-processing.json'), '--wait'], check=True)
    try:
        feed_status = sync_update(apple, receipt['version'], receipt['build'], wait_seconds=120)
    except Exception as error:
        feed_status = 'failed'
        print('TestFlight update feed sync failed: ' + type(error).__name__, file=sys.stderr, flush=True)
    receipt['testFlightUpdateFeed'] = feed_status
    metadata.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(dict(archive_receipt, uploaded=True, processingState='VALID',
                          testFlightUpdateFeed=feed_status)), flush=True)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        raise SystemExit('Local publishing stopped: ' + type(error).__name__ + '; inspect the private artifact logs')
