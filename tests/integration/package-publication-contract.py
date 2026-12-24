#!/usr/bin/env python3
"""The release archives: real tar, stub codesign and hdiutil. A failed or refused run leaves no output."""
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
CODESIGN = '#!/bin/bash\n[[ "$MODE" != unsigned ]]\n'
HDIUTIL = '''#!/bin/bash
archive="${@: -1}"
echo "$1" >> "$LOG"
[[ "$1" == verify ]] || { printf image > "$archive"; exit; }
[[ "$MODE" != corrupt ]] || { echo "hdiutil: verify failed - image data corrupted" >&2; exit 1; }
[[ "$MODE" != busy || "$(grep -c verify "$LOG")" != 1 ]] ||
  { echo "hdiutil: verify failed - Resource temporarily unavailable" >&2; exit 1; }
'''


class PackagePublicationTests(unittest.TestCase):
    def package(self, kind, mode="", existing=False):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        app = root / "BridgeVM.app/Contents"
        app.mkdir(parents=True)
        (app / "payload").write_bytes(b"app bytes")
        (app / "payload").chmod(0o751)
        (app / "link").symlink_to("payload")
        (root / "bin").mkdir()
        for name, body in (("codesign", CODESIGN), ("hdiutil", HDIUTIL)):
            (root / "bin" / name).write_text(body)
            (root / "bin" / name).chmod(0o755)
        output = root / "out" / kind
        output.parent.mkdir()
        if existing:
            output.write_bytes(b"previous")
        self.log = root / "log"
        result = subprocess.run(
            ["bash", str(SCRIPTS / f"package-{kind}.sh"), "--app", str(app.parent), "--output", str(output)],
            env=dict(os.environ, PATH=f"{root}/bin:{os.environ['PATH']}", MODE=mode, LOG=str(self.log)),
            capture_output=True, text=True, timeout=30)
        left = sorted(path.name for path in output.parent.iterdir())
        self.assertEqual(left, [kind] if existing or result.returncode == 0 else [], result.stderr)
        return result.returncode, output

    def test_archives(self):
        self.assertEqual(self.package("dmg")[0], 0)
        status, output = self.package("tarball")
        self.assertEqual(status, 0)
        with tarfile.open(output) as archive:
            self.assertEqual(archive.getmember("BridgeVM.app/Contents/payload").mode, 0o751)
            self.assertEqual(archive.getmember("BridgeVM.app/Contents/link").linkname, "payload")

    def test_refusals(self):
        for kind, mode in (("dmg", "unsigned"), ("tarball", "unsigned"), ("dmg", "corrupt")):
            self.assertNotEqual(self.package(kind, mode)[0], 0, (kind, mode))
        for kind in ("dmg", "tarball"):
            status, output = self.package(kind, existing=True)
            self.assertNotEqual(status, 0)
            self.assertEqual(output.read_bytes(), b"previous")

    def test_busy_dmg_is_verified_again(self):
        self.assertEqual(self.package("dmg", "busy")[0], 0)
        self.assertEqual(self.log.read_text().split(), ["create", "verify", "verify"])


if __name__ == "__main__":
    unittest.main()
