"""Synthetic native CLI and Guest Tools for vmctl subprocess tests. Use only test inputs."""
import base64
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import struct
import sys
import threading
import uuid


VM = "개발-vm"
IDS = (VM, "other-vm")
EXEC_OUTPUT = "synthetic guest output"
APP_ID = "Fixture.편집기"
APP_NAME = "편집기"
GUEST_FILE = r"C:\out\result.txt"
LINUX_FILE = "/home/me/result.txt"


def native(root, args):
    """Run as the temporary bridgevm executable. Never use a caller-supplied path."""
    folder = root / "library"
    argv = [arg for arg in args if arg != "--json"]
    i = argv.index("--library")
    if argv[i + 1] != str(folder):
        sys.exit("Expected the fixture library")
    del argv[i:i + 2]
    _, command, *ids = argv
    vm = ids[0] if ids else None
    selected = ids or IDS
    with (root / "calls").open("a") as calls:
        print(json.dumps(args), file=calls)

    if command in ("list", "inspect"):
        records = [dict(id=name, displayName=name, backendKind="hvf-engine", cpuCount=4,
                        guestOS="linux" if (folder / name / "linux").exists() else "windows", memoryMiB=6144,
                        installPending=False, bundlePath=str(folder / name), configPath=str(folder / name / "vm.json"),
                        runtimeState="unobserved", recoveryObservations=[]) for name in selected]
        return dict(schema="bridgevm.app-library.v1", libraryPath=str(folder), complete=True, records=records, issues=[])
    if command == "snapshot-list":
        return dict(schema="bridgevm.app-snapshot-list.v1", vmID=vm, scope="saved-snapshots", complete=True,
                    snapshots=[dict(id="20261212-120000.snapshot", name="private label", date="2026-12-12T12:00:00Z",
                                    live=False, snapshotPath=str(folder / vm / "snapshot"))])
    if command == "settings":
        return dict(schema="bridgevm.app-settings.v1", vmID=vm, scope="saved-configuration", backendKind="hvf-engine",
                    displayWidth=1280, displayHeight=800, networkEnabled=False, hardwareCursor=True,
                    secondDisplayEnabled=True, gamepadEnabled=True, cameraEnabled=True,
                    libraryScreenPreviewEnabled=False, libraryScreenPreview="private",
                    dataDiskCount=2, portForwardCount=1, portForwards="8080:80", dataDisks=["private"],
                    installerISOConfigured=False, isoPath="/private/installer.iso",
                    sharedFolderConfigured=True, sharedFolderDirection="mac-to-windows",
                    additionalMacFolderCount=2, additionalWindowsFolders=[{"hostPath": "/private/extra"}],
                    windowsCopyFolder=dict(hostPath="/private/share", guestPath=r"C:\private"),
                    sharedFolderHostPath="/private/share", sharedFolderGuestPath=r"C:\private",
                    configPath=str(folder / vm / "vm.json"))  # Unknown host fields must not leak through MCP.
    if command == "readiness":
        return dict(schema="bridgevm.app-readiness.v1", id=vm, libraryPath=str(folder), backendKind="hvf-engine",
                    runtimeState="unobserved", engineChecksPerformed=True, launchReady=True, suspendStatePresent=False, launchBlockers=[],
                    releaseBlockers=[], recoveryObservations=[])

    state = folder / vm / "state"
    run = json.loads(state.read_text())
    pid = int((root / "pid").read_text())
    app = run.get("appInstanceID", "fixture-app")
    target = dict(appInstanceID=app, processID=pid, runToken=run.get("token"))
    if command == "status":
        sessions = []
        if run:
            sessions.append(dict(ownership="owned", configurationMatch="same", connectionState="connected",
                                 guestServiceStarted=run.get("agent", True), ownedProcess=dict(processID=pid, token=run["token"])))
            if "standardAutomationPaths" in run:
                sessions[0]["standardAutomationPaths"] = run["standardAutomationPaths"]
            if run.get("asleep"):
                sessions[0].update(connectionState="booting", guestAsleep=True, guestServiceStarted=False)
            if run.get("paused"):
                sessions[0]["paused"] = True
            if run.get("suspending"):
                sessions[0].update(paused=True, suspending=True)
        return dict(schema="bridgevm.app-runtime.v1", scope="app-observation", vmID=vm, libraryPath=str(folder),
                    savedConfiguration={"state": "present"}, complete=True, appInstanceID=app, sessions=sessions,
                    runtimeState="observed" if sessions else "unobserved")
    if command == "start":
        if not run:
            state.write_text(json.dumps(dict(token=str(uuid.uuid4()))))
        return dict(schema="bridgevm.app-start.v2", scope="app-owned-runtime-start", vmID=vm,
                    libraryPath=str(folder), appInstanceID=app, started=True, observation={"phase": "started"})
    if not run:
        sys.exit("Fixture VM is stopped")
    control = dict(vmID=vm, scope="app-owned-runtime-control", target=target)
    if command == "stop":
        state.write_text("{}")
        return dict(control, schema="bridgevm.app-stop.v2", libraryPath=str(folder),
                    complete=True, observation={"phase": "completed"})
    state.write_text(json.dumps(dict(run, paused=command == "pause")))
    return dict(control, schema="bridgevm.app-pause.v1", operation=command, requested=True)


def reply(command):
    if command.startswith("powershell.exe -NoProfile -NonInteractive -EncodedCommand "):
        return command, EXEC_OUTPUT  # Never interpret or execute the payload.
    verb, request, *rest = command.split()
    if verb == "STARTAPPS":
        return command, "|".join(base64.b64encode(value.encode()).decode() for value in (APP_NAME, APP_ID))
    if verb == "STARTAPP":
        return command, "BVSTARTAPP ok" if base64.b64decode(request).decode() == APP_ID else "BVSTARTAPP refused"
    if verb == "PING":
        name = base64.b64encode("칠 🙂".encode()).decode()
        if rest[1] == "set":  # The relay's label leaves the text out.
            return command.rpartition(" ")[0], "SENT value" + ("\n| DONE" if rest[7] != "-" else "")
        if rest[1] == "press":
            return command, "SENT invoke\n| DONE" if rest[5] == name else "ERR missing"
        return command, (f"button 1 20 10 60 40 {name} bnVtN0J1dHRvbg== -\n| edit 1 20 60 200 24 - - password\n"
                         f"| document 0 20 90 200 24 - - +{name}\n| END complete")
    if verb == "TEXTINPUT":
        if rest[1:] == ["S"]:
            return f"{verb} {request}", f"BVTEXT_UNSUPPORTED {request}"  # The text goes as keys.
        events = len(base64.b64decode(rest[0]).decode().encode("utf-16-le"))
        return f"{verb} {request}", f"BVINPUT_INSERTED {request} {events}"
    if verb == "POINTERINPUT":
        action = base64.b64decode(rest[0]).partition(b":")[0]
        events = {b"drag": 14, b"doubleclick": 4, b"move": 1}.get(action, 2)
        return f"{verb} {request}", f"BVINPUT_INSERTED {request} {events}"
    return f"{verb} {request}", f"BVINPUT_INSERTED {request} 2"


class Fixture:
    vm = VM

    def __init__(self, root):
        self.bridgevm = root / "bridgevm"
        self.library = root / "library"
        self.commands = []
        self.live = []
        self.sleep_after_key = False
        self.sleep_receipt = False
        self.reject_click = False
        self.active_displays = 1
        self.exec_status = 0
        self.exec_output = EXEC_OUTPUT
        self.received = {}
        self.window = "123 456 -4 50 800 600"
        self.window_flags = "fg=1"
        self.other_windows = []
        self.focus_outcome = "ok"
        (root / "pid").write_text(str(os.getpid()))
        (root / "calls").touch()
        self.bridgevm.write_text(f"#!{sys.executable}\n" + Path(__file__).read_text())
        self.bridgevm.chmod(0o700)
        for name in IDS:
            bundle = self.library / name
            logs = bundle / "logs/hvf"
            logs.mkdir(parents=True)
            (bundle / "state").write_text(json.dumps({"token": "fixture-run"} if name == VM else {}))
            (bundle / "metadata").mkdir()
            (bundle / "metadata/hvf.ctl").touch()
            (logs / "input.ctl").touch()
            (logs / "run.log").write_text("BVAGENT SERVICE start\n")
            header = struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2)
            (logs / "display.fb").write_bytes(header + bytes.fromhex("0000ff00 ff000000"))

    @property
    def calls(self):
        return [json.loads(line) for line in (self.bridgevm.parent / "calls").read_text().splitlines()]

    def copy(self, command, log):
        """The relay's file copy: one fixed Windows file, and whatever was put."""
        verb, request, *fields = command.split()
        folder, *path = (base64.b64decode(field).decode() for field in fields if field != "name")
        if verb == "BVDROP":
            item, = Path(folder).iterdir()
            self.received[item.name] = item.read_bytes()
            name = base64.b64encode(item.name.encode()).decode()
            print(f"BVAGENT DROP done {request} files=1 bytes={item.stat().st_size} name={name} t=1", file=log, flush=True)
        elif path == [GUEST_FILE]:
            Path(folder, "0").mkdir(parents=True)
            Path(folder, "0/result.txt").write_text("from Windows")
            Path(folder, "items").write_text("f 0/result.txt\n")
            print(f"BVAGENT DRAGOUT done {request} files=1 bytes=12 t=1", file=log, flush=True)
        else:
            print(f"BVAGENT DRAGOUT none {request}", file=log, flush=True)

    def linux(self, command, log):
        """qemu-guest-agent through the probe (qemu_guest_agent.rs). Scripts are recognised, never run."""
        _, action, request, _, *fields = command.split()
        fields = [base64.b64decode(field).decode() for field in fields]
        if action == "exec" and fields == ["refused"]:
            answer = f"BVQGA failed {request}: not run: disabled"
        elif action == "exec" and fields == ["slow"]:
            answer = f"BVQGA failed {request}: not finished at the time limit"
        elif action == "exec":
            output = self.exec_output
            if fields[0].startswith("umask 077; mktemp -d /var/tmp/bridgevm-put."):
                output = "/var/tmp/bridgevm-put.abcdefghij"
            elif "loginctl" in fields[0]:
                output = base64.b64encode("/home/me/Desktop/메모 (2).txt".encode()).decode()
            answer = f"BVAGENT CMD BVQGA {request} exit=0\n| {output}\nBVAGENT END BVQGA {request}"
        elif action == "put" and "full" not in Path(fields[0]).name:
            self.received[fields[1]] = Path(fields[0]).read_bytes()
            answer = f"BVQGA done {request} bytes={Path(fields[0]).stat().st_size}"
        elif action == "get" and fields[0] == LINUX_FILE:
            Path(fields[1]).write_text("from Linux")
            answer = f"BVQGA done {request} bytes=10"
        else:
            answer = f"BVQGA failed {request}: No such file or directory"
        print(answer, file=log, flush=True)

    def serve(self, stop):
        with ExitStack() as files:
            channels = []
            for name in IDS:
                bundle = self.library / name
                ctl = files.enter_context((bundle / "metadata/hvf.ctl").open())
                log = files.enter_context((bundle / "logs/hvf/run.log").open("a"))
                channels.append((ctl, log, files.enter_context((bundle / "logs/hvf/input.ctl").open())))
            while not stop.wait(0.01):
                for ctl, log, live in channels:
                    for line in live:  # The VMM's own keyboard and mouse (device_apply.rs).
                        self.live.append(line.rstrip("\n"))
                        verb, value = self.live[-1].split(" ", 1)
                        if self.sleep_after_key and verb == "KEY":
                            state = self.library / self.vm / "state"
                            state.write_text(json.dumps(dict(json.loads(state.read_text()), asleep=True)))
                            print("BVSLEEP asleep", file=log, flush=True)
                        if value == "nokey" or self.reject_click and value.startswith("click:"):
                            print("live input rejected: kind=key parse_error=arbitrary_text", file=log, flush=True)
                        elif not value.startswith("move:"):
                            shown = "Key(<redacted>)" if verb == "KEY" else f'Pointer("{value}")'
                            suffix = " asleep" if self.sleep_receipt else ""
                            print(f"live input accepted: command={shown}{suffix}", file=log, flush=True)
                    for line in ctl:
                        command = line.rstrip("\n")
                        self.commands.append(command)
                        if command.startswith(("BVDROP ", "BVDRAGOUT ")):
                            self.copy(command, log)
                            continue
                        if command.startswith("WINLIST "):
                            for row in self.other_windows:
                                print(f"BVAGENT {command} WIN {row}", file=log)
                            title = base64.b64encode("문서 🙂".encode()).decode()
                            print(f"BVAGENT {command} WIN {self.window} {title} {self.window_flags}", file=log)
                            print(f"BVAGENT {command} WINEND", file=log, flush=True)
                            continue
                        if command.startswith("WINRESTORE focus:"):
                            if not self.window.startswith(command.split(":", 1)[1].rpartition(":")[0].replace(":", " ") + " "):
                                print(f"BVAGENT {command} -> ERR WINRESTORE", file=log, flush=True)
                                continue
                            if self.focus_outcome == "ok":
                                self.window_flags = "fg=1"
                            if self.focus_outcome == "restart":
                                print("BVAGENT re-READY guest", file=log)
                            status = "ERR" if self.focus_outcome == "refused" else "OK"
                            print(f"BVAGENT {command} -> {status} WINRESTORE", file=log, flush=True)
                            continue
                        if command.startswith("BVQGA "):
                            self.linux(command, log)
                            continue
                        label, output = reply(command)
                        code = 0
                        if command.startswith("powershell.exe "):
                            code, output = self.exec_status, self.exec_output
                        if command.startswith("POINTERINPUT "):
                            # BuildPointer checks the display before the window for WIDTHxHEIGHT/ requests.
                            geometry, slash, target = base64.b64decode(command.split()[2]).decode().partition("/")
                            _, _, target = target.partition("@")
                            if self.active_displays != 1 and slash and "x" in geometry:
                                code, output = 1, (f'BVINPUT_FAILED {label.split()[1]} Exception calling "BuildPointer" '
                                                   'with "1" argument(s): "pointer-input-display"')
                            elif target and target.replace(":", " ").replace(",", " ") != self.window:
                                code, output = 1, 'BVINPUT_FAILED "pointer-input-window"'
                        print(f"BVAGENT CMD {label} exit={code}\n| {output}\nBVAGENT END {label}", file=log, flush=True)


@contextmanager
def library(temp):
    """The caller owns temp. The first VM starts connected and the second stopped."""
    root = temp.resolve() / "vmctl-fixture"
    root.mkdir()
    fixture = Fixture(root)
    stop = threading.Event()
    thread = threading.Thread(target=fixture.serve, args=(stop,))
    thread.start()
    try:
        yield fixture
    finally:
        stop.set()
        thread.join()


if __name__ == "__main__" and Path(__file__).name == "bridgevm":
    print(json.dumps(native(Path(__file__).resolve().parent, sys.argv[1:])))
