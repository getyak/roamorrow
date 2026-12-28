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
MAX_ANNOTATIONS = 5
MAX_LABELS = 25


def failure_label(line):
    match = CASE.search(line)
    if match:
        return ".".join(match.groups())
    # The test host may never start. Keep these labels static, including
    # when the underlying error contains signed URLs or environment data.
    if line.lower().startswith(("error: code sign", "error: codesign", "error: provisioning")):
        return "code signing"
    if line.startswith(("xcodebuild: error:", "fatal error:")) or re.search(
            r"\.swift:\d+(?::\d+)?: error:", line):
        text = line.lower()
        if any(key in text for key in ("codesign", "code sign", "signing", "provisioning")):
            return "code signing"
        if any(key in text for key in ("simulator", "destination", "failed to boot")):
            return "simulator or destination"
        if ".swift:" in text:
            return "Swift compilation"
        return "Xcode toolchain"
    if line.startswith(("Testing failed:", "** TEST FAILED **", "** TEST BUILD FAILED **")):
        return "test invocation failed"
    return None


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
        test = failure_label(line)
        if test == "test invocation failed" and seen:
            continue
        if test and test not in seen and len(seen) < MAX_LABELS:
            seen.add(test)
            message = f"{stage} +{int(now - started)}s: {test}"
            # One failing suite can consume every annotation before other
            # suites run. Keep subsequent case IDs in the live log as well.
            if len(seen) <= MAX_ANNOTATIONS:
                print(f"::error title=XCTest failure::{message}", file=output, flush=True)
            else:
                print(f"XCTest failure: {message}", file=output, flush=True)
            if summary:
                print(f"- XCTest failure · `{message}`", file=summary, flush=True)
        if now - last >= 60:
            print(f"XCTest {stage}: {int(now - started)}s, {passed} passed so far", file=output, flush=True)
            last = now
    print(f"XCTest {stage}: captured {int(time.monotonic() - started)}s, "
          f"{passed} pass records, {min(len(seen), MAX_ANNOTATIONS)} failure annotations, "
          f"{len(seen)} failure labels shown (limit {MAX_LABELS}). See the full test log.",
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
