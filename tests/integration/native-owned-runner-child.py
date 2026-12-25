#!/usr/bin/env python3
"""Private fake child for the actual app/runner channel integration test."""
import json
import os
from pathlib import Path
import signal
import sys
import time


def main(config):
    root, role = Path(config["root"]), config["role"]
    stopped = False

    def stop(_signal, _frame):
        nonlocal stopped
        stopped = True

    signal.signal(signal.SIGTERM, stop)
    key = sys.stdin.buffer.read()
    assert key == bytes([0x42]) * 32 and os.environ["BRIDGEVM_TPM_KEY_STDIN"] == "1"
    assert os.environ["BRIDGEVM_VIRTIO_CONSOLE_CTL"] == config["control"]
    identity = {"role": role, "pid": os.getpid(), "parent": os.getppid(),
                "nonce": config["nonce"], "keyBytesRead": len(key)}
    temporary = root / (role + ".started.tmp")
    temporary.write_text(json.dumps(identity))
    temporary.replace(root / (role + ".started"))
    print("BVAGENT SERVICE start t=1", flush=True)
    print("BVAGENT READY host=fixture t=2", flush=True)
    deadline = time.monotonic() + 15
    while not stopped and time.monotonic() < deadline and not (root / "fixture-release").exists():
        commands = Path(config["control"]).read_text()
        # The app's Stop, or an explicit Force Stop: the fixture guest turns off on either.
        if "shutdown.exe /s /t 0\n" in commands or "shutdown.exe /p /f\n" in commands:
            (root / "guest-command-observed").write_text("owned fixture only\n")
            break
        time.sleep(0.01)


if __name__ == "__main__":
    main(json.loads(__FIXTURE_CONFIG_LITERAL__))
