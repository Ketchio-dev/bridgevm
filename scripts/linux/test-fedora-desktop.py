"""Run with python3 scripts/linux/test-fedora-desktop.py. No VM or Fedora image."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


class DesktopSmoke(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.linux = self.root / "linux"
        self.linux.mkdir()
        here = Path(__file__).resolve().parent
        for name in ("fedora-smoke.sh", "fedora-desktop-guest.sh", "fedora-desktop.py", "venus-readback.c"):
            shutil.copy(here / name, self.linux)
        shutil.copy(here.parent / "hvf-terminal-report.sh", self.root)
        self.script("cp", 'for dest; do :; done; : > "$dest"; chmod 400 "$dest"')
        self.script("truncate", '[[ -w $3 ]]')
        self.script("hdiutil", 'for seed; do :; done; /bin/bash -n "$seed/user-data"')
        self.script("probe", r'''
seed=${BRIDGEVM_NVME_DISK2%.iso}
stage=${seed##*/}
work=${seed%/media/*}
root=${work%/*}
cat "$seed/user-data" > "$work/$stage.seed"
{
    if [[ -n ${BRIDGEVM_DISPLAY_EXPORT_PPM:-} ]]; then
        echo 'Fedora GDM started; waiting for fedora on seat0'
        if [[ ! -e $root/greeter ]]; then echo 'Fedora GNOME Wayland user session OK'; fi
        if [[ -e $root/scene ]]; then
            [[ $BRIDGEVM_DISPLAY_EXPORT_MS == 100 ]]
            echo 'Venus: vkcube Wayland scene OK'
        fi
        if [[ -e $root/zink ]]; then echo 'Zink: verified two offscreen GL shader frames'; fi
        if [[ -e $root/depth ]]; then echo 'Zink: verified depth occlusion and disabled control'; fi
        if [[ -e $root/uniform ]]; then echo 'Zink: verified six uniform-driven GL frames (24576 pixels)'; fi
        cat "$root/frame" > "$BRIDGEVM_DISPLAY_EXPORT_PPM"
        # Like a real shutdown, replace a good scanout before serial is final.
        sleep 0.6
        for image in "$root"/pose*; do
            [[ -f $image ]] || break
            cat "$image" > "$work/pending"
            mv "$work/pending" "$BRIDGEVM_DISPLAY_EXPORT_PPM"
            sleep 0.4
        done
        : > "$BRIDGEVM_DISPLAY_EXPORT_PPM"
    fi
    if [[ $stage == second && -f $root/vk-depth ]]; then cat "$root/vk-depth"; fi
    printf 'Fedora %s OK\r\n' "$stage"
} > "$BRIDGEVM_BOOT_PROBE_SERIAL_OUT"
printf 'fixture\n=== EDK2 boot probe (with Apple hv_gic) ===\nstop: PSCI 0x84000008 (system off)\nserial raw bytes: 0 output bytes: 0\n--- serial (tail) ---\n\n--- end ---\n'
''')
        # Independent P6 fixture, with a small channel error as on a composited desktop.
        row = b"".join(bytes(rgb) * 80 for rgb in [(231, 42, 89), (29, 204, 171), (252, 188, 35), (64, 88, 222)])
        (self.root / "frame").write_bytes(b"P6\n320 240\n255\n" + row * 240)

    def script(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        path.chmod(0o755)

    def smoke(self, desktop=True, venus=False, success=True, depth=False, vk_depth=False):
        args = [self.linux / "fedora-smoke.sh"]
        if desktop:
            args.append("--desktop")
        args.extend(["unused.raw", self.root / "probe", self.root])
        if venus:
            args.append(self.root)
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   BRIDGEVM_LINUX_ZINK_DEPTH=str(int(depth)), BRIDGEVM_LINUX_ZINK_UNIFORM=str(int(depth)),
                   BRIDGEVM_LINUX_VENUS_DEPTH=str(int(vk_depth)))
        result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=15)
        logs = Path(result.stdout.splitlines()[0].split(": ", 1)[1])
        self.assertFalse((logs / "media").exists())
        self.assertEqual(result.returncode == 0, success, (result, (logs / "second.log").read_text()))
        return (logs / "first.seed").read_text(), (logs / "second.seed").read_text()

    def test_original_paths(self):
        first, second = self.smoke(desktop=False)
        self.assertNotIn("dnf", first)
        self.assertNotIn("gdm", second)
        first, second = self.smoke(desktop=False, venus=True)
        self.assertIn("install_timeout=240", first)
        self.assertIn("mesa-vulkan-drivers", first)
        self.assertIn("timeout 30 /tmp/readback", second)
        self.assertNotIn("gdm", second)
        self.assertNotIn("venus-depth", second)

    def test_optional_depth_requires_both_formats(self):
        for ext in ("c", "vert", "frag"):
            shutil.copy(Path(__file__).with_name(f"venus-depth.{ext}"), self.linux)
        self.script("glslangValidator", r'''
[[ $1 == -V && $2 == --vn && $4 == -o && $5 == */media/"$3.h" && $6 == */venus-depth."$3" && -f $6 ]]
echo "/* generated $3 */" > "$5"
''')
        markers = [f"Venus: verified {fmt} depth occlusion and controls (32768 RGBA8 pixels)\r\n"
                   for fmt in ("d16", "d32")]
        for marker in markers:
            (self.root / "vk-depth").write_text(marker)
            self.smoke(desktop=False, venus=True, vk_depth=True, success=False)
        (self.root / "vk-depth").write_text("".join(markers))
        first, second = self.smoke(desktop=False, venus=True, vk_depth=True)
        self.assertNotIn("venus-depth", first)
        for shader in ("vert", "frag"):
            self.assertIn(f"/* generated {shader} */", second)
        for fmt in ("d16", "d32"):
            self.assertIn(f"timeout 30 /tmp/venus-depth {fmt}", second)

    def test_desktop_requires_user_session_and_pattern(self):
        first, second = self.smoke()
        self.assertIn("gnome-session-wayland-session", first)
        self.assertIn("org.gnome.Shell@user.service", second)
        self.assertNotIn("vulkan-tools", first)
        (self.root / "greeter").touch()
        self.smoke(success=False)
        (self.root / "greeter").unlink()
        (self.root / "frame").write_bytes(b"P6\n320 240\n255\n" + bytes(320 * 240 * 3))
        self.smoke(success=False)

    def test_old_bars_in_a_wider_scanout_do_not_prove_repaint(self):
        # Observed during 1280 -> 1440: the old image was still left-aligned.
        # All four new quarter centers (180, 540, 900, 1260) hit the old bars.
        colors = [(230, 42, 89), (29, 204, 171), (252, 188, 35), (64, 88, 222)]
        for bar, repainted in [(320, False), (360, True)]:
            row = b"".join(bytes(rgb) * bar for rgb in colors).ljust(1440 * 3, b"\0")
            (self.root / "frame").write_bytes(b"P6\n1440 900\n255\n" + row * 900)
            self.smoke(success=repainted)

    def test_optional_scene(self):
        first, second = self.smoke(venus=True)
        self.assertNotIn("vulkan-tools", first)
        self.assertIn("timeout 30 /tmp/readback", second)
        (self.linux / "venus-scene.sh").write_text("echo fixture-scene\n")
        (self.linux / "zink-shader.c").write_text("/* fixture-shader */\n")
        (self.root / "zink").touch()
        self.smoke(venus=True, success=False)
        (self.root / "scene").touch()
        # A client can get all its buffers back while the desktop is frozen.
        # Rotate an 88px cube: each shaded face carries a centered teal mark.
        def pose(left, right):
            bg, light, dark, logo = bytes([51] * 3), bytes([95] * 3), bytes([75] * 3), bytes([2, 61, 69])
            margin = bg * ((320 - left - right) // 2)
            plain = margin + light * left + dark * right + margin

            def marked(gray, width):
                edge = gray * (width // 4)
                return edge + logo * (width // 2) + edge

            middle = margin + marked(light, left) + marked(dark, right) + margin
            field = bg * (320 * 76)
            return b"P6\n320 240\n255\n" + field + plain * 22 + middle * 44 + plain * 22 + field

        front = pose(0, 88)
        (self.root / "pose1").write_bytes(front)
        (self.root / "pose2").write_bytes(front)
        self.smoke(venus=True, success=False)
        # Each angled view differs from front by only 16 samples. Don't add
        # up small changes, but do count the 32 between the two angled views.
        (self.root / "pose2").write_bytes(pose(36, 80))
        (self.root / "pose3").write_bytes(front)
        self.smoke(venus=True, success=False)
        (self.root / "pose4").write_bytes(pose(80, 36))
        first, second = self.smoke(venus=True)
        self.assertIn("vulkan-tools", first)
        self.assertIn("echo fixture-scene", second)
        self.assertIn("libglvnd-devel", first)
        self.assertIn("/* fixture-shader */", second)
        self.assertNotIn("export BRIDGEVM_LINUX_ZINK_DEPTH=1", second)
        self.smoke(venus=True, depth=True, success=False)
        (self.root / "depth").touch()
        self.smoke(venus=True, depth=True, success=False)
        (self.root / "uniform").touch()
        _, with_depth = self.smoke(venus=True, depth=True)
        self.assertIn("export BRIDGEVM_LINUX_ZINK_DEPTH=1", with_depth)
        self.assertIn("export BRIDGEVM_LINUX_ZINK_UNIFORM=1", with_depth)
        (self.root / "zink").unlink()
        self.smoke(venus=True, success=False)

        # Execute just the embedded scene check, not cloud-init or the VM.
        self.script("timeout", 'shift 3; exec "$@"')
        check = second.split("python3 desktop.py --window\nfi\n", 1)[1].split("\nSESSION\n", 1)[0]
        marker = "echo 'Venus: vkcube Wayland scene OK'"
        for scene, ok in [(marker, True), (marker + " >&2", False), (marker + "; exit 1", False)]:
            (self.root / "venus-scene.sh").write_text(scene + "\n")
            run = subprocess.run(
                ["/bin/bash", "-eu", "-c", check], cwd=self.root, capture_output=True,
                env=dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}"),
            )
            self.assertEqual(run.returncode == 0, ok, run)


if __name__ == "__main__":
    unittest.main()
