#!/usr/bin/env python3
"""The physical-Mac live queue: submit a job, run it at its commit, report the result."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import unittest

LIVE = Path(__file__).resolve().parents[2] / "scripts/live-gates"
FILES = ("bridgevm-live", "bridgevm-live-worker.sh", "live-process-cleanup.sh", "install-studio-queue.sh",
         "com.ketchio.bridgevm-live.plist")
TIER = """#!/bin/bash
out="$3"; echo "tier ran $1"; echo '{"pass": true}' > "$out/receipt.json"
echo "${SECRET:-no secret}"
case "$5" in
  fail) exit 3 ;;
  slow) touch "$out/started"; sleep 60 ;;
  leftover) mkdir -p "$out/private/bridgevm-e2e-leftover.abcdef"; exit 1 ;;
esac
"""


class LiveQueueTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.live = self.root / "a repo/scripts/live-gates"
        self.live.mkdir(parents=True)
        for name in FILES:
            shutil.copy(LIVE / name, self.live)
        (self.live / "run-tier.sh").write_text(TIER)
        (self.live / "run-tier.sh").chmod(0o755)
        git = ["git", "-C", self.root / "a repo", "-c", "user.name=t", "-c", "user.email=t@t"]
        for command in (["init", "-q"], ["add", "."], ["commit", "-qm", "fixture"]):
            subprocess.run([*git, *command], check=True)
        self.queue = self.root / "a queue"
        self.environment = dict(os.environ, HOME=str(self.root), BRIDGEVM_LIVE_ROOT=str(self.queue), SECRET="leaked",
                                BRIDGEVM_LIVE_WORK=str(self.root / "work"), BRIDGEVM_LIVE_MIN_FREE_GIB="0")

    def cli(self, *arguments):
        return subprocess.run([self.live / "bridgevm-live", *arguments], env=self.environment, capture_output=True, text=True)

    def submit(self, job):
        result = self.cli("submit", "t1-snapshot", "--job-id", job)
        self.assertEqual(result.stdout, job + "\n", result.stderr)

    def worker(self):
        return subprocess.run([self.live / "bridgevm-live-worker.sh"], env=self.environment, capture_output=True, text=True,
                              timeout=60).returncode

    def test_jobs_run_and_report(self):
        self.submit("good")
        self.submit("fail")
        self.assertEqual(self.worker(), 0)
        self.assertIn("state=done", self.cli("status", "good").stdout)
        self.assertIn("result=pass", self.cli("status", "good").stdout)
        self.assertIn("result=fail\nexit_code=3", self.cli("status", "fail").stdout)
        self.assertEqual(self.cli("receipt", "good").stdout, '{"pass": true}\n')
        self.assertIn("tier ran t1-snapshot\nno secret\n", self.cli("logs", "good").stdout)
        self.assertEqual(list((self.root / "work").iterdir()), [])
        self.assertEqual(self.queue.stat().st_mode & 0o777, 0o700)

    def test_bad_submissions_are_refused(self):
        self.submit("used")
        for arguments in (["t0-check"], ["t1-restore-boot"], ["t1-snapshot", "--sha", "0" * 40],
                          ["t1-snapshot", "--job-id", "../escape"], ["t1-snapshot", "--job-id", "used"]):
            self.assertEqual(self.cli("submit", *arguments).returncode, 2, arguments)
        self.assertEqual(self.cli("status").stdout, "queued   used\n")

    def test_cancel_queued_and_running(self):
        self.submit("slow")
        worker = subprocess.Popen([self.live / "bridgevm-live-worker.sh"], env=self.environment,
                                  stdout=subprocess.PIPE, text=True)
        deadline = time.monotonic() + 30
        while not (self.queue / "running/slow/started").exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.submit("waiting")
        self.assertEqual(self.worker(), 0)  # a second worker leaves the running job alone
        for job in ("waiting", "slow"):
            self.assertEqual(self.cli("cancel", job).returncode, 0)
        output, _ = worker.communicate(timeout=60)
        fence = self.queue / "worker-cleanup-required"
        self.assertEqual(worker.returncode, 0, output + (fence.read_text() if fence.exists() else ""))
        for job in ("waiting", "slow"):
            self.assertIn("result=canceled", self.cli("status", job).stdout)

    def test_low_disk_space_runs_nothing(self):
        self.submit("good")
        self.environment["BRIDGEVM_LIVE_MIN_FREE_GIB"] = "999999"
        self.worker()
        self.assertIn("result=refused-free-space", self.cli("status", "good").stdout)

    def test_leftover_private_tree_stops_the_queue(self):
        self.submit("leftover")
        self.assertEqual(self.worker(), 126)
        self.submit("next")
        self.assertEqual(self.worker(), 126)
        self.assertEqual(self.cli("status").stdout, "queued   next\nrunning  leftover\n")
        (self.queue / "worker-cleanup-required").unlink()
        shutil.rmtree(self.queue / "running/leftover/private")
        self.assertEqual(self.worker(), 0)
        self.assertIn("result=interrupted-worker-exit", self.cli("status", "leftover").stdout)
        self.assertIn("result=pass", self.cli("status", "next").stdout)

    def test_lock_of_a_dead_worker_is_taken_over(self):
        self.submit("good")
        dead = subprocess.Popen(["true"])
        dead.wait()
        (self.queue / "worker.lock").mkdir()
        (self.queue / "worker.lock/pid").write_text(f"{dead.pid}\n")
        self.worker()
        self.assertIn("result=pass", self.cli("status", "good").stdout)

    def install(self, *arguments):
        shims = self.root / "bin"
        shims.mkdir(exist_ok=True)
        for name, status in (("launchctl", 0), ("pgrep", 1)):
            (shims / name).write_text(f'#!/bin/sh\necho "{name} $*" >> "{self.root}/calls"\nexit {status}\n')
            (shims / name).chmod(0o755)
        environment = dict(self.environment, PATH=f"{shims}:{os.environ['PATH']}")
        return subprocess.run([self.live / "install-studio-queue.sh", *arguments], env=environment, capture_output=True, text=True)

    def test_installed_agent_starts_the_worker(self):
        agent = self.root / "Library/LaunchAgents/com.ketchio.bridgevm-live.plist"
        self.assertEqual(self.install("--dry-run").returncode, 0)
        self.assertFalse(agent.exists())
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("launchctl bootstrap", (self.root / "calls").read_text())
        self.submit("good")
        subprocess.run(plistlib.loads(agent.read_bytes())["ProgramArguments"], check=True, capture_output=True, timeout=60)
        self.assertIn("result=pass", self.cli("status", "good").stdout)


if __name__ == "__main__":
    unittest.main()
