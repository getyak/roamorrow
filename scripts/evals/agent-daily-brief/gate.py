#!/usr/bin/env python3
"""Score version-matched daily brief evidence using the repo's existing gate."""

import argparse
import json
from pathlib import Path
import runpy


def main():
    directory = Path(__file__).resolve().parent
    repo = directory.parents[2]
    scorer = runpy.run_path(str(directory.parent / "link-to-trip" / "run.py"))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", type=Path, action="append", default=[])
    parser.add_argument("--output", type=Path)
    parser.add_argument("--identity", action="store_true")
    args = parser.parse_args()

    revision, fingerprint = scorer["source_identity"](repo)
    if args.identity:
        print(json.dumps({"sourceRevision": revision, "sourceFingerprint": fingerprint}))
        return 0
    if args.output is None:
        parser.error("--output is required unless --identity is set")
    cases = json.loads((directory / "cases.json").read_text())["cases"]
    report = scorer["evaluate"](
        cases, [json.loads(path.read_text()) for path in args.evidence], revision, fingerprint,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(report["counts"]))
    if report["counts"]["fail"]:
        return 1
    return 2 if report["counts"]["unverified"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
