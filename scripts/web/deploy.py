#!/usr/bin/env python3
"""Build on this Mac in bounded Linux containers, then promote or recover Web."""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tarfile
import time
import uuid

from config import env_text, load_config, private_file, public_config, write_private
from probe import run_probe

ROOT = Path(__file__).resolve().parents[2]
STATE = Path.home() / '.local/share/roamorrow/web'
IDENTITY = Path.home() / '.config/roamorrow/travel-backend/runtime.env'
SERVICE_LABEL = 'com.roamorrow.service'
RELEASE_LABEL = 'com.roamorrow.web.release'
OPERATION_LABEL = 'com.roamorrow.web.operation'


def command(*args, **kwargs):
    return subprocess.run(list(args), check=True, text=True, **kwargs)


def output(*args):
    return command(*args, capture_output=True).stdout.strip()


def resource_gate():
    if (Path.home() / '.agent-pause').exists():
        raise RuntimeError('Host resource pause is active; build/cutover deferred')
    if shutil.disk_usage(ROOT).free < 41 * 1024**3:
        raise RuntimeError('Recover at least 41GiB before Web build/cutover')
    command('dev-storage-guard', 'resources')
    command('dev-storage-guard', 'audit')


def merged_source():
    if output('git', '-C', str(ROOT), 'status', '--porcelain'):
        raise RuntimeError('Use a clean reviewed checkout')
    revision = output('git', '-C', str(ROOT), 'rev-parse', 'HEAD')
    remote = output('git', '-C', str(ROOT), 'ls-remote', 'origin', 'refs/heads/main').split()
    if not re.fullmatch('[0-9a-f]{40}', revision) or not remote or revision != remote[0]:
        raise RuntimeError('Web releases must use the current merged origin/main')
    return revision


@contextmanager
def lock_state(state):
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    s = state.lstat()
    if not stat.S_ISDIR(s.st_mode) or s.st_uid != os.getuid() or stat.S_IMODE(s.st_mode) != 0o700:
        raise ValueError('Use an owned, private mode0700 state directory')
    fd = os.open(state / 'deploy.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'w') as stream:
        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def read_json(path):
    return json.loads(private_file(path).read_text())


def save_json(path, data):
    write_private(path, json.dumps(data, sort_keys=True, indent=2) + '\n')


def release_dir(state, release):
    if not re.fullmatch('[0-9a-f]{40}-[0-9a-f]{16}-[0-9]{8}T[0-9]{6}Z', release):
        raise ValueError('Invalid Web release identifier')
    folder = state / release
    if folder.is_symlink():
        raise ValueError('Release directory must not be a symlink')
    return folder


class Docker:
    def inspect(self, name, kind='container'):
        # A daemon/access failure must never be mistaken for an absent service.
        result = subprocess.run(['docker', kind, 'ls', '--all', '--quiet', '--no-trunc',
                                 '--filter', ('reference=' if kind == 'image' else 'name=^/') + name + ('' if kind == 'image' else '$')],
                                check=True, capture_output=True, text=True)
        if not result.stdout.strip():
            return None
        return json.loads(output('docker', kind, 'inspect', name))[0]

    def image(self, reference):
        return json.loads(output('docker', 'image', 'inspect', reference))[0]

    def current(self, name='roamorrow-web'):
        data = self.inspect(name)
        if data and (data['Config'].get('Labels') or {}).get(SERVICE_LABEL) != 'web':
            raise RuntimeError('Refusing to touch a container owned by another service')
        return data

    def start(self, image, env, release, candidate=False, operation='stable'):
        name = 'roamorrow-web-candidate' if candidate else 'roamorrow-web'
        cid = output('docker', 'create', '--pull=never', '--name', name,
                      '--label', SERVICE_LABEL + '=web', '--label', RELEASE_LABEL + '=' + release,
                      '--label', OPERATION_LABEL + '=' + operation,
                      '--restart', 'no' if candidate else 'unless-stopped',
                      '--env-file', str(env), '--publish', f'127.0.0.1:{14301 if candidate else 14300}:4300',
                      '--memory', '640m', '--memory-swap', '640m', '--cpus', '1', '--pids-limit', '128',
                      '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true',
                      '--log-driver', 'json-file', '--log-opt', 'max-size=10m', '--log-opt', 'max-file=3', image)
        try:
            command('docker', 'start', cid, stdout=subprocess.DEVNULL)
            return cid
        except BaseException:
            self.remove(cid)
            raise

    def remove(self, container_id):
        # Accept only a captured full ID; no broad name/glob cleanup.
        if not re.fullmatch('[0-9a-f]{64}', container_id):
            raise ValueError('Expected a full owned container ID')
        data = json.loads(output('docker', 'container', 'inspect', container_id))[0]
        if (data['Config'].get('Labels') or {}).get(SERVICE_LABEL) != 'web':
            raise RuntimeError('Container ownership changed')
        if data['State']['Running']:
            command('docker', 'stop', '--time', '15', container_id, stdout=subprocess.DEVNULL)
        command('docker', 'rm', container_id, stdout=subprocess.DEVNULL)

    def wait(self, container_id):
        for _ in range(90):
            data = json.loads(output('docker', 'container', 'inspect', container_id))[0]
            if not data['State']['Running'] or data['State'].get('Health', {}).get('Status') == 'unhealthy':
                raise RuntimeError('Web container failed readiness')
            if data['State'].get('Health', {}).get('Status') == 'healthy':
                return
            time.sleep(2)
        raise RuntimeError('Web container readiness timed out')


def manifest(state, release, docker):
    folder = release_dir(state, release)
    data = read_json(folder / 'build.json')
    if data['release'] != release or not re.fullmatch('[0-9a-f]{40}', data['revision']) or not re.fullmatch('[0-9a-f]{64}', data['publicConfigSha256']):
        raise ValueError('Invalid release receipt')
    runtime = private_file(folder / 'runtime.env')
    if hashlib.sha256(runtime.read_bytes()).hexdigest() != data['runtimeConfigSha256']:
        raise RuntimeError('Retained runtime configuration changed')
    image = docker.image(data['imageId'])
    labels = image['Config'].get('Labels') or {}
    if image['Id'] != data['imageId'] or labels.get('org.opencontainers.image.revision') != data['revision'] or labels.get('com.roamorrow.web.public-config-sha256') != data['publicConfigSha256']:
        raise RuntimeError('Image does not match its source/configuration receipt')
    return data


def build(state, config_path, identity_path):
    revision = merged_source()
    dockerfile_text = output('git', '-C', str(ROOT), 'show', revision + ':deploy/Dockerfile.web') + '\n'
    bases = re.findall(r'^FROM (node:22-alpine@sha256:[0-9a-f]{64})$', dockerfile_text, re.MULTILINE)
    if len(bases) != 1 or len(re.findall(r'^FROM ', dockerfile_text, re.MULTILINE)) != 1:
        raise RuntimeError('Use the reviewed single-stage digest-pinned Node22 runtime')
    node_image = bases[0]
    values = load_config(config_path, identity_path)
    public, config_hash = public_config(values)
    release = revision + '-' + config_hash[:16] + '-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    folder = release_dir(state, release)
    folder.mkdir(mode=0o700)
    write_private(folder / 'runtime.env', env_text({**{k: v for k, v in values.items() if k not in public},
                                                  'ROAMORROW_WEB_INGRESS': 'cloudflare-tunnel'}))
    artifact = Path(output('dev-storage-guard', 'new-artifact', 'roamorrow-web-build'))
    if not artifact.is_absolute() or not artifact.is_dir():
        raise RuntimeError('Storage guard did not allocate a build artifact')
    try:
        source = artifact / 'source'
        source.mkdir(mode=0o750)
        archive = artifact / 'source.tar'
        command('git', '-C', str(ROOT), 'archive', '--format=tar', '--output', str(archive), revision,
                'package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', 'patches', 'tsconfig.base.json', 'apps/web', 'packages')
        with tarfile.open(archive) as tar:
            tar.extractall(source, filter='data')
        archive.unlink()
        build_env = {**public, 'ROAMORROW_WEB_REVISION': revision, 'ROAMORROW_WEB_PUBLIC_CONFIG_SHA256': config_hash}
        write_private(artifact / 'public.env', env_text(build_env))
        # Both dependency installation and Next build run in Linux. Native sharp
        # modules can never leak from a Darwin node_modules/standalone tree.
        command('docker', 'pull', node_image)
        with (folder / 'build.log').open('x') as log:
            os.chmod(folder / 'build.log', 0o600)
            command('docker', 'run', '--rm', '--pull=never', '--cpus', '2', '--memory', '3g', '--memory-swap', '3g',
                    '--pids-limit', '256', '--user', f'{os.getuid()}:{os.getgid()}', '--cap-drop', 'ALL',
                    '--security-opt', 'no-new-privileges:true', '--workdir', '/work',
                    '--mount', f'type=bind,src={source},dst=/work', '--env-file', str(artifact / 'public.env'),
                    '--env', 'COREPACK_HOME=/work/.corepack', '--env', 'XDG_CACHE_HOME=/work/.cache',
                    '--env', 'XDG_DATA_HOME=/work/.data', '--env', 'XDG_STATE_HOME=/work/.state',
                    '--env', 'npm_config_cache=/work/.npm', '--env', 'CI=true', '--env', 'NEXT_TELEMETRY_DISABLED=1',
                    '--env', 'NODE_OPTIONS=--max-old-space-size=2048', node_image,
                    'sh', '-ec', 'corepack pnpm install --frozen-lockfile --filter @solo-compass/web...; corepack pnpm --filter @solo-compass/web build',
                    stdout=log, stderr=subprocess.STDOUT)
        runtime = artifact / 'runtime'
        runtime.mkdir()
        next_dir = source / 'apps/web/.next'
        for src, dest in [(next_dir / 'standalone', 'standalone'), (next_dir / 'static', 'static'), (source / 'apps/web/public', 'public')]:
            shutil.move(str(src), runtime / dest)
        # Read the Dockerfile from the same Git revision as the built source.
        dockerfile = artifact / 'Dockerfile'
        dockerfile.write_text(dockerfile_text)
        tag = 'roamorrow-web:' + release
        command('docker', 'build', '--pull=false', '--network=none', '-f', str(dockerfile),
                '--build-arg', 'SOURCE_REVISION=' + revision, '--build-arg', 'PUBLIC_CONFIG_SHA256=' + config_hash,
                '--tag', tag, str(runtime))
        image_id = Docker().image(tag)['Id']
        data = {'release': release, 'revision': revision, 'publicConfigSha256': config_hash,
                'imageId': image_id, 'nodeImage': node_image,
                'runtimeConfigSha256': hashlib.sha256((folder / 'runtime.env').read_bytes()).hexdigest()}
        save_json(folder / 'build.json', data)
        print(json.dumps(data, sort_keys=True), flush=True)
    finally:
        command('dev-storage-guard', 'remove-artifact', str(artifact))


class Deployment:
    def __init__(self, state, docker=None):
        self.state = state
        self.docker = docker or Docker()

    def receipt(self, release):
        return manifest(self.state, release, self.docker)

    def probe(self, receipt, candidate=False):
        return run_probe(f'http://127.0.0.1:{14301 if candidate else 14300}', receipt['revision'], receipt['publicConfigSha256'])

    def start(self, receipt, candidate=False):
        cid = self.docker.start(receipt['imageId'], release_dir(self.state, receipt['release']) / 'runtime.env', receipt['release'], candidate)
        self.docker.wait(cid)
        return cid

    def active(self):
        saved = read_json(self.state / 'active.json') if (self.state / 'active.json').exists() else None
        current = self.docker.current()
        if bool(saved) != bool(current) or (saved and (saved['containerId'] != current['Id'] or saved['release'] != current['Config']['Labels'].get(RELEASE_LABEL))):
            raise RuntimeError('Saved and running Web state differ; reconcile before cutover')
        return saved

    def restore_pending(self):
        pending = read_json(self.state / 'pending.json')
        # Keep the current server if its fallback image/config was lost or changed.
        old = self.receipt(pending['old']['release']) if pending['old'] else None
        new = self.receipt(pending['release'])
        current = self.docker.current()
        if current:
            expected_images = {new['release']: new['imageId']}
            if old:
                expected_images[old['release']] = old['imageId']
            if current['Image'] != expected_images.get(current['Config']['Labels'].get(RELEASE_LABEL)):
                raise RuntimeError('Pending recovery does not own the current release')
            self.docker.remove(current['Id'])
        if old:
            cid = self.start(old)
            self.probe(old)
            save_json(self.state / 'active.json', {**pending['old'], 'containerId': cid})
        else:
            (self.state / 'active.json').unlink(missing_ok=True)
        (self.state / 'pending.json').unlink()

    def clean_candidate(self):
        intent_path = self.state / 'candidate.json'
        intent = read_json(intent_path)
        current = self.docker.current('roamorrow-web-candidate')
        if current:
            labels = current['Config']['Labels']
            if (labels.get(RELEASE_LABEL) != intent['release'] or
                labels.get(OPERATION_LABEL) != intent['operationId'] or
                current['Image'] != intent['imageId'] or
                (intent['containerId'] and current['Id'] != intent['containerId'])):
                raise RuntimeError('Retained candidate differs from the recorded operation')
            self.docker.remove(current['Id'])
        intent_path.unlink()

    def recover(self):
        if (self.state / 'pending.json').exists():
            self.restore_pending()
        if (self.state / 'candidate.json').exists():
            self.clean_candidate()

    def activate(self, release):
        if (self.state / 'pending.json').exists() or (self.state / 'candidate.json').exists():
            raise RuntimeError('An interrupted cutover needs recover before another activation')
        new = self.receipt(release)
        old = self.active()
        if old and old['release'] == release:
            self.probe(new)
            return
        if old:
            self.receipt(old['release'])  # Prove rollback is possible before stopping it.
        if self.docker.current('roamorrow-web-candidate'):
            raise RuntimeError('A retained candidate requires inspection before another activation')
        # Journal before create: a hard interruption before capturing the ID is
        # reconciled using the unique operation label plus exact image/release.
        intent = {'release': release, 'imageId': new['imageId'],
                  'operationId': uuid.uuid4().hex, 'containerId': None}
        save_json(self.state / 'candidate.json', intent)
        try:
            candidate_id = self.docker.start(new['imageId'], release_dir(self.state, release) / 'runtime.env', release, True, intent['operationId'])
            save_json(self.state / 'candidate.json', {**intent, 'containerId': candidate_id})
            self.docker.wait(candidate_id)
            candidate_proof = self.probe(new, candidate=True)
            save_json(release_dir(self.state, release) / 'candidate.json', candidate_proof)
            save_json(self.state / 'pending.json', {'release': release, 'old': old})
            try:
                if old:
                    self.docker.remove(old['containerId'])
                cid = self.start(new)
                proof = self.probe(new)
                save_json(release_dir(self.state, release) / 'loopback.json', proof)
                save_json(self.state / 'active.json', {'release': release, 'containerId': cid,
                                                     'previous': old['release'] if old else None})
                (self.state / 'pending.json').unlink()
            except BaseException:
                self.restore_pending()
                raise
        finally:
            self.clean_candidate()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', type=Path, default=STATE)
    commands = parser.add_subparsers(dest='command', required=True)
    build_args = commands.add_parser('build')
    build_args.add_argument('--runtime-env', type=Path, required=True)
    build_args.add_argument('--identity-env', type=Path, default=IDENTITY)
    activate = commands.add_parser('activate')
    activate.add_argument('release')
    commands.add_parser('rollback')
    commands.add_parser('recover')
    commands.add_parser('verify-public')
    args = parser.parse_args()
    if not args.state_dir.is_absolute():
        raise ValueError('Use an absolute state directory')
    with lock_state(args.state_dir):
        deployment = Deployment(args.state_dir)
        if args.command == 'verify-public':
            active = deployment.active()
            if not active:
                raise RuntimeError('No local Web release is active')
            receipt = deployment.receipt(active['release'])
            result = run_probe('https://roamorrow.com', receipt['revision'], receipt['publicConfigSha256'])
            save_json(release_dir(args.state_dir, active['release']) / 'public.json', result)
            print(json.dumps(result, sort_keys=True))
            return
        resource_gate()
        if args.command == 'build':
            build(args.state_dir, args.runtime_env, args.identity_env)
        elif args.command == 'activate':
            if deployment.receipt(args.release)['revision'] != merged_source():
                raise RuntimeError('Activation source differs from current merged main')
            deployment.activate(args.release)
        elif args.command == 'rollback':
            active = deployment.active()
            if not active or not active.get('previous'):
                raise RuntimeError('No previous accepted local Web release is retained')
            deployment.activate(active['previous'])
        else:
            deployment.recover()


if __name__ == '__main__':
    try:
        main()
    except RuntimeError as error:
        # Our operation/guard failures use fixed messages with no provider body.
        raise SystemExit('Local Web operation failed: ' + str(error))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Raw command output, environment and provider bodies may contain secrets.
        raise SystemExit('Local Web operation failed: ' + type(error).__name__ + '. Inspect private receipts/logs; no values emitted.')
