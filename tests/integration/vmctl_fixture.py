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


def native(root, args):
    """Run as the temporary bridgevm executable. Never use a caller-supplied path."""
    folder = root / "library"
    argv = args.copy()
    if "--json" in argv:
        argv.remove("--json")
    if "--library" not in argv:
        sys.exit("Expected the fixture library")
    i = argv.index("--library")
    if argv[i:i + 2] != ["--library", str(folder)]:
        sys.exit("Expected the fixture library")
    del argv[i:i + 2]
    if argv == ["app", "list"]:
        command, selected = "list", IDS
    elif len(argv) == 3 and argv[0] == "app" and argv[2] in IDS:
        _, command, vm = argv
        selected = [vm]
    else:
        sys.exit("Unknown fixture VM or command")
    if command not in ("list", "inspect", "settings", "snapshot-list", "readiness", "status", "pause", "resume", "start", "stop"):
        sys.exit("Unknown fixture command")
    with (root / "calls").open("a") as calls:
        print(json.dumps(args), file=calls)

    if command in ("list", "inspect"):
        records = [dict(id=name, displayName=name, backendKind="hvf-engine", cpuCount=4, memoryMiB=6144,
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
                    sharedFolderConfigured=True, sharedFolderHostPath="/private/share", sharedFolderGuestPath=r"C:\private",
                    configPath=str(folder / vm / "vm.json"))  # Unknown host fields must not leak through MCP.
    if command == "readiness":
        return dict(schema="bridgevm.app-readiness.v1", id=vm, libraryPath=str(folder), backendKind="hvf-engine",
                    runtimeState="unobserved", engineChecksPerformed=True, launchReady=True, suspendStatePresent=False, launchBlockers=[],
                    releaseBlockers=[], productLimitations=[], recoveryObservations=[])

    state = folder / vm / "state"
    run = json.loads(state.read_text())
    pid = int((root / "pid").read_text())
    app = "fixture-app"
    target = dict(appInstanceID=app, processID=pid, runToken=run.get("token"))
    if command == "status":
        sessions = []
        if run:
            sessions.append(dict(ownership="owned", configurationMatch="same", connectionState="connected",
                                 guestServiceStarted=True, ownedProcess=dict(processID=pid, token=run["token"])))
            if "standardAutomationPaths" in run:
                sessions[0]["standardAutomationPaths"] = run["standardAutomationPaths"]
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
    if command.startswith("STARTAPPS "):
        return command, "|".join(base64.b64encode(value.encode()).decode() for value in (APP_NAME, APP_ID))
    if command.startswith("STARTAPP "):
        launch, _, tag = command.rpartition(" ")
        if launch == "STARTAPP " + base64.b64encode(APP_ID.encode()).decode() and str(uuid.UUID(tag)) == tag:
            return command, "BVSTARTAPP ok"
        raise ValueError("Expected the fixture AppID and a launch UUID")
    if command.startswith("PING BVCONTROLS1 "):
        _, _, request, hwnd, pid = command.split(" ")
        if str(uuid.UUID(request)) != request or (hwnd, pid) != ("123", "456"):
            raise ValueError("Expected the listed foreground target and a canonical UUID")
        name = base64.b64encode("칠 🙂".encode()).decode()
        return command, (f"BVCONTROLS1 {request} 123 456 20 10 800 600 2\n"
                         f"| BUTTON 20 10 60 40 {name} bnVtN0J1dHRvbg==\n| BUTTON 760 570 60 40 - -")
    if command.startswith("INPUTCAPS "):
        return command, ""  # Older Guest Tools: one text receipt per scalar.
    verb, request, payload = command.split()
    value = base64.b64decode(payload).decode()
    if verb == "TEXTINPUT":
        count = len(value.encode("utf-16-le"))
    elif verb == "KEYINPUT":
        count = (1 + value.count("+")) * (1 if value.startswith(("down:", "up:")) else 2)
    elif verb == "POINTERINPUT":
        action, _, rest = value.partition(":")
        if action in ("move", "click", "doubleclick", "rightclick", "middleclick") and "/" in rest:
            rest = rest.partition("@")[0]  # Window identity and bounds aren't modifiers.
        payload, _, modifiers = rest.partition(":")
        count = 2 if action in ("click", "rightclick", "middleclick", "scroll") else 1
        if action == "doubleclick":
            count = 4
        if action == "scrollunits":
            count += sum(axis != "0" for axis in payload.partition("@")[0].split(","))
        count += 2 * len(modifiers)
    else:
        raise ValueError(f"Unsupported fixture verb: {verb}")
    return f"{verb} {request}", f"BVINPUT_INSERTED {request} {count}"


class Fixture:
    vm = VM

    def __init__(self, root):
        self.bridgevm = root / "bridgevm"
        self.library = root / "library"
        self.commands = []
        self.window = "123 456 -4 50 800 600"
        self.window_flags = "fg=1"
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
            (logs / "run.log").write_text("BVAGENT SERVICE start\n")
            header = struct.pack("<6IQ32x", 0x42564642, 1, 2, 1, 8, 0x34325258, 2)
            (logs / "display.fb").write_bytes(header + bytes.fromhex("0000ff00 ff000000"))

    @property
    def calls(self):
        return [json.loads(line) for line in (self.bridgevm.parent / "calls").read_text().splitlines()]

    def serve(self, stop):
        with ExitStack() as files:
            channels = []
            for name in IDS:
                bundle = self.library / name
                ctl = files.enter_context((bundle / "metadata/hvf.ctl").open())
                log = files.enter_context((bundle / "logs/hvf/run.log").open("a"))
                channels.append((ctl, log))
            while not stop.wait(0.01):
                for ctl, log in channels:
                    for line in ctl:
                        command = line.rstrip("\n")
                        self.commands.append(command)
                        if command.startswith("WINLIST "):
                            title = base64.b64encode("문서 🙂".encode()).decode()
                            print(f"BVAGENT {command} WIN {self.window} {title} {self.window_flags}", file=log)
                            print(f"BVAGENT {command} WINEND", file=log, flush=True)
                            continue
                        if command.startswith("WINRESTORE focus:"):
                            if self.focus_outcome == "ok":
                                self.window_flags = "fg=1"
                            if self.focus_outcome == "restart":
                                print("BVAGENT re-READY guest", file=log)
                            status = "ERR" if self.focus_outcome == "refused" else "OK"
                            print(f"BVAGENT {command} -> {status} WINRESTORE", file=log, flush=True)
                            continue
                        label, output = reply(command)
                        print(f"BVAGENT CMD {label} exit=0\n| {output}\nBVAGENT END {label}", file=log, flush=True)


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
