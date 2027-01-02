#!/usr/bin/env python3
"""Exercise the ordinary native CLI entry point with owned, read-only fixtures."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
from native_app_status_contract import check_status
from native_app_text_contract import check_text
def run(binary, arguments, expected, home=None):
    process = subprocess.Popen(
        [str(binary), "--cli", *arguments], stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, start_new_session=True,
        env={**os.environ, "CFFIXED_USER_HOME": str(home)} if home else None,
    )
    try:
        stdout, stderr = process.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.communicate(timeout=1)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate(timeout=1)
        raise AssertionError("Native CLI did not exit within 10 seconds") from None
    assert process.returncode == expected, (arguments, process.returncode, stderr.decode(errors="replace"))
    return stdout, stderr


def tree(root):
    return {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest()
            if path.is_file() else "directory" for path in sorted(root.rglob("*"))}


def check_id_guidance(binary, root):
    """The command that finds an ID must list the library the failed command named."""
    def suggested(output):
        return shlex.split(output.decode("utf-8").split("Run `bridgevm app ", 1)[1].split("`", 1)[0])

    library, home = root / "Dev's other VMs", root / "home"
    default = home / "Library/Application Support/BridgeVM/vms"
    library.mkdir()
    default.mkdir(parents=True)
    before = tree(root)
    for arguments, status in (
        (["start"], 2), (["start", "Dev VM"], 2), (["inspect", "dev-mv"], 1), (["status", "dev-mv"], 1),
        (["install", "dev-mv"], 1), (["snapshot-restore", "dev-mv"], 1),
        (["snapshot-export", "dev-mv", str(root / "export")], 1), (["data-disk-list", "dev-mv"], 1),
        (["data-disk-export", "dev-mv", "data-1.raw", str(root / "export")], 1),
    ):
        selected = [*arguments, "--library", str(library)]
        output, error = run(binary, selected, status, home)
        command = suggested(output + error)
        assert command[:2] == ["list", "--library"] and len(command) == 3, (arguments, command)
        assert os.path.samefile(command[2], library), (arguments, command)
        output, error = run(binary, arguments, status, home)
        command = suggested(output + error)
        # A temporary home can sit behind the /var link, so a resolved path may be named.
        assert command == ["list"] or os.path.samefile(command[2], default), (arguments, command)
        output, _ = run(binary, [*selected, "--json"], status, home)
        reason = json.loads(output).get("unavailableReason", "") if output else ""
        assert "--library" not in reason, (arguments, reason)
    assert tree(root) == before, "ID guidance queries changed a library"


def main():
    assert len(sys.argv) == 2, "usage: native-app-cli-contract.py ABSOLUTE_BINARY"
    binary = Path(sys.argv[1])
    assert binary.is_absolute() and not binary.is_symlink()
    with tempfile.TemporaryDirectory(prefix="bridgevm-native-cli-contract-") as temporary:
        root = Path(temporary)
        library = root / "vms"
        output, error = run(binary, ["--help"], 0)
        assert b"BridgeVM native app CLI" in output and not error
        output, error = run(binary, ["list", "--library", str(library), "--json"], 0)
        absent = json.loads(output)
        assert absent["schema"] == "bridgevm.app-library.v1"
        assert absent["complete"] and absent["records"] == [] and not error
        assert not library.exists(), "Read-only query created the library"
        entry = library / "개발-vm"
        entry.mkdir(parents=True)
        configuration = {
            "id": "../../wrong-id", "name": "개발 VM", "displayName": "개발 VM",
            "backendKind": "hvf-engine", "bundlePath": str(entry),
            "runnerPath": "", "launchSpecPath": "", "handoffPath": "",
            "sshKeyPath": "private-key-path-must-not-be-rendered", "sshUser": "fixture-user",
            "leasesPath": "", "guestName": "", "displayWidth": 1280, "displayHeight": 800,
            "memMiB": 6144, "cpuCount": 4, "installPending": False,
        }
        (entry / "vm.json").write_text(json.dumps(configuration), encoding="utf-8")
        before = tree(root)
        output, error = run(binary, ["inspect", "개발-vm", "--library", str(library), "--json"], 0)
        snapshot = json.loads(output)
        assert snapshot["complete"] and len(snapshot["records"]) == 1 and not error
        record = snapshot["records"][0]
        assert record["id"] == "개발-vm" and record["runtimeState"] == "unobserved"
        assert record["cpuCount"] == 4 and record["memoryMiB"] == 6144
        assert b"private-key-path-must-not-be-rendered" not in output
        repeated, repeated_error = run(binary, ["inspect", "개발-vm", "--library", str(library), "--json"], 0)
        assert repeated == output and not repeated_error, "Unchanged inventory JSON is not stable"
        output, error = run(binary, ["readiness", "개발-vm", "--library", str(library), "--json"], 1)
        readiness = json.loads(output)
        assert readiness["schema"] == "bridgevm.app-readiness.v1" and not error
        assert not readiness["launchReady"] and readiness["launchBlockers"]
        assert all(issue["scope"] == "launch" for issue in readiness["launchBlockers"])
        assert all(issue["scope"] == "release" for issue in readiness["releaseBlockers"])
        output, error = run(binary, ["unsupported", "개발-vm", "--library", str(library)], 2)
        assert not output and error
        run(binary, ["inspect", "missing", "--library", str(library), "--json"], 1)
        assert tree(root) == before, "Native queries changed input files or created runtime state"
        check_status(binary, library, run, tree); check_text(binary, run, tree)
        with tempfile.TemporaryDirectory(prefix="bridgevm-native-id-") as guidance:
            check_id_guidance(binary, Path(guidance))
        corrupt = library / "corrupt"
        corrupt.mkdir()
        (corrupt / "vm.json").write_text("broken configuration", encoding="utf-8")
        before = tree(root)
        output, error = run(binary, ["list", "--library", str(library), "--json"], 1)
        snapshot = json.loads(output)
        assert not snapshot["complete"] and len(snapshot["records"]) == 1
        assert len(snapshot["issues"]) == 1 and not error
        assert tree(root) == before
    print("native app CLI: PASS (real CLI processes, synthetic status owner, fixtures unchanged; no GUI or VM requested)")

if __name__ == "__main__":
    main()
