#!/usr/bin/env python3
"""Run ci.yml's changed-areas step against fixed file lists.

clippy, msrv and the venus check are required but skip a pull request that
changes no Rust build input. Rust reads some Swift, JSON and PowerShell files
with include_str!, so the last test fails when one of those is not listed.

    python3 tests/integration/ci-changed-areas-test.py
"""
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CI = (ROOT / ".github/workflows/ci.yml").read_text()
STEP = textwrap.dedent(CI.split("- id: diff", 1)[1].split("run: |\n", 1)[1].split("\n\n", 1)[0])
INCLUDE = re.compile(r'include(?:_str|_bytes)?!\s*\(\s*(?:concat!\s*\(\s*env!\s*\(\s*"(CARGO_MANIFEST_DIR|OUT_DIR)"'
                     r'\s*\)\s*,\s*)?"([^"]+)"')
CASES = {
    "README.md docs/cli.md site/styles.css .github/workflows/release.yml": "",
    "scripts/linux/run-desktop.py scripts/perf/vm_bench.py scripts/vmctl.py tests/integration/vmctl-test.py": "contracts",
    "scripts/live-gates/bridgevm-live": "contracts native",
    "scripts/win-assets/bv-window-inventory.cs": "contracts native windows",
    "apps/macos/Sources/BridgeVMControl/BridgeVMMark.swift": "contracts native swift_build",
    "crates/bridgevm-hvf/src/lib.rs": "contracts native rust_build venus",
    "scripts/linux/run-desktop.py crates/bridgevm-media/src/lib.rs": "contracts native rust_build",
    ".github/workflows/ci.yml": "contracts native rust_build swift_build venus windows",
}


def areas(files, event="pull_request"):
    with tempfile.TemporaryDirectory() as directory:
        work = pathlib.Path(directory)
        if event == "pull_request":
            (work / "git").write_text("#!/bin/sh\nprintf '%s\\n' $FILES\n")
            (work / "git").chmod(0o755)
        env = dict(os.environ, PATH=f"{work}{os.pathsep}{os.environ['PATH']}", EVENT=event, FILES=files,
                   GITHUB_OUTPUT=str(work / "output"))
        subprocess.run(["bash", "-e", "-c", STEP], cwd=work, env=env, check=True, stdout=subprocess.DEVNULL)
        values = dict(line.split("=") for line in (work / "output").read_text().splitlines())
    return " ".join(sorted(name for name, value in values.items() if value == "true"))


class ChangedAreas(unittest.TestCase):
    def test_file_lists(self):
        for files, expected in CASES.items():
            with self.subTest(files):
                self.assertEqual(areas(files), expected)

    def test_non_pr_runs_every_area_without_checkout(self):
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event):
                self.assertEqual(areas("", event), CASES[".github/workflows/ci.yml"])

    def test_every_include_target_is_a_rust_build_input(self):
        targets = set()
        for source in subprocess.check_output(["git", "ls-files", "*.rs"], cwd=ROOT, text=True).split():
            path = ROOT / source
            if not path.exists():
                continue
            for base, relative in INCLUDE.findall(path.read_text(errors="replace")):
                if base == "OUT_DIR":
                    continue
                directory = path.parent
                while base and not (directory / "Cargo.toml").is_file():
                    directory = directory.parent
                target = pathlib.Path(os.path.normpath(directory / relative.lstrip("/")))
                if target.is_file():
                    targets.add(target.relative_to(ROOT).as_posix())
        self.assertIn("scripts/win-assets/bvagent.ps1", targets)
        for target in targets:
            with self.subTest(target):
                self.assertIn("rust_build", areas(target))


if __name__ == "__main__":
    unittest.main()
