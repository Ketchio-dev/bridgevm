#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
work=$(mktemp -d "${TMPDIR:-/tmp}/bridgevm-check.XXXXXX")
trap 'rm -rf "$work"' EXIT
host=$(rustc -vV | sed -n 's/^host: //p')
if ! cargo test -p bridgevm-hvf --example hvf_gic_boot_probe --locked --target "$host" \
    input_receipt_cross_language_transcript -- --nocapture --test-threads=1 > "$work/transcript" 2>&1; then
    cat "$work/transcript"
    exit 1
fi
sources=apps/macos/Sources/BridgeVMControl/HvfEngine
swiftc -parse-as-library \
    "$sources/HvfOrderedInputQueue.swift" "$sources/HvfGuestInputEncoding.swift" "$sources/HvfModifierChord.swift" "$sources/HvfControlChordKeys.swift" "$sources/HvfPointerInputEncoding.swift" "$sources/HvfPointerScrollEncoding.swift" \
    "$sources/HvfOrderedInputEvent.swift" "$sources/HvfInputReceiptEnvelope.swift" "$sources/HvfUnicodeInputRequest.swift" "$sources/HvfGuestResetRecord.swift" \
    tests/integration/input-receipt-transcript.swift -o "$work/receipt-contract"
"$work/receipt-contract" "$work/transcript"
