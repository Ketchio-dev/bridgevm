#!/usr/bin/env python3
"""Print the snapshot path a native `app snapshot-*` command reports in its JSON.

    native_snapshot_result.py RESULT_JSON BUNDLE VM_ID COMMAND [EXPECTED_PATH]
"""
import json
import sys

document, _bundle, vm_id, command = sys.argv[1:5]
with open(document, encoding="utf-8") as source:
    result = json.load(source)
if (result.get("complete") is not True or result.get("vmID") != vm_id or result.get("command") != command
        or sys.argv[5:] not in ([], [result.get("snapshotPath")])):
    raise SystemExit(f"the app did not report a finished {command} of the requested snapshot")
print(result["snapshotPath"])
