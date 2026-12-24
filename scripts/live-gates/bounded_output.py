#!/usr/bin/env python3
"""Copy stdin to --output up to --limit bytes, and say in --status whether all of it fitted.

The rest of an over-long stream is still read, so the writer never blocks. The status file
appears before the first byte is read; --check-ready tells the launcher that its own reader
(--token) is up.
"""
import argparse
import json
import os
from pathlib import Path
import sys


def publish(path, record):
    staged = path.with_name(path.name + ".new")
    staged.write_text(json.dumps(record, sort_keys=True) + "\n")
    os.replace(staged, path)


def ready(path, token):
    try:
        record = json.loads(path.read_text())
    except (OSError, ValueError):
        return False
    return record["owner_token"] == token and record["observed_bytes"] == 0 and not record["complete"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--status", type=Path)
    parser.add_argument("--limit", type=int, required=True)
    parser.add_argument("--check-ready", type=Path)
    parser.add_argument("--token", required=True)
    args = parser.parse_args()
    if args.check_ready:
        return 0 if ready(args.check_ready, args.token) else 1
    record = {"owner_token": args.token, "limit_bytes": args.limit, "observed_bytes": 0, "overflow": False,
              "complete": False}
    try:
        # Exclusive creation: an earlier run's evidence is never overwritten.
        with args.output.open("xb", buffering=0) as output:
            args.status.touch(exist_ok=False)
            publish(args.status, record)
            while data := os.read(sys.stdin.fileno(), 65536):
                room = max(0, args.limit - record["observed_bytes"])
                record["observed_bytes"] += len(data)
                view = memoryview(data)[:room]
                while view:
                    view = view[output.write(view):]
            os.fsync(output.fileno())
        record["overflow"] = record["observed_bytes"] > args.limit
        record["complete"] = not record["overflow"]
        publish(args.status, record)
    except OSError as error:
        print(f"bounded output refused: {error.strerror}", file=sys.stderr)
        return 1
    return 0 if record["complete"] else 1


if __name__ == "__main__":
    sys.exit(main())
