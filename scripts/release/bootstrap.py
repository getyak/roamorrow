"""Recover this repository's publisher credentials to its local release store."""
import argparse
import datetime
import json
from pathlib import Path
import subprocess
import time
import credentials
from apple import Apple

REPO = credentials.REPOSITORY
WORKFLOW = '.github/workflows/local-release-credentials.yml'


def gh(*args, body=None):
    result = subprocess.run(['gh', *args], input=None if body is None else json.dumps(body),
                            capture_output=True, text=True, check=True)
    return json.loads(result.stdout) if result.stdout.strip() else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--revision', required=True)
    parser.add_argument('--destination', default=str(Path.home() / '.config/roamorrow/release/publisher.json'))
    parser.add_argument('--transfer-dir', required=True)
    args = parser.parse_args()
    target = Path(args.destination).absolute()
    if target.exists() or target.is_symlink():
        raise ValueError('Existing publisher configuration preserved')
    repo = gh('api', 'repos/' + REPO)
    if not repo['private']:
        raise ValueError('Private repository required')
    actor = gh('api', 'user')['login']
    main_sha = gh('api', 'repos/' + REPO + '/git/ref/heads/main')['object']['sha']
    if main_sha != args.revision:
        raise ValueError('Reviewed default-branch revision required')
    transfer = Path(args.transfer_dir).absolute()
    transfer.mkdir(mode=0o700, parents=True, exist_ok=False)
    prefix = transfer / 'recipient'
    subprocess.run([__import__('sys').executable, str(Path(__file__).with_name('credentials.py')), 'keygen', str(prefix)], check=True)
    started = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=2)
    gh('api', '--method', 'POST', 'repos/' + REPO + '/actions/workflows/local-release-credentials.yml/dispatches',
       '--input', '-', body={'ref': 'main', 'inputs': {'recipient_public_key': prefix.with_suffix('.pub').read_text()}})
    deadline = time.monotonic() + 600
    run = None
    while time.monotonic() < deadline:
        runs = gh('api', 'repos/' + REPO + '/actions/workflows/local-release-credentials.yml/runs?event=workflow_dispatch&per_page=10')['workflow_runs']
        matches = [r for r in runs if r['head_sha'] == args.revision and r['actor']['login'] == actor
                   and datetime.datetime.fromisoformat(r['created_at'].replace('Z', '+00:00')) >= started]
        if len(matches) > 1:
            raise ValueError('Ambiguous transfer run; keys preserved privately')
        if matches:
            run = matches[0]
            if run['status'] == 'completed':
                break
        time.sleep(10)
    if not run or run['status'] != 'completed' or run['conclusion'] != 'success':
        raise RuntimeError('Transfer workflow not successful')
    if run['path'] != WORKFLOW or run['event'] != 'workflow_dispatch' or run['head_branch'] != 'main':
        raise ValueError('Untrusted workflow provenance')
    artifacts = gh('api', 'repos/' + REPO + '/actions/runs/' + str(run['id']) + '/artifacts')['artifacts']
    artifacts = [a for a in artifacts if a['name'] == 'local-release-credentials-' + str(run['id']) and not a['expired']]
    if len(artifacts) != 1:
        raise ValueError('Expected exactly one current encrypted artifact')
    download = transfer / 'artifact'
    subprocess.run(['gh', 'run', 'download', str(run['id']), '--repo', REPO, '--name', artifacts[0]['name'], '--dir', str(download)], check=True)
    encrypted = download / 'release-credentials.encrypted.json'
    if encrypted.is_symlink() or set(p.name for p in download.iterdir()) != {encrypted.name}:
        raise ValueError('Unexpected transfer artifact contents')
    envelope = json.loads(encrypted.read_text())
    values = credentials.decrypt(envelope, prefix.with_suffix('.pem'), str(run['id']), args.revision)
    pending = target.with_suffix('.pending')
    credentials.private_write(pending, (json.dumps(values, indent=2) + '\n').encode())
    try:
        Apple(pending).app()
        # Atomic, no replacement, after real Apple application ownership check.
        __import__('os').link(pending, target, follow_symlinks=False)
    finally:
        pending.unlink()
    receipt = {'repository': REPO, 'runId': run['id'], 'sourceRevision': args.revision,
               'recipientSHA256': envelope['metadata']['recipientSHA256'], 'appOwnershipVerified': True}
    (transfer / 'migration-receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    prefix.with_suffix('.pem').unlink()
    prefix.with_suffix('.pub').unlink()
    encrypted.unlink()
    gh('api', '--method', 'DELETE', 'repos/' + REPO + '/actions/artifacts/' + str(artifacts[0]['id']))
    print(json.dumps(receipt), flush=True)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        raise SystemExit('Local publisher recovery stopped: ' + type(error).__name__ + '; private transfer evidence retained')
