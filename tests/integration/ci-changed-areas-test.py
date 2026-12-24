#!/usr/bin/env python3
"""Run ci.yml's changed-areas step against fixed file lists.

clippy, msrv and the venus check are required checks that skip a pull request
when no Rust build input changed. A build input missing from that list would
let a lint or MSRV break through review, so this runs the step itself, taken
from ci.yml, with a stub `git` that checks the diff inputs. It also resolves
every include_str! and include_bytes! in the tree and requires each target to count as a build
input, and requires the build scripts to read no files, which the list
assumes. The macOS host contracts also exclude the standalone Python VM controls.

    python3 tests/integration/ci-changed-areas-test.py
"""

import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CI = ROOT / ".github/workflows/ci.yml"

SKIP_BUILD = {
    "Swift-only": ["apps/macos/Sources/BridgeVMControl/AppUIHost.swift",
                   "apps/macos/Tests/BridgeVMControlTests/VMConfigTests.swift"],
    "scripts-only": ["scripts/check-project.sh", "scripts/live-gates/guest_input_queue.py",
                     "scripts/win-assets/bv-window-inventory.cs", "tests/integration/guest-input-queue-test.py"],
    "docs-only": ["README.md", "docs/app-cli-create.md", "site/styles.css"],
}
RUN_BUILD = {
    ".rs": ["crates/bridgevm-hvf/src/lib.rs"],
    ".rs outside the crates": ["scripts/live-gates/example-tool.rs"],
    "Cargo.lock": ["Cargo.lock"],
    "rust-toolchain": ["rust-toolchain"],
    "rust-toolchain.toml": ["rust-toolchain.toml"],
    "ci.yml": [".github/workflows/ci.yml"],
    "build.rs": ["crates/bridgevm-hvf/build.rs"],
    "include_str! BvAgentEvent.swift": ["apps/macos/Sources/BridgeVMControl/HvfEngine/BvAgentEvent.swift"],
    "include_str! HvfClipboardPaste.swift": ["apps/macos/Sources/BridgeVMControl/HvfEngine/HvfClipboardPaste.swift"],
    "include_str! HvfLegacyInputActivity.swift": [
        "apps/macos/Sources/BridgeVMControl/HvfEngine/HvfLegacyInputActivity.swift"],
    "include_str! windows-hvf.json": ["capabilities/windows-hvf.json"],
    "include_str! bvagent.ps1": ["scripts/win-assets/bvagent.ps1"],
    "Swift plus one .rs": ["apps/macos/Sources/BridgeVMControl/AppUIHost.swift", "crates/bridgevm-media/src/lib.rs"],
}
INCLUDE_TOKEN = re.compile(r"\binclude(?:_str|_bytes)?!")
INCLUDE = re.compile(r'include(?:_str|_bytes)?!\s*\(\s*(?:concat!\s*\(\s*env!\s*\(\s*"(CARGO_MANIFEST_DIR|OUT_DIR)"'
                     r'\s*\)\s*,\s*)?"([^"]+)"')


def diff_step():
    import yaml
    workflow = yaml.safe_load(CI.read_text())
    job = workflow["jobs"]["changes"]
    step = next(step for step in job["steps"] if step.get("id") == "diff")
    # GitHub runs a step without `shell:` as `bash -e {0}`; so does this test.
    assert "shell" not in step and "defaults" not in workflow and "defaults" not in job, "diff step shell changed"
    return step["run"]


class ChangedAreas(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = pathlib.Path(tempfile.mkdtemp())
        (cls.work / "step.sh").write_text(diff_step())
        git = cls.work / "git"
        git.write_text('#!/bin/sh\n'
                       'case "$*" in\n'
                       '  "rev-parse --verify HEAD^2") exit 0 ;;\n'
                       '  "diff --name-only --no-renames HEAD^1 HEAD --") cat "$CHANGED_FILES" ;;\n'
                       '  *) exit 64 ;;\n'
                       'esac\n')
        git.chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        for path in cls.work.iterdir():
            path.unlink()
        cls.work.rmdir()

    def areas(self, files, event="pull_request"):
        (self.work / "files").write_text("".join(path + "\n" for path in files))
        output = self.work / "output"
        output.write_text("")
        env = dict(os.environ, PATH=f"{self.work}{os.pathsep}{os.environ['PATH']}", EVENT=event,
                   GITHUB_OUTPUT=str(output), CHANGED_FILES=str(self.work / "files"))
        subprocess.run(["bash", "-e", str(self.work / "step.sh")], env=env, check=True, stdout=subprocess.DEVNULL)
        return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_compile_only_jobs_skip_what_cannot_affect_rust(self):
        for name, files in SKIP_BUILD.items():
            with self.subTest(name):
                areas = self.areas(files)
                self.assertEqual(areas["rust_build"], "false")
                # test (macos-15) and the macOS host contracts still run.
                expected = "false" if name == "docs-only" else "true"
                self.assertEqual((areas["rust"], areas.get("host_contracts")), (expected, expected))

    def test_fedora_smoke_uses_its_own_fixtures_not_macos_builds(self):
        desktop = ["scripts/linux/" + name for name in ("fedora-smoke.sh", "fedora-desktop.py",
                   "fedora-desktop-guest.sh", "test-fedora-desktop.py", "fedora-devices.py",
                   "test-fedora-devices.py")]
        scene = ["scripts/linux/venus-scene.sh", "scripts/linux/test-venus-scene.sh"]
        for files in (desktop, scene, desktop + scene + ["scripts/linux/venus-readback.c", "scripts/linux/zink-shader.c"]):
            with self.subTest(files=files):
                self.assertEqual(self.areas(files), self.areas(["README.md"]))
        # A mixed PR or a rename out of a host input must retain that input's jobs.
        for other in ("crates/bridgevm-hvf/src/lib.rs", "scripts/run-venus-host-probe.sh",
                      "scripts/hvf-terminal-report.sh", "scripts/linux/new-tool.rs", "scripts/linux/other.sh",
                      "apps/macos/Sources/BridgeVMControl/AppUIHost.swift"):
            with self.subTest(other=other):
                self.assertEqual(self.areas(scene + [other]), self.areas([other]))
                self.assertEqual(self.areas([other])["rust"], "true")

    def test_linux_desktop_skips_only_swift_suites(self):
        desktop = ["scripts/linux/" + name for name in ("run-desktop.py", "desktop_stdio.py", "desktop_socket.py",
                   "desktop_mcp.py", "test-run-desktop.py", "test-desktop-mcp.py")]
        readme = "scripts/linux/README.md"
        docs = self.areas(["README.md"])
        self.assertEqual(self.areas([readme]), docs)
        for files in [[path] for path in desktop] + [desktop + [readme, "docs/agent-control.md"]]:
            with self.subTest(files=files):
                self.assertEqual(self.areas(files), dict(docs, rust="true", host_contracts="true"))
        # Mixed changes and both names of a rename must still select the other input's jobs.
        for other in ("scripts/linux/desktop_socket_v2.py", "scripts/linux/viewer.swift", "scripts/hvf-terminal-report.sh",
                      "apps/macos/Package.swift", "crates/bridgevm-hvf/src/lib.rs", ".github/workflows/ci.yml"):
            with self.subTest(other=other):
                expected = self.areas([other])
                self.assertEqual(expected["swift"], "true")
                self.assertEqual(self.areas(["scripts/linux/desktop_socket.py", other]), expected)

    def test_perf_contract_runs_in_truth_without_selecting_native_suites(self):
        import yaml
        path = "tests/integration/vm-bench-contract.py"
        truth = yaml.safe_load(CI.read_text())["jobs"]["truth"]
        self.assertNotIn("if", truth)
        self.assertTrue(any(step.get("run") == "python3 " + path and "if" not in step for step in truth["steps"]))
        for files in ([path], [path, "scripts/perf/vm_bench.py", "docs/plans/hvf-perf-optimization-plan.md"]):
            self.assertEqual(self.areas(files), self.areas(["README.md"]))
        # Both sides of a rename are classified, as are mixed changes.
        for other in ("tests/integration/vm-bench-contract2.py", "tests/integration/native-owned-runner-child.py",
                      "apps/macos/Package.swift", "crates/bridgevm-hvf/src/lib.rs", ".github/workflows/ci.yml"):
            self.assertEqual(self.areas([path, other]), self.areas([other]))
            self.assertEqual(self.areas([other])["rust"], "true")

    def test_python_automation_keeps_its_contracts_and_skips_unrelated_app_suites(self):
        import yaml
        automation = ["scripts/vmctl.py", "scripts/vmctl_frame.py", "scripts/vmctl_windows.py",
                      "scripts/bridgevm_mcp.py", "tests/integration/vmctl_fixture.py",
                      "tests/integration/vmctl-test.py", "tests/integration/vmctl-windows-test.py",
                      "tests/integration/vmctl-fixture-test.py", "tests/integration/bridgevm-mcp-test.py"]
        workflow = yaml.load((CI.parent / "host-python-contracts.yml").read_text(), Loader=yaml.BaseLoader)
        self.assertTrue(set(automation) <= set(workflow["on"]["pull_request"]["paths"]))
        jobs = workflow["jobs"]["contract"]["strategy"]["matrix"]["include"]
        commands = "\n".join(job["command"] for job in jobs)
        for path in automation:
            if path.endswith("-test.py"):
                self.assertIn(path, commands)
        for files in [[path] for path in automation] + [automation + ["docs/vmctl.md", ".github/workflows/host-python-contracts.yml"]]:
            with self.subTest(files=files):
                expected = dict(self.areas(["README.md"]), rust="true")
                if "scripts/vmctl_frame.py" in files:
                    expected["host_contracts"] = "true"  # Also used by the Linux launcher.
                self.assertEqual(self.areas(files), expected)
        for other in ("scripts/vmctl_new.py", "tests/integration/vmctl-new-test.py", "scripts/win-assets/bvagent.ps1",
                      "scripts/live-gates/guest_input_queue.py", "apps/macos/Package.swift",
                      "crates/bridgevm-cli/src/main.rs", ".github/workflows/ci.yml"):
            self.assertEqual(self.areas(automation + [other]), self.areas([other]))
            self.assertEqual(self.areas([other])["swift"], "true")

    def test_rust_build_inputs_run_them(self):
        for name, files in RUN_BUILD.items():
            with self.subTest(name):
                self.assertEqual(self.areas(files)["rust_build"], "true")

    def test_swift_compile_guard_uses_build_inputs_on_prs_only(self):
        import yaml
        jobs = yaml.safe_load(CI.read_text())["jobs"]
        guard = jobs["swift-compile-macos-26"]
        # Optional macOS jobs queue only after the required test has ended.
        for job in ("swift", "swift-optimized", "swift-compile-macos-26", "macos-contracts"):
            self.assertEqual(jobs[job]["needs"], ["changes", "test"])
            self.assertIn("!cancelled()", jobs[job]["if"])
        self.assertEqual(guard["runs-on"], "macos-26")
        self.assertIn("github.event_name == 'pull_request'", guard["if"])
        self.assertIn("needs.changes.outputs.swift_build == 'true'", guard["if"])
        self.assertIn("needs.changes.result != 'success'", guard["if"])
        for path in ("apps/macos/Tests/BridgeVMControlTests/HvfFramebufferDamageTests.swift",
                     "scripts/run-xctest-shim-suite.sh", ".github/workflows/ci.yml"):
            with self.subTest(path):
                self.assertEqual(self.areas([path])["swift_build"], "true")
        for files in (SKIP_BUILD["scripts-only"], RUN_BUILD[".rs"]):
            with self.subTest(files=files):
                areas = self.areas(files)
                self.assertEqual(areas["swift_build"], "false")
                self.assertEqual(areas["swift"], "true")
        self.assertEqual(self.areas(SKIP_BUILD["docs-only"])["swift_build"], "false")

    def test_main_and_scheduled_runs_run_everything(self):
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event):
                self.assertEqual(self.areas(SKIP_BUILD["docs-only"], event),
                                 {"rust": "true", "rust_build": "true", "host_contracts": "true", "swift": "true",
                                  "swift_build": "true", "venus": "true"})

    def test_every_include_target_is_a_rust_build_input(self):
        targets = set()
        sources = subprocess.run(["git", "ls-files", "*.rs"], cwd=ROOT, check=True, capture_output=True,
                                 text=True).stdout.split()
        for source in sources:
            path = ROOT / source
            text = "\n".join("" if line.lstrip().startswith("//") else line
                             for line in path.read_text(errors="replace").splitlines())
            for token in INCLUDE_TOKEN.finditer(text):
                where = f"{source}:{text.count(chr(10), 0, token.start()) + 1}"
                match = INCLUDE.match(text, token.start())
                self.assertIsNotNone(match, f"{where}: unrecognised include form; teach this test to resolve it")
                base, relative = match.groups()
                if base == "OUT_DIR":
                    continue  # generated by a build script, which reads no files
                directory = path.parent
                if base == "CARGO_MANIFEST_DIR":
                    while not (directory / "Cargo.toml").is_file():
                        directory = directory.parent
                    relative = relative.lstrip("/")
                target = pathlib.Path(os.path.normpath(directory / relative))
                self.assertTrue(target.is_file(), f"{where}: include target {target} is missing")
                targets.add(target.relative_to(ROOT).as_posix())
        self.assertIn("scripts/win-assets/bvagent.ps1", targets)
        for target in sorted(targets):
            with self.subTest(target):
                self.assertEqual(self.areas([target])["rust_build"], "true")

    def test_build_scripts_read_no_files(self):
        scripts = subprocess.run(["git", "ls-files", "build.rs", "*/build.rs"], cwd=ROOT, check=True,
                                 capture_output=True, text=True).stdout.split()
        self.assertTrue(scripts)
        for script in scripts:
            with self.subTest(script):
                text = (ROOT / script).read_text()
                self.assertIsNone(re.search(r"\bfs::|\bFile::|include_(?:str|bytes)!|rerun-if-changed=", text),
                                  "a build script reads files now: add them to rust_build in ci.yml")


if __name__ == "__main__":
    try:
        import yaml  # noqa: F401
    except ModuleNotFoundError:
        if os.environ.get("CI"):
            sys.exit("changed areas: FAIL (PyYAML is required here)")
        print("changed areas: SKIP (PyYAML not installed)")
        sys.exit(0)
    unittest.main()
