#!/usr/bin/env python3
"""Install the first-party release skill without replacing another tool's files."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tempfile

NAME = 'roamorrow-testflight-release'
MARKER = '.roamorrow-release-skill.json'
ROOT = Path(__file__).resolve().parents[2]


def install(source, home):
    source, home = source.resolve(), home.expanduser().resolve()
    if not (source / 'SKILL.md').is_file():
        raise ValueError('Skill source is missing SKILL.md')
    target = home / '.local/share/roamorrow/skills' / NAME
    views = [home / p / NAME for p in ['.codex/skills', '.agents/skills']]
    for view in views:
        if view.exists() or view.is_symlink():
            if not view.is_symlink() or view.resolve() != target:
                raise ValueError(f'Existing skill view is not managed by this installer: {view}')
    if target.is_symlink():
        raise ValueError('The install target is an unmanaged symbolic link')
    if target.exists():
        marker = target / MARKER
        if not marker.is_file() or json.loads(marker.read_text()).get('name') != NAME:
            raise ValueError(f'Existing skill target is not managed by this installer: {target}')
    files = {str(p.relative_to(source)): hashlib.sha256(p.read_bytes()).hexdigest()
             for p in source.rglob('*') if p.is_file()}
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=NAME + '-', dir=target.parent) as temporary:
        staged = Path(temporary) / 'skill'
        shutil.copytree(source, staged)
        (staged / MARKER).write_text(json.dumps({'name': NAME, 'files': files}, indent=2) + '\n')
        previous = Path(temporary) / 'previous'
        if target.exists():
            target.rename(previous)
        try:
            staged.rename(target)
        except OSError:
            if previous.exists():
                previous.rename(target)
            raise
        for view in views:
            view.parent.mkdir(parents=True, exist_ok=True)
            if not view.is_symlink():
                view.symlink_to(target, target_is_directory=True)
    return target


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / '.agents/skills' / NAME)
    parser.add_argument('--home', type=Path, default=Path.home())
    args = parser.parse_args()
    print(install(args.source, args.home))
