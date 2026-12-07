#!/usr/bin/env bash
# The Windows Coherence protocol lives in two languages that cannot import
# each other: the PowerShell agent answers the window verbs (WINLIST, WINBOUNDS,
# WINFOCUS, WINCLOSE and, for app windows, WINMIN, WINRESTORE, SHELLBAR, WINWATCH),
# and the Swift app sends them and parses the WIN rows it gets back; this check
# notices drift.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

AGENT=scripts/win-assets/bvagent.ps1; INVENTORY=scripts/win-assets/bvagent-window-inventory.ps1
HOST=apps/macos/Sources/BridgeVMControl/HvfEngine/HvfWindowInventoryRequest.swift
CHANNEL=crates/bridgevm-hvf/examples/hvf_gic_boot_probe/agent_console
TESTS=apps/macos/Tests/BridgeVMControlTests/HvfWindowInventoryRequestTests.swift
status=0
fail() { echo "FAIL: $1" >&2; status=1; }

# Every verb must exist on both sides.
VERBS="WINLIST WINBOUNDS WINFOCUS WINCLOSE WINMIN WINRESTORE SHELLBAR WINWATCH"
GUEST_COMMAND=apps/macos/Sources/BridgeVMControl/HvfEngine/HvfGuestCommand.swift
for verb in $VERBS; do
  grep -q "'$verb'" "$AGENT" || fail "$verb missing from the agent ($AGENT)"
  grep -q "\"$verb\"" "$GUEST_COMMAND" || fail "$verb missing from the app's relay verbs ($GUEST_COMMAND)"
done
grep -q "^    \$ready = 'READY .* appwindows'" "$AGENT" || fail "READY no longer advertises appwindows"
grep -q '\$W = \[BridgeVM.BvWindow\]' "$AGENT" || fail "WINLIST window P/Invoke type is not isolated from the channel type"
# PowerShell callbacks hung PS5.1/ARM64 (20260820-043633); the compiled-C# candidate is separately live-proven.
! grep -Eq '::EnumWindows|EnumWindows\(' "$AGENT" && grep -Fq 'Get-BvWindowInventoryLines' "$AGENT" && grep -Fq 'Get-BvWindowInventoryLines' "$INVENTORY" || fail "WINLIST must delegate to compiled-C# inventory, not a PowerShell native callback"
python3 -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]).read_bytes(); sys.exit(0 if p.count(b"\n") == p.count(b"\r\n") and b"\n" in p else 1)' "$AGENT" || fail "agent asset must use CRLF line endings"
core_end=$(grep -n '^\$K = Add-Type -MemberDefinition' "$AGENT" | cut -d: -f1 || true); window_decl=$(grep -n 'public static class BvWindow' "$AGENT" | cut -d: -f1 || true); [[ -n "$core_end" && -n "$window_decl" && "$window_decl" -gt "$core_end" ]] || fail "window declarations leaked back into the live-proven channel P/Invoke type"
grep -q '"WINLIST "' "$HOST" || fail "WINLIST missing from the host request ($HOST)"
for verb in $VERBS; do
  grep -q "\"$verb\"" "$CHANNEL/protocol.rs" && grep -q "\"$verb\"" "$CHANNEL/window_protocol.rs" || fail "$verb is not raw or not framed on the agent channel"
done
# The list grammar: WIN lines then a WINEND terminator; tests pin field order.
grep -q 'WIN ' "$INVENTORY" && grep -Fq 'test-bvagent-window-inventory-native-schema.ps1' .github/workflows/coherence-inventory-wire.yml || fail "inventory grammar lost its real-native-row wire contract"
# Lowercase $w aliases the case-insensitive $W window-API type variable.
grep -Eq '\$w = ' "$AGENT" && fail "a bare \$w assignment clobbers the \$W window-API type"
grep -q "Write-Line \$h 'WINEND' 'WINEND'" "$AGENT" || fail "agent no longer terminates with WINEND"
grep -q '"WINEND"' "$HOST" || fail "host parser no longer stops at WINEND"
# Optional key=value tokens may follow the title (min=1 fg=1 exe=<b64>): both host readers take them.
grep -Fq 'GuestWindowRecord(protocolLine: ' "$HOST" && grep -Fq 'parts.count >= 8' apps/macos/Sources/BridgeVMWindowProtocol/GuestWindowRecord.swift || fail "host parser delegation or shared WIN grammar with trailing tokens is missing"
grep -Fq 'fields.len() >= 8' "$CHANNEL/window_protocol.rs" || fail "channel no longer passes WIN rows with trailing tokens"
grep -q 'testOnlyCompleteMatchingRequestPublishesAndOnlyOnce' "$TESTS" || fail "WIN/WINEND framing test is gone"
grep -q 'line == "WINEND"' "$CHANNEL/window_protocol.rs" || fail "channel no longer frames WINLIST"

# The agent must post WM_CLOSE, never send it: a hung window must not hang the
# agent loop that every other verb shares.
grep -q 'PostMessage(\$hw, 0x10' "$AGENT" || fail "WINCLOSE no longer posts WM_CLOSE"
# WINCHANGED: window events are hooked in compiled C# on a thread of its own (BvWinWatch, in the
# BvClipWatch source), Read-Line writes the notice (with move= tokens when windows only moved) between replies,
# and the host prints it for the app with the agent's tokens.
grep -q 'SetWinEventHook' "$AGENT" && grep -Fq '[BridgeVM.BvWinWatch]::TakeNotice()' "$AGENT" && grep -Fq "Write-Line \$handle \$notice 'WINCHANGED'" "$AGENT" || fail "WINCHANGED must come from the compiled window watch through Read-Line"
grep -q 'BVAGENT WINCHANGED at=' "$CHANNEL/window_protocol.rs" && grep -q 'windows_changed(line)' "$CHANNEL/resident_service.rs" || fail "host no longer prints WINCHANGED for the app"

[[ $status -eq 0 ]] && echo "hvf windows coherence protocol: PASS"
exit $status
