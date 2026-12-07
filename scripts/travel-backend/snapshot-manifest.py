#!/usr/bin/env python3
"""Summarize a pg_dump or pg_restore text data stream without printing rows."""

import hashlib
import json
import re
import sys


copy_start = re.compile(rb"^COPY (.+?) \(.*\) FROM stdin;\n$")
sequence_value = re.compile(rb"^SELECT pg_catalog\.setval\(.+\);\n$")


def snapshot_manifest(stream):
    tables = {}
    sequences = []
    for line in stream:
        if line.startswith(b"SELECT pg_catalog.lo_"):
            raise ValueError("Large objects require separate snapshot verification")
        if sequence_value.fullmatch(line):
            sequences.append(hashlib.sha256(line).hexdigest())
        if not line.startswith(b"COPY "):
            continue
        match = copy_start.fullmatch(line)
        if not match:
            raise ValueError("Expected a PostgreSQL COPY table header")
        table = match[1].decode("utf-8")
        if table in tables:
            raise ValueError("Duplicate table in snapshot")
        # A dump's heap order can change after a restore. Hash the rows
        # separately, then sort the fixed-size hashes before hashing the table.
        rows = []
        for row in stream:
            if row == b"\\.\n":
                break
            rows.append(hashlib.sha256(row).digest())
        else:
            raise ValueError("Snapshot ended inside a table")
        digest = hashlib.sha256(line)
        for row_hash in sorted(rows):
            digest.update(row_hash)
        tables[table] = {"rows": len(rows), "sha256": digest.hexdigest()}
    if not tables:
        raise ValueError("Snapshot has no COPY tables")
    return {"tables": tables, "sequence_sha256": sorted(sequences)}


if __name__ == "__main__":
    try:
        manifest = snapshot_manifest(sys.stdin.buffer)
    except (UnicodeError, ValueError) as error:
        sys.exit(f"Snapshot check failed: {error}")
    print(json.dumps(manifest, sort_keys=True, indent=2))
