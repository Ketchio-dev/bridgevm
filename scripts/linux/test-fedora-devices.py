"""Run with python3 scripts/linux/test-fedora-devices.py. No VM or Fedora image."""

from importlib.util import module_from_spec, spec_from_file_location
import os
from pathlib import Path
import shutil
import struct
import subprocess
import unittest


HERE = Path(__file__).resolve().parent


def load(name):
    spec = spec_from_file_location(name.replace("-", "_"), HERE / f"{name}.py")
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


desktop = load("test-fedora-desktop")  # Keep the module: unittest would rerun a bare class.
devices = load("fedora-devices")


class Devices(unittest.TestCase):
    script = desktop.DesktopSmoke.script

    def setUp(self):
        desktop.DesktopSmoke.setUp(self)
        shutil.copy(HERE / "fedora-devices.py", self.linux)
        frames = range(1, 48001)
        (self.root / "pcm").write_bytes(bytes(4096) + struct.pack(
            "<96000H", *(half for i in frames for half in (i, 65535 - i))) + bytes(512))
        (self.root / "guest").write_text("Fedora devices guest OK\n")
        (self.root / "resized").write_bytes(b"P6\n1440 900\n255\n")
        # Like the probe: report the key live, act on the control file, and
        # write serial only at exit.
        self.script("probe", r'''
seed=${BRIDGEVM_NVME_DISK2%.iso}
stage=${seed##*/}
work=${seed%/media/*}
root=${work%/*}
cat "$seed/user-data" > "$work/$stage.seed"
if [[ $stage == second ]]; then
    env | grep ^BRIDGEVM_ > "$work/env"
    cat "$root/frame" > "$BRIDGEVM_DISPLAY_EXPORT_PPM"
    sleep 0.6
    [[ ! -s $BRIDGEVM_INPUT_CONTROL ]]
    if [[ -e $root/armed ]]; then
        for phase in armed key click; do
            [[ -f $root/$phase ]] || break
            cat "$root/$phase" > "$work/pending"
            mv "$work/pending" "$BRIDGEVM_DISPLAY_EXPORT_PPM"
            case $phase in armed) want=KEY;; key) want=POINTER;; click) want=RESIZE;; esac
            for ((i=0; i<30; i++)); do
                if grep -q "^$want " "$BRIDGEVM_INPUT_CONTROL"; then break; fi
                sleep 0.1
            done
        done
        sleep 0.4
        cat "$BRIDGEVM_INPUT_CONTROL" > "$work/commands"
        cat "$root/resized" > "$BRIDGEVM_DISPLAY_EXPORT_PPM"
        sleep 0.6
    elif [[ ! -e $root/nokey ]]; then
        echo 'xHCI setup-input injection setup-input fired: actions=a queued_actions=1'
        for ((i=0; i<50; i++)); do
            if grep -q '^RESIZE ' "$BRIDGEVM_INPUT_CONTROL"; then break; fi
            sleep 0.1
        done
        cat "$BRIDGEVM_INPUT_CONTROL" > "$work/commands"
        cat "$root/resized" > "$BRIDGEVM_DISPLAY_EXPORT_PPM"
        sleep 0.6
    fi
    cat "$root/pcm" > "$BRIDGEVM_HDA_PCM_OUT"
fi
{
    if [[ $stage == second ]]; then echo 'Fedora GNOME Wayland user session OK'; cat "$root/guest"; fi
    printf 'Fedora %s OK\r\n' "$stage"
} > "$BRIDGEVM_BOOT_PROBE_SERIAL_OUT"
printf 'fixture\n=== EDK2 boot probe (with Apple hv_gic) ===\nstop: PSCI 0x84000008 (system off)\nserial raw bytes: 0 output bytes: 0\n--- serial (tail) ---\n\n--- end ---\n'
''')

    def smoke(self, success=True, app=False):
        flags = ["--app-input"] if app else []
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}")
        result = subprocess.run(
            [self.linux / "fedora-smoke.sh", "--desktop", "--devices", *flags, "unused.raw", self.root / "probe", self.root],
            env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, success, result)
        self.assertTrue(result.stdout.startswith("Logs: "), result)
        logs = Path(result.stdout.splitlines()[0].split(": ", 1)[1])
        self.assertFalse((logs / "media").exists())
        return logs, result.stdout

    def test_drives_and_embeds_the_checks(self):
        logs, out = self.smoke()
        self.assertIn("scanout 1440x900, want 1440x900", out)
        self.assertIn("all 48000 frames exact", out)
        self.assertEqual((logs / "commands").read_text(), "POINTER click:16384x16384\nRESIZE 1440x900\n")
        env = (logs / "env").read_text().splitlines()
        self.assertIn("BRIDGEVM_DISABLE_XHCI=0", env)
        self.assertIn("BRIDGEVM_HDA=1", env)
        self.assertIn(f"BRIDGEVM_XHCI_SETUP_INPUT_SERIAL_MARKER={devices.READY}", env)
        # Nothing audible and no Mac microphone.
        self.assertFalse([line for line in env if "COREAUDIO" in line or "MICROPHONE" in line])
        first = (logs / "first.seed").read_text()
        self.assertIn("alsa-utils kernel-modules-$(uname -r)", first)
        self.assertIn("devices.py --guest", (logs / "second.seed").read_text())

    def test_app_input_needs_each_repaint_and_guest_receipt(self):
        def panel(name, rgb):
            frame = bytearray((self.root / "frame").read_bytes())
            for y in range(80, 160):
                offset = len(frame) - 3 * ((240 - y) * 320 - 10)
                frame[offset:offset + 60] = bytes(rgb) * 20
            (self.root / name).write_bytes(frame)

        (self.root / "resized").write_bytes(b"P6\n1440 900\n255\n" + bytes(1440 * 900 * 3))
        receipts = ("Fedora devices: Shell ready\nFedora devices: GTK Right OK\n"
                    "Fedora devices: GTK click OK\nFedora devices guest OK\n")
        (self.root / "guest").write_text(receipts)
        panel("armed", (255, 255, 255))
        # Even perfect guest receipts and a resize cannot substitute for a repaint.
        logs, out = self.smoke(app=True, success=False)
        self.assertEqual((logs / "commands").read_text(), "KEY right\n")
        self.assertIn("GTK input 1/3", out)
        panel("key", (255, 0, 255))
        logs, out = self.smoke(app=True, success=False)
        self.assertEqual((logs / "commands").read_text(), "KEY right\nPOINTER click:20480x16384\n")
        self.assertIn("GTK input 2/3", out)
        panel("click", (0, 255, 255))
        logs, out = self.smoke(app=True)
        self.assertIn("GTK input 3/3", out)
        self.assertEqual((logs / "commands").read_text(),
                         "KEY right\nPOINTER click:20480x16384\nRESIZE 1440x900\n")
        env = (logs / "env").read_text()
        self.assertNotIn("BRIDGEVM_XHCI_SETUP_INPUT", env)
        self.assertIn("BRIDGEVM_RAMFB=0", env)
        self.assertIn("app_input=1\n", (logs / "second.seed").read_text())
        for missing in ("Shell ready", "GTK Right OK", "GTK click OK"):
            (self.root / "guest").write_text(receipts.replace(missing, "missing"))
            self.smoke(app=True, success=False)

    def test_only_the_current_shell_can_arm_the_window(self):
        guest = (self.linux / "fedora-desktop-guest.sh").read_text()
        wait = guest[guest.index("wait_for_shell() {"):guest.index("confirmed=\n")]
        session = guest[guest.index('if [[ -n $1 ]]; then'):guest.index('if [[ -f venus-scene.sh ]]')]
        # Execute the actual gates against a fake journal and session bus, never the host's.
        fake = r'''
id() { echo 1000; }
shell_pid() { echo 42; }
sleep() { SECONDS=60; }
timeout() { shift; "$@"; }
journalctl() {
    [[ $* == *"-b "* && $* == *"_UID=1000 _PID=$marker MESSAGE_ID=f3ea493c22934e26811cd62abe8e203a" ]] && echo '{}'
}
systemctl() { echo 42; }
active=true
busctl() {
    case "$3" in
        call) echo "u $owner" ;;
        get-property) echo "b $active" ;;
        set-property) echo dismiss; active=false ;;
    esac
}
python3() { echo "panel $*"; }
'''
        for marker, owner, ok in [(41, 42, False), (42, 41, False), (42, 42, True)]:
            check = fake + wait + 'pid=$(wait_for_shell)\nset -- "$pid"\n' + session
            run = subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", check], capture_output=True,
                                 env=dict(marker=str(marker), owner=str(owner)), text=True, timeout=3)
            self.assertEqual(run.returncode == 0, ok, run)
            self.assertEqual(run.stdout.splitlines(), ["dismiss", "Fedora devices: Shell ready",
                                                       "panel -u desktop.py --window --app-input"] if ok else [])

    def test_each_failure_fails_the_smoke_and_says_why(self):
        def fails(name, content, why):
            path = self.root / name
            saved = path.read_bytes() if path.exists() else None
            path.write_bytes(content)
            logs, out = self.smoke(success=False)
            self.assertIn(why, out, [(p.name, p.read_text()[-600:]) for p in logs.iterdir() if p.suffix == ".log"])
            path.unlink() if saved is None else path.write_bytes(saved)

        fails("nokey", b"", "key cue NOT seen")
        fails("resized", b"P6\n1280 800\n255\n", "scanout 1280x800, want 1440x900")
        good = (self.root / "pcm").read_bytes()
        fails("pcm", bytes(9000), "pattern absent from 9000 captured bytes (0 not silent)")
        fails("pcm", good[:44096] + good[44100:], "differs after 10000 of 48000 frames")
        fails("guest", b"Fedora devices FAILED: fixture\n", "Fedora devices FAILED: fixture")

    def test_guest_input_and_mode_parsing(self):
        def taps(*streams, key_code=30):
            pipes = [os.pipe() for _ in streams]
            try:
                for (_, write), events in zip(pipes, streams):
                    os.write(write, b"".join(struct.pack("llHHi", 0, 0, *event) for event in events))
                devices.wait_taps([read for read, _ in pipes], seconds=0.2, key=key_code)
            finally:
                for read, write in pipes:
                    os.close(read)
                    os.close(write)

        key = [(4, 4, 0x70004), (1, 30, 1), (0, 0, 0), (1, 30, 2), (1, 30, 0)]
        click = [(1, 272, 1), (3, 0, 5), (1, 272, 0)]
        taps(key + click)
        taps(key, click)
        taps([(1, 106, 1), (1, 106, 0)], click, key_code=106)
        with self.assertRaisesRegex(RuntimeError, "want press, release"):
            taps(key, click, key_code=106)
        # A release on a second keyboard leaves the first one's A held down.
        with self.assertRaisesRegex(RuntimeError, "different devices"):
            taps(key[:3], [(4, 4, 0x70004), (1, 30, 0)], click)
        for broken in (key, key + [(1, 272, 1)], [(1, 30, 0), (1, 30, 1), (1, 272, 1), (1, 272, 0)]):
            with self.assertRaisesRegex(RuntimeError, "want press, release"):
                taps(broken)
        state = 'crtc[37]: crtc-0\n\tactive=1\n\tmode: "1280x800": 60 83500 1280\ncrtc[41]: crtc-1\n\tmode: "": 0 0\n'
        self.assertEqual(devices.active_modes(state), ["1280x800"])


if __name__ == "__main__":
    unittest.main()
