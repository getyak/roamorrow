#!/usr/bin/env python3
"""Record one synthetic eval command and bind its raw output to source identity."""

import argparse
import json
from pathlib import Path
import subprocess

from gate import source_identity
from synthetic_receipts import evidence


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--producer", choices=("go", "native", "dsh"), required=True)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--status", type=Path, required=True)
    parser.add_argument("--artifact", type=Path, action="append", default=[])
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("an evaluation command is required")
    before = source_identity()
    with args.log.open("xb") as log:
        result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, check=False)
    stable = before == source_identity()
    artifacts = [evidence(path) for path in (args.log, *args.artifact) if path.is_file()]
    result_record = {**before, "producer": args.producer, "command": command, "sourceStable": stable,
                     "exitCode": result.returncode, "artifacts": artifacts}
    with args.status.open("x") as output:
        json.dump(result_record, output, ensure_ascii=False, indent=2)
        output.write("\n")
    return result.returncode if stable else 2


if __name__ == "__main__":
    raise SystemExit(main())
