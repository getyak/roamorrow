#!/usr/bin/env python3
"""Stream bounded XCTest diagnostics. tee keeps the original log, pipefail owns status."""
import argparse
import os
import re
import sys
import time

# Never forward assertion bodies, launch arguments, or arbitrary workflow commands.
CASE = re.compile(
    r"(?:^Test Case '|: error: )-?\[(?:[A-Za-z0-9_]+\.)?([A-Za-z0-9_]{1,120}) "
    r"(test[A-Za-z0-9_]{1,180})\](?:' failed | : )"
)
STAGES = ("unit", "onboarding", "navigation", "chat", "settings", "accessibility", "voice")


def stream(lines, stage, output, summary=None):
    if stage not in STAGES:
        raise ValueError("Unknown test stage")
    started = last = time.monotonic()
    seen = set()
    passed = 0
    for line in lines:
        now = time.monotonic()
        if line.startswith("Test Case '") and "' passed (" in line:
            passed += 1
        match = CASE.search(line)
        if match and match.groups() not in seen and len(seen) < 5:
            seen.add(match.groups())
            test = ".".join(match.groups())
            message = f"{stage} +{int(now - started)}s: {test}"
            print(f"::error title=XCTest failure::{message}", file=output, flush=True)
            if summary:
                print(f"- XCTest failure · `{message}`", file=summary, flush=True)
        if now - last >= 60:
            print(f"XCTest {stage}: {int(now - started)}s, {passed} passed so far", file=output, flush=True)
            last = now
    print(f"XCTest {stage}: captured {int(time.monotonic() - started)}s, "
          f"{passed} pass records, {len(seen)} failure annotations. See the full test log.",
          file=output, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("stage", choices=STAGES)
    args = parser.parse_args()
    sys.stdin.reconfigure(errors="replace")
    target = os.environ.get("GITHUB_STEP_SUMMARY")
    if target:
        with open(target, "a", encoding="utf-8") as summary:
            stream(sys.stdin, args.stage, sys.stdout, summary)
    else:
        stream(sys.stdin, args.stage, sys.stdout)
