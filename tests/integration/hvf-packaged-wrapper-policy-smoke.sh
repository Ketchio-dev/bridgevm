#!/usr/bin/env bash
# A packaged wrapper runs only its own signed probe and swtpm, whatever the caller's environment says.
set -euo pipefail
ROOT_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
store="$(cd "$(mktemp -d /tmp/bridgevm-wrapper-policy.XXXXXX)" && pwd -P)"
trap 'rm -rf "$store"' EXIT
fail() { echo "packaged wrapper policy: FAIL ($*)" >&2; exit 1; }

contents="$store/BridgeVM.app/Contents"
probe="$contents/Resources/target/release/examples/hvf_gic_boot_probe"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources/scripts" "$(dirname "$probe")"
cp "$ROOT_REPO/scripts/run-hvf-windows-installed-boot.sh" "$ROOT_REPO/scripts/hvf-terminal-report.sh" "$contents/Resources/scripts/"
printf '#include <stdio.h>\nint main(int c,char**v){printf("ran %%s\\n",v[0]);return 0;}\n' | /usr/bin/cc -x c -o "$probe" -
cp "$probe" "$contents/MacOS/BridgeVMControl"
cp "$probe" "$contents/Helpers/swtpm"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.bridgevm.wrapper-policy-fixture</string>
<key>CFBundleExecutable</key><string>BridgeVMControl</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$contents/Helpers/swtpm" "$probe"
codesign --force --deep --sign - "$store/BridgeVM.app"
touch "$store/disk.raw" "$store/vars.fd" "$store/code.fd"
ln -s "$contents/Resources/scripts/run-hvf-windows-installed-boot.sh" "$store/outside-entry"
boot() {
  BRIDGEVM_PREBUILT_PROBE=/usr/bin/false CARGO_TARGET_DIR="$store/external" /bin/bash "$store/outside-entry" \
    --target "$store/disk.raw" --vars "$store/vars.fd" --firmware-code "$store/code.fd" --evidence-dir "$store/evidence" "$@"
}
boot || fail 'the packaged probe did not run'
grep -Fxq "ran $probe" "$store/evidence/run.log" || fail 'another probe ran'
# The fixture swtpm exits at once, so the start fails, but it must be the bundled one that ran.
if boot --vtpm-state-dir "$store/tpm" --swtpm-bin /usr/bin/true 2>/dev/null; then fail 'swtpm without sockets passed'; fi
grep -Fxq "ran $contents/Helpers/swtpm" "$store/evidence/swtpm-launch.log" || fail 'another swtpm ran'
printf '\n' >> "$contents/Resources/scripts/hvf-terminal-report.sh"
if output="$(boot 2>&1)"; then fail 'a tampered app ran'; fi
[[ "$output" == *'signature verification failed'* ]] || fail "tampering diagnostic: $output"
echo 'packaged wrapper policy: PASS'
