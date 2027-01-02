#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/bridgevm-product-e2e.XXXXXX")"
WORK="$TMP"; trap 'rm -rf "$WORK"' EXIT
TMP="$TMP/space and apostrophe's"; mkdir "$TMP"; FAKE="$TMP/bin"; mkdir -p "$FAKE" "$TMP/assets"
CATALOG_VERIFIER="$("$ROOT/tests/integration/build-windows-catalog-verifier-test-helper.sh" "$TMP")"
cp "$ROOT/scripts/win-assets/"{autounattend.xml,bvinstall.cmd,bvdiskpart.txt,unattend.xml,bvagent.ps1,bvagent-firstboot.ps1,bvagent-input.ps1,bvagent-unicode-input.cs,bvagent-key-input.cs,bvagent-pointer-input.cs,bvagent-text-packets.cs,bvagent-text-packets-arm64.dll,bvagent-window-inventory.ps1,bv-window-inventory.cs,bvagent-task.ps1,bvagent-update.ps1} "$TMP/assets/"
printf 'fake ISO\n' > "$TMP/windows.iso"
python3 "$ROOT/tests/fixtures/make-synthetic-windows-guest-payload.py" "$TMP/payload" "$TMP/payload.tsv"
cat > "$FAKE/hdiutil" <<'MOCK'
#!/usr/bin/env bash
set -eu
python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@" >> "$BRIDGEVM_HDIUTIL_LOG"
case "$1" in
  attach)
    mountpoint=""; readonly=0
    while (( $# )); do
      [[ "$1" == -readonly ]] && readonly=1
      if [[ "$1" == -mountpoint || "$1" == -mountroot ]]; then mountpoint="$2"; shift; fi
      shift
    done
    if [[ -n "$mountpoint" ]]; then
      receipt=("$BRIDGEVM_TEST_OUTPUT"/bridgevm-win-source.*/provisioning/payload-receipt.tsv)
      [[ -f "${receipt[0]}" ]]
      [[ "${BRIDGEVM_FAIL_ATTACH:-0}" == 0 ]] || exit 1
      state="$BRIDGEVM_HDIUTIL_LOG.$readonly"
      printf '%s\n' "$mountpoint" > "$state"
      # A real detach reveals the original empty directory.
      rmdir "$mountpoint"
      ln -s "$(mktemp -d "$BRIDGEVM_TEST_OUTPUT/../volume.XXXXXX")" "$mountpoint"
    fi
    if [[ "$readonly" == 1 && -n "${BRIDGEVM_SLOW_ATTACH:-}" ]]; then
      echo attaching > "$BRIDGEVM_SLOW_ATTACH"; sleep 2
    fi
    if [[ -n "$mountpoint" && "$readonly" == 1 ]]; then
      mkdir -p "$mountpoint/sources" "$mountpoint/efi/boot"
      : > "$mountpoint/sources/install.wim"
      if [[ -n "${BRIDGEVM_COPY_CASE:-}" ]]; then printf '12345678' > "$mountpoint/sources/install.wim"; fi
      : > "$mountpoint/sources/boot.wim"
      echo theirs > "$mountpoint/autounattend.xml"; chmod 444 "$mountpoint/autounattend.xml"
      : > "$mountpoint/efi/boot/boot${BRIDGEVM_ISO_ARCH:-aa64}.efi"
      printf '/dev/disk-iso\t%s\n' "$mountpoint"
    elif [[ -n "$mountpoint" ]]; then
      mkdir "$mountpoint/WINSETUP" "$mountpoint/WINIMAGE"
      printf '/dev/disk-destination\n/dev/disk-destinations1\t%s\n/dev/disk-destinations2\t%s\n' "$mountpoint/WINSETUP" "$mountpoint/WINIMAGE"
    else
      printf '/dev/disk-destination\n'
    fi
    ;;
  detach)
    if [[ "$2" == /dev/disk-iso ]]; then readonly=1; else readonly=0; fi
    if [[ -n "${BRIDGEVM_BUSY_ONCE:-}" && -f "$BRIDGEVM_HDIUTIL_LOG.0" && ! -f "$BRIDGEVM_HDIUTIL_LOG.busy$readonly" ]] \
      || [[ -n "${BRIDGEVM_BUSY_ONCE:-}" && "$readonly" == 1 && ! -f "$BRIDGEVM_HDIUTIL_LOG.busy1" ]]; then
      : > "$BRIDGEVM_HDIUTIL_LOG.busy$readonly"; exit 16
    fi
    state="$BRIDGEVM_HDIUTIL_LOG.$readonly"
    if [[ -f "$state" ]]; then
      IFS= read -r mountpoint < "$state"
      [[ -L "$mountpoint" ]]
      rm "$mountpoint" "$state"
      mkdir "$mountpoint"
    fi
    ;;
  info) ;;
  *) exit 2 ;;
esac
MOCK
cat > "$FAKE/newfs_msdos" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BRIDGEVM_HDIUTIL_LOG.newfs"
MOCK
cp "$FAKE/newfs_msdos" "$FAKE/newfs_exfat"
cat > "$FAKE/cp" <<'MOCK'
#!/usr/bin/env bash
[[ -z "${BRIDGEVM_SLOW_COPY:-}" || "$1" != */install.wim ]] || { echo "$PPID $$" > "$BRIDGEVM_SLOW_COPY"; exec sleep 30; }
if [[ "$1" == */install.wim && -n "${BRIDGEVM_COPY_CASE:-}" ]]; then
  # Hold the copy at half size, or simulate a late failure with all bytes present.
  case "$BRIDGEVM_COPY_CASE" in
    half) printf '1234' > "$2" ;;
    fail) /bin/cp "$@" || exit 1 ;;
  esac
  for _ in {1..100}; do
    grep -qF '[build-src] copied ' "$BRIDGEVM_HDIUTIL_LOG.stdout" && break
    sleep 0.1
  done
  [[ "$BRIDGEVM_COPY_CASE" != fail ]] || exit 42
fi
exec /bin/cp "$@"
MOCK
cat > "$FAKE/dd" <<'MOCK'
#!/usr/bin/env bash
cat >/dev/null
MOCK
cat > "$FAKE/sync" <<'MOCK'
#!/usr/bin/env bash
echo '[mock] sync'
MOCK
cat > "$FAKE/mkfile" <<'MOCK'
#!/usr/bin/env bash
for argument in "$@"; do output="$argument"; done
: > "$output"
MOCK
cat > "$FAKE/rsync" <<'MOCK'
#!/usr/bin/env bash
source_path="${@: -2:1}"; destination="${@: -1}"
cp -R "$source_path/." "$destination/"
rm -f "$destination/sources/install.wim"
MOCK
chmod 755 "$FAKE/"*
build_source() {
BRIDGEVM_TEST_OUTPUT="$TMP/output" BRIDGEVM_HDIUTIL_LOG="$TMP/$1.log" BRIDGEVM_FAIL_ATTACH="$2" \
ISO="$TMP/windows.iso" ASSETS="$TMP/assets" OUT="$TMP/output/source.raw" \
WINDOWS_GUEST_PAYLOAD_DIR="$TMP/payload" WINDOWS_GUEST_PAYLOAD_MANIFEST="$TMP/payload.tsv" WINDOWS_GUEST_PAYLOAD_CATALOG_VERIFIER="$CATALOG_VERIFIER" \
TMPDIR="$TMP" PATH="$FAKE:/usr/bin:/bin:/usr/sbin:/sbin" \
  "$ROOT/scripts/build-hvf-windows-scripted-source.sh" >"$TMP/$1.log.stdout"
}
build_source hdiutil 0
build_source hdiutil 0
# The original empty fixture skips percentage reporting, but still finishes.
if grep -qF '[build-src] copied ' "$TMP/hdiutil.log.stdout"; then exit 1; fi
grep -Fxq '[build-src] finishing installation media' "$TMP/hdiutil.log.stdout"
BRIDGEVM_COPY_CASE=half build_source half 0
grep -Fxq '[build-src] copied 50% of the Windows image' "$TMP/half.log.stdout"
grep -FxA1 '[build-src] finishing installation media' "$TMP/half.log.stdout" | grep -Fxq '[mock] sync'
if BRIDGEVM_COPY_CASE=fail build_source copy-failed 0; then
  echo 'expected the Windows image copy to fail' >&2; exit 1
else
  [[ $? == 42 ]]
fi
grep -Fxq '[build-src] copied 99% of the Windows image' "$TMP/copy-failed.log.stdout"
if grep -Eq '100%|finishing installation media|\[mock\] sync|DONE:' "$TMP/copy-failed.log.stdout"; then
  echo 'failed copy reported completion' >&2; exit 1
fi
# A FAT32 volume big enough for install.wim can take macOS 27 more than its 20 seconds to open.
grep -q -- '-F 16 .*/dev/disk-destinations1$' "$TMP/hdiutil.log.newfs"
if build_source failed 1; then echo "expected forced ISO attach failure" >&2; exit 1; fi
# An x64 ISO is refused once mounted, before the destination disk is made or anything is copied.
if BRIDGEVM_ISO_ARCH=x64 build_source x64 0 2>"$TMP/x64.err"; then echo "expected the x64 ISO refusal" >&2; exit 1; fi
grep -q '^FAIL: not-arm64-iso' "$TMP/x64.err" || { cat "$TMP/x64.err" >&2; exit 1; }
python3 - "$TMP/x64.log" <<'PY'
import json,sys
commands=[json.loads(line) for line in open(sys.argv[1])]; assert [c[0] for c in commands if c[0] != "info"]==["attach","detach"], commands
PY
python3 - "$TMP/hdiutil.log" "$TMP/windows.iso" <<'PY'
import json,sys
commands=[json.loads(line) for line in open(sys.argv[1])]; assert sum(c[0]=="attach" for c in commands)==6; assert sum(c[0]=="detach" for c in commands)==6; assert sum("-readonly" in c for c in commands)==2; assert sum(sys.argv[2] in c for c in commands)==2
PY
python3 "$ROOT/tests/integration/source-builder-mount-layout.py" "$TMP"
# Cancel (SIGTERM to the builder) stops the copy it waits on and still detaches both disks.
# A brief hold by another process must not leave either volume hidden and block Try Again.
BRIDGEVM_BUSY_ONCE=1 BRIDGEVM_SLOW_COPY="$TMP/copy.pids" build_source cancel 0 & job=$!
for _ in {1..100}; do [[ -s "$TMP/copy.pids" ]] && break; sleep 0.1; done
read -r builder copy < "$TMP/copy.pids"
kill -TERM "$builder"; wait "$job" 2>/dev/null || true
if kill -0 "$copy" 2>/dev/null; then kill "$copy"; echo "the copy outlived the cancelled builder" >&2; exit 1; fi
python3 - "$TMP/cancel.log" <<'PY'
import json,sys
from pathlib import Path
commands=[json.loads(line) for line in open(sys.argv[1])]
for n in ("0", "1"):
    assert Path(sys.argv[1]+".busy"+n).exists(), "missed the busy detach"
    assert not Path(sys.argv[1]+"."+n).exists(), "cancel left a busy volume attached"
iso = next(c for c in commands if "-mountpoint" in c)
assert not Path(iso[iso.index("-mountpoint") + 1]).parent.exists(), "cancel left the mount directory"
PY
# The app crashing or being force-quit signals nothing: the builder notices its parent is gone and stops the same way.
BRIDGEVM_SLOW_COPY="$TMP/orphan.pids" build_source orphan 0 & app=$!
for _ in {1..100}; do [[ -s "$TMP/orphan.pids" ]] && break; sleep 0.1; done
read -r builder copy < "$TMP/orphan.pids"
[[ "$(ps -o ppid= -p "$builder" | tr -d ' ')" == "$app" ]] || { echo "the builder is not the stand-in app's child" >&2; exit 1; }
kill -KILL "$app"; wait "$app" 2>/dev/null || true
for _ in {1..50}; do kill -0 "$copy" 2>/dev/null || kill -0 "$builder" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$copy" 2>/dev/null || kill -0 "$builder" 2>/dev/null; then
  kill "$copy" "$builder" 2>/dev/null; echo "the builder outlived the app that started it" >&2; exit 1
fi
python3 - "$TMP/orphan.log" <<'PY'
import json,sys
commands=[json.loads(line) for line in open(sys.argv[1])]
assert sorted(c[1] for c in commands if c[0]=="detach")[-3:]==["/dev/disk-destination","/dev/disk-destination","/dev/disk-iso"], commands
PY
# Cancel while the ISO is being attached: it must not stay attached, or each retry fails as busy.
BRIDGEVM_SLOW_ATTACH="$TMP/attach.pids" build_source cancel-attach 0 & job=$!
for _ in {1..100}; do [[ -s "$TMP/attach.pids" ]] && break; sleep 0.1; done
sleep 0.3
builder="$(pgrep -f "$ROOT/scripts/build-hvf-windows-scripted-source.sh" | while read -r pid; do
  [[ "$(ps -o ppid= -p "$pid" | tr -d ' ')" != "$job" ]] || echo "$pid"; done)"
kill -TERM "$builder"; if wait "$job" 2>/dev/null; then echo "the cancelled builder reported success" >&2; exit 1; fi
sleep 2.5
python3 - "$TMP/cancel-attach.log" <<'PY'
import json,sys
commands=[json.loads(line) for line in open(sys.argv[1])]
assert [c[:2] for c in commands if c[0]=="detach"]==[["detach","/dev/disk-iso"]], commands
PY
# A volume that is busy for a moment does not throw the finished setup disk away.
BRIDGEVM_BUSY_ONCE=1 build_source busy 0
grep -q '^\[build-src\] DONE' "$TMP/busy.log.stdout"
python3 - "$TMP/busy.log" <<'PY'
import json,sys
commands=[json.loads(line) for line in open(sys.argv[1])]
assert [c[1] for c in commands if c[0]=="detach"][-4:]==["/dev/disk-destination","/dev/disk-destination","/dev/disk-iso","/dev/disk-iso"], commands
PY
