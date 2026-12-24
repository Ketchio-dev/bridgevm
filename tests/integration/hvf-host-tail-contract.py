#!/usr/bin/env python3
"""Which records may follow the final report's footer, in every reader of a run.log.

The Python binding, the packaged shell reader, the evidence CLI and T17's tail admit
the host's teardown records within 16 records and 4 KiB, and nothing else.
"""

from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LIVE_GATES = ROOT / "scripts/live-gates"
sys.path.insert(0, str(LIVE_GATES))
from hvf_host_tail import bounded_host_shutdown_tail  # noqa: E402
from hvf_terminal_report import system_off_offset  # noqa: E402


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


READERS = load("hvf_stop_readers_contract", ROOT / "tests/integration/hvf-stop-readers-contract.py")
B7 = load("audio_teardown_result", ROOT / "scripts/audio-teardown-result.py")
POLL = "hda poll: polls=3 gap_le_10ms=2 max_gap_ms=250 msis_sent=1\n"
CONTINUITY = "hda CoreAudio continuity: active_callbacks=412 gaps=4 callback_frames=480\n"
DISPLAY = "ramfb display timing: ticks=4960 late_le_1ms=4100\n"
OLDER = "hda stream: runs=1 cbl_ms=20.000\nhda repeat: passes=12\nhda CoreAudio timing: callbacks=10\n"
ENQUEUE = "hda CoreAudio callback enqueue: state=stopping reason=stopping-enqueue-during-reset osstatus=-66632 expected=true\n"
VIRGL = "Sep  1 12:57:02  virgl_render_server[43160] <Debug>: socket disconnected\n"
FULL = POLL + READERS.TEARDOWN + CONTINUITY + DISPLAY


def padded(size: int) -> str:
    head = "hda CoreAudio stats: a="
    return head + "1" * (size - len(head) - 1) + "\n"


TAILS = {
    "nothing": ("", True),
    "every record": (FULL, True),
    "records of older builds": (POLL + OLDER + ENQUEUE + READERS.TEARDOWN, True),
    "sixteen records": (POLL * 16, True),
    "seventeen records": (POLL * 17, False),
    "4096 bytes": (padded(4096), True),
    "4097 bytes": (padded(4097), False),
    "guest text": (FULL + "guest text\n", False),
    "a trailing space": (POLL[:-1] + " \n", False),
    "a carriage return": (POLL[:-1] + "\r\n", False),
    "a negative value": (POLL.replace("=3", "=-3"), False),
    "an unknown record": ("hda guest: a=1\n", False),
    "an active enqueue failure": (ENQUEUE.replace("state=stopping", "state=active"), False),
}


class HostTailContract(unittest.TestCase):
    def test_every_reader_admits_only_bounded_host_records(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / "run.log"
            for name, (tail, admitted) in {**TAILS, "the render server's line": (FULL + VIRGL, True)}.items():
                with self.subTest(name):
                    data = READERS.honest(tail=tail.encode())
                    log.write_bytes(data)
                    self.assertEqual(system_off_offset(data) is not None, admitted)
                    for reader in (["/bin/bash", "scripts/hvf-terminal-report.sh"],
                                   [sys.executable, str(LIVE_GATES / "hvf_terminal_evidence.py")]):
                        run = subprocess.run([*reader, "--require-system-off", str(log)], cwd=ROOT, capture_output=True, timeout=60)
                        self.assertEqual(run.returncode, 0 if admitted else 1, (reader, run.stderr))
                    self.assertEqual(bounded_host_shutdown_tail(tail), admitted and VIRGL not in tail)

    def test_b7_reads_the_stats_fields_the_sink_prints(self):
        probe = ROOT / "crates/bridgevm-hvf/examples/hvf_gic_boot_probe"
        [fields] = [found[1] for source in probe.glob("hda_coreaudio*.rs")
                    if (found := re.search(r'"hda CoreAudio stats: (frames_rendered=\{[^"]*)"', source.read_text(encoding="utf-8")))]
        self.assertEqual(tuple(re.findall(r"([a-z_]+)=", fields)), B7.STAT_FIELDS)


if __name__ == "__main__":
    unittest.main(verbosity=2)
