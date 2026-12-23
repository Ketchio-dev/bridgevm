"""python3 scripts/linux/test-run-desktop.py — real APFS clones, no VM or guest media."""

import os
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import tempfile
import unittest


LAUNCHER = Path(__file__).with_name("run-desktop.py")
PROBE = r'''#!/bin/bash
set -eu
[[ $BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX == 0 && $BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED == 1 ]] || exit 91
[[ $BRIDGEVM_DISABLE_XHCI == 0 && ${BRIDGEVM_RAMFB:-0} == 0 && $BRIDGEVM_VIRTIO_GPU == 1 ]] || exit 91
[[ -s $BRIDGEVM_AARCH64_UEFI_CODE ]] || exit 91
[[ $BRIDGEVM_LINUX_KEYBOARD == 1 ]] || exit 91
[[ -z ${BRIDGEVM_NVME_DISK2:-}${BRIDGEVM_VIRTIO_CONSOLE:-}${BRIDGEVM_VIRTIO_GPU_3D_BIND_ID:-} ]] || exit 91
[[ $BRIDGEVM_NVME_DISK_WRITABLE == 1 && $BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE == 1 ]] || exit 91
[[ $(<"$BRIDGEVM_NVME_DISK") == disk && $(<"$BRIDGEVM_AARCH64_UEFI_VARS") == vars ]] || exit 91
echo changed > "$BRIDGEVM_NVME_DISK"
echo changed > "$BRIDGEVM_AARCH64_UEFI_VARS"
run=${BRIDGEVM_DISPLAY_EXPORT_FB%/display.fb}
[[ $BRIDGEVM_INPUT_CONTROL == "$run/input.ctl" && -f $run/input.ctl ]] || exit 91
echo frame > "$run/display.fb"
echo cursor > "$run/display.cursor"
echo serial > "$BRIDGEVM_BOOT_PROBE_SERIAL_OUT"
if [[ -n ${BRIDGEVM_VIRTIO_GPU_3D:-} ]]; then
    [[ $BRIDGEVM_VIRTIO_GPU_3D == 1 && $BRIDGEVM_LINUX_VENUS == 1 ]] || exit 91
    [[ $BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL == venus && $BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB == 512 ]] || exit 91
    echo "$RENDER_SERVER_EXEC_PATH $VK_ICD_FILENAMES"
fi
'''
REPORT = '''echo 'fixture
=== EDK2 boot probe (with Apple hv_gic) ===
stop: PSCI 0x84000008 (system off)
serial raw bytes: 0 output bytes: 0
--- serial (tail) ---

--- end ---'
'''


@unittest.skipUnless(sys.platform == "darwin", "requires macOS clonefile")
class Desktop(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="linux test ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        for name in ("disk", "vars"):
            path = self.root / name
            path.write_text(name)
            path.chmod(0o400)

    def launch(self, ending, *args, status=0):
        probe = self.root / "probe"
        probe.write_text(PROBE + ending)
        probe.chmod(0o700)
        result = subprocess.run(
            [sys.executable, "-B", LAUNCHER.resolve(), "disk", "probe", ".", "--vars", "vars", *args],
            cwd=self.root, capture_output=True, text=True, timeout=10,
            env=dict(os.environ, BRIDGEVM_RAMFB="1", BRIDGEVM_NVME_DISK2="extra", BRIDGEVM_VIRTIO_CONSOLE="1",
                     BRIDGEVM_VIRTIO_GPU_3D_BIND_ID="1", BRIDGEVM_VIRTIO_GPU_3D="1",
                     BRIDGEVM_VIRTIO_NET="1", BRIDGEVM_VIRTIO_NET_BACKEND="loopback"),
        )
        self.assertTrue(result.stdout.startswith("Logs: "), result)
        run = Path(result.stdout.splitlines()[0][6:])
        viewer = shlex.split(result.stdout.splitlines()[1].split(": ", 1)[1])
        executable = str(self.root / args[args.index("--viewer") + 1]) if "--viewer" in args else "viewer"
        self.assertEqual(viewer, [executable, str(run / "display.fb"), str(run / "input.ctl")])
        log = (run / "run.log").read_text()
        self.assertEqual(result.returncode, status, (result, log))
        self.assertEqual({p.name for p in run.iterdir()}, {"run.log", "serial.log"})
        self.assertEqual((run / "serial.log").read_text(), "serial\n")
        for name in ("disk", "vars"):
            self.assertEqual((self.root / name).read_text(), name)
            self.assertEqual((self.root / name).stat().st_mode & 0o777, 0o400)
        return log

    def test_resource_selection_and_network_device(self):
        self.launch('''[[ $BRIDGEVM_SMP_CPUS == 2 && $BRIDGEVM_RAM_MIB == 3072 ]] || exit 91
[[ $BRIDGEVM_VIRTIO_NET == 1 && $BRIDGEVM_VIRTIO_NET_BACKEND == nat ]] || exit 91
''' + REPORT)
        self.launch('''[[ $BRIDGEVM_SMP_CPUS == 4 && $BRIDGEVM_RAM_MIB == 4096 ]] || exit 91
[[ -z ${BRIDGEVM_VIRTIO_NET+set} && -z ${BRIDGEVM_VIRTIO_NET_BACKEND+set} ]] || exit 91
''' + REPORT, "--cpus", "4", "--memory-mib", "4096", "--no-network")

    def test_invalid_resources_rejected_before_clone(self):
        for option, value in (("--cpus", "0"), ("--cpus", "124"), ("--memory-mib", "127"), ("--memory-mib", "261377")):
            with self.subTest(option=option, value=value):
                # A missing disk would fail at clone time; argument validation must win first.
                result = subprocess.run([sys.executable, "-B", LAUNCHER.resolve(), "missing", "probe", ".", option, value],
                                        cwd=self.root, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2, result)
                self.assertIn(f"{option} must be between", result.stderr)
                self.assertFalse(list(self.root.glob("linux.*")))

    def test_desktop_and_opt_in_venus(self):
        self.assertTrue(self.launch(REPORT, "--venus-prefix", ".").startswith("fixture\n"))
        server = self.root / "libexec/virgl_render_server"
        icd = self.root / "share/vulkan/icd.d/MoltenVK_icd.json"
        for path in (server, icd, self.root / "lib/libvirglrenderer.dylib", self.root / "lib/libMoltenVK.dylib"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        server.chmod(0o700)
        self.assertIn(f"{server} {icd}\n", self.launch(REPORT, "--venus-prefix", "."))

    def test_finder_locked_source_stays_locked(self):
        disk = self.root / "disk"
        os.chflags(disk, stat.UF_IMMUTABLE)
        self.addCleanup(os.chflags, disk, 0)
        self.launch(REPORT)
        self.assertTrue(disk.stat().st_flags & stat.UF_IMMUTABLE)

    def test_only_clean_guest_poweroff_succeeds(self):
        self.launch(REPORT.replace("PSCI 0x84000008 (system off)", "watchdog"), status=1)
        self.launch(REPORT + "exit 7\n", status=7)

    def test_managed_viewer_receives_both_paths_and_stops_before_cleanup(self):
        viewer = self.root / "my viewer"
        viewer.write_text('''#!/bin/bash
set -eu
[[ $1 == "${2%/*}/display.fb" && -f $2 ]] || exit 91
trap '[[ -f $2 ]] && touch reaped; exit' TERM
echo 'KEY enter' >> "$2"
while (( SECONDS < 6 )); do sleep 0.1; done
''')
        viewer.chmod(0o700)
        self.launch('''while [[ ! -s $BRIDGEVM_INPUT_CONTROL && $SECONDS -lt 4 ]]; do sleep 0.1; done
[[ $(<"$BRIDGEVM_INPUT_CONTROL") == 'KEY enter' ]] || exit 91
''' + REPORT, "--viewer", viewer.name)
        self.assertTrue((self.root / "reaped").exists())

    def test_launcher_stop_waits_for_probe_before_cleanup(self):
        log = self.launch('''trap 'test -f "$BRIDGEVM_NVME_DISK" && echo stopped; exit' TERM
kill -TERM "$PPID"
while (( SECONDS < 5 )); do sleep 0.1; done
''', status=143)
        self.assertIn("stopped", log)


if __name__ == "__main__":
    unittest.main()
