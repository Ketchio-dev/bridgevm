#!/usr/bin/env bash
# A child process avoids exported shell-function compiler adapters.
set -euo pipefail
case "${BV_XCTEST_SANITIZER:-}" in
    "") ;;
    thread) set -- -sanitize=thread "$@" ;;
    *) printf 'Unsupported XCTest sanitizer: %s\n' "$BV_XCTEST_SANITIZER" >&2; exit 2 ;;
esac

# Batch the large source lists rather than start one frontend per file. Give
# each primary input an explicit object path: with the driver's implicit temp
# paths, libtool can silently archive no objects and the executable link fails.
objects=$(mktemp -d "${TMPDIR:-/tmp}/bridgevm-swift-objects.XXXXXX")
trap 'rm -rf "$objects"' EXIT
python3 - "$objects" "$@" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
sources = [arg for arg in sys.argv[2:] if arg.endswith('.swift')]
(root / 'outputs.json').write_text(json.dumps({
    source: {'object': str(root / f'{index}.o')}
    for index, source in enumerate(sources)
}))
PY
swiftc -enable-batch-mode -output-file-map "$objects/outputs.json" "$@"
