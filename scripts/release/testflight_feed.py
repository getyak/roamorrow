"""Publish the exact TestFlight build after Apple makes it available for internal testing."""
import argparse
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import tempfile
import time

from apple import Apple


def feed_path():
    default = Path.home() / '.local/share/roamorrow/testflight-feed'
    directory = Path(os.environ.get('TRAVEL_TESTFLIGHT_FEED_DIR') or default)
    if not directory.is_absolute():
        raise ValueError('TestFlight feed directory must be absolute')
    return directory / 'latest.json'


def release_key(update):
    return (*map(int, update['version'].split('.')), int(update['build']))


def read_update(apple, version, build, *, now):
    if not re.fullmatch(r'[0-9]{1,9}(\.[0-9]{1,9}){2}', version) or not re.fullmatch(r'[0-9]{1,9}', build):
        raise ValueError('Unexpected Roamorrow version or build format')
    result = apple.build(version, build)
    if result is None:
        return None
    attributes = result['attributes']
    if attributes['processingState'] != 'VALID' or attributes['expired']:
        return None
    expiry = datetime.fromisoformat(attributes['expirationDate'].replace('Z', '+00:00'))
    if expiry <= now or apple.beta_detail(result['id'])['internalBuildState'] != 'IN_BETA_TESTING':
        return None
    minimum_os = attributes['minOsVersion']
    if not re.fullmatch(r'[0-9]{1,9}(\.[0-9]{1,9}){0,2}', minimum_os):
        raise ValueError('Unexpected minimum iOS version')
    return {'version': version, 'build': build, 'minimumOS': minimum_os, 'expiresAt': int(expiry.timestamp())}


def publish_update(path, update):
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    with path.with_suffix('.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if path.exists():
            current = json.loads(path.read_text())
            if current == update:
                return True
            if release_key(current) > release_key(update):
                return False
        fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.testflight-')
        try:
            with os.fdopen(fd, 'w') as stream:
                json.dump(update, stream)
                stream.write('\n')
                stream.flush()
                os.fsync(stream.fileno())
                os.fchmod(stream.fileno(), 0o644)
            os.replace(temporary, path)
        finally:
            Path(temporary).unlink(missing_ok=True)
    return True


def sync_update(apple, version, build, *, wait_seconds=0):
    deadline = time.monotonic() + wait_seconds
    while True:
        update = read_update(apple, version, build, now=datetime.now(timezone.utc))
        if update:
            return 'published' if publish_update(feed_path(), update) else 'superseded'
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return 'pending'
        time.sleep(min(15, remaining))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--credentials', default=str(Path.home() / '.config/roamorrow/release/publisher.json'))
    parser.add_argument('--version', required=True)
    parser.add_argument('--build', required=True)
    args = parser.parse_args()
    result = sync_update(Apple(args.credentials), args.version, args.build)
    print(result)
    if result == 'pending':
        raise SystemExit(2)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        raise SystemExit('TestFlight feed sync failed: ' + type(error).__name__ + '; credentials withheld')
