#!/usr/bin/env python3
"""Report bounded progress while tee retains the complete build output."""
import os
import select
import subprocess
import sys
import time


def snapshot():
    try:
        result = subprocess.run(['ps', '-axo', 'pid,ppid,etime,%cpu,rss,stat,comm'],
                                capture_output=True, text=True, timeout=3, check=False)
        if result.returncode:
            return []
        lines = result.stdout.splitlines()
        selected = [line for line in lines[1:] if any(name in line.rsplit('/', 1)[-1]
                    for name in ['xcodebuild', 'swift-frontend', 'swiftc', 'clang'])]
        return [lines[0], *selected[:12]] if selected else []
    except (OSError, subprocess.TimeoutExpired):
        return []


def consume(fd, output, interval=45, inspect=snapshot):
    started = last_output = time.monotonic()
    deadline = started + interval
    count = 0
    while True:
        now = time.monotonic()
        ready, _, _ = select.select([fd], [], [], max(0, deadline - now))
        if ready:
            chunk = os.read(fd, 65536)
            if not chunk:
                print(f'Build output captured: {count} bytes; inspect the retained full log.', file=output, flush=True)
                return
            count += len(chunk)
            last_output = time.monotonic()
        now = time.monotonic()
        if now >= deadline:
            print(f'Build heartbeat: elapsed={now-started:.0f}s captured={count} bytes quiet={now-last_output:.0f}s',
                  file=output, flush=True)
            for line in inspect():
                print(line, file=output, flush=True)
            deadline = time.monotonic() + interval


if __name__ == '__main__':
    consume(sys.stdin.fileno(), sys.stdout)
