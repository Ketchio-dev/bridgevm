#!/usr/bin/env python3
"""Control a BridgeVM VM from the terminal: start it, look at it, act, copy files, stop it."""
from __future__ import annotations

import argparse
import base64
from collections import deque
import errno
import fcntl
import hashlib
import html
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from unicodedata import normalize
import uuid

from vmctl_frame import CropError, NoChange, capture, dimensions


class ControlError(Exception):
    """A sentence for the user. With --json never include raw input, paths or subprocess output."""


class StatusBusy(ControlError):
    """The app was too busy to answer a read-only query."""


# Passed through as they are: the native CLI has its own options, checks and exit codes.
NATIVE_COMMANDS = ("list", "inspect", "settings", "backup-verify", "data-disk-list", "data-disk-export", "snapshot-list", "readiness", "status", "install-status",
                   "start", "restart", "pause", "resume", "suspend", "stop", "set", "install", "install-cancel",
                   "snapshot-verify", "snapshot-create", "snapshot-live", "snapshot-restore", "snapshot-rename", "snapshot-export", "windows-editions", "create-windows", "create-linux", "import-windows", "import-linux")
OPERATION_ERRORS = (ControlError, OSError, ValueError, LookupError)
RUN_CHANGED = "BridgeVM or the VM may have started again. Check the VM’s status and take a new screenshot first."
# The guest may still act on these after an error, so none is ever repeated.
UNCERTAIN = {
    "launch-app": "Could not confirm the launch request. Check Windows before retrying.",
    "focus-window": "Focus not confirmed. Check Windows and Guest Tools. The request may still take effect; it was not repeated.",
    "press-control": "The press was sent once, but the app hasn't confirmed it. It may have opened a dialog: check the windows. "
                     "It was not repeated.",
    "pointer": "Windows may still hold the left button down. Check Windows before sending anything else; a click there "
               "releases it. The drag was not replayed.",
    "set-field": "The text was sent once, but the app hasn't confirmed it. Check the field. It was not repeated.",
    "put-file": "Copy not confirmed. The file may still arrive; check the desktop in the VM before copying it again.",
}


REQUESTS = ("launch-app", "focus-window", "press-control", "set-field")  # Their results say whether one was sent.


def native(options, command, *operands):
    # Forward even an empty library for rejection, never select the default.
    library = [] if options.library is None else ["--library", options.library]
    return [options.bridgevm, "app", *library, command, *operands]


def query(options, command, timeout):
    args = native(options, command, options.vm)
    try:
        result = subprocess.run([*args, "--json"], capture_output=True, text=True, timeout=timeout)
        if not result.returncode:
            return json.loads(result.stdout)
        # The native start and stop waiters ask again after these two as well.
        if re.search(r'"unavailableReason"\s*:\s*"(timedOut|transportFailure)"', result.stdout):
            raise StatusBusy(f"BridgeVM {command} failed. The app didn’t answer. Check the VM in BridgeVM.")
        message = f"BridgeVM {command} failed. Check the VM ID and that BridgeVM is open."
        if options.json:
            raise ControlError(message)
        # A failed --json query puts its sentence on stderr, or only JSON on stdout (status: the
        # whole report); the plain command says what happened in words.
        if not result.stderr.strip():
            result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
            if not result.returncode:  # A later "Running" report doesn't explain the failure.
                raise ControlError(message)
        raise ControlError(result.stderr.strip() or result.stdout.strip() or message)
    except subprocess.TimeoutExpired:
        raise StatusBusy("Timed out waiting for BridgeVM. Check the VM in the app before trying again.") from None


def owned_session(options, timeout):
    """The run of this VM that BridgeVM owns: its session, and an identity that changes with each run."""
    status = query(options, "status", timeout)
    if any(s.get("pendingStart") for s in status["sessions"]):
        raise ControlError("The VM is preparing to start. Check its status in BridgeVM and wait for startup to finish.")
    session = next((s for s in status["sessions"]
                    if s["ownership"] == "owned" and s.get("configurationMatch") == "same"), None)
    if session is None:
        raise ControlError(f"{options.vm} isn't running in BridgeVM, or runs with settings changed since "
                           "it started. Start it, or shut it down and start it again.")
    process = session["ownedProcess"]
    # An exited runner may still be marked owned during teardown.
    if (session.get("lastOwnedExit") or {}).get("process") == process:
        raise ControlError("The VM is no longer booting or running. Check its status in BridgeVM.")
    if session.get("driveDisconnected"):
        raise ControlError("The VM’s drive was disconnected. Check the VM in BridgeVM.")
    return (status["appInstanceID"], process["token"], process["processID"]), session


LINUX_ASLEEP = "Linux is asleep. Press a key or click to wake it, then check its status before continuing."


def guest_ready(session, *, wake=False):
    if session.get("suspending"):
        raise ControlError("The VM is being suspended. Wait for it to stop, then use Start to continue it.")
    if session.get("paused"):
        raise ControlError("The VM is paused. If you already requested Resume, wait for status to show it’s running. Otherwise, resume it first.")
    state, started = session.get("connectionState"), session.get("guestServiceStarted")
    # An app can block a shutdown until someone answers it. Older apps only report the connection.
    if state == "stopping":
        if started is not True:
            raise ControlError("The VM is shutting down and the guest isn't taking commands. Check its status in BridgeVM.")
        return True
    if session.get("guestAsleep") is True and state in ("booting", "connected"):
        if not wake:
            raise ControlError(LINUX_ASLEEP)
        return True
    return state == "connected" and started is not False


NO_LINUX_AGENT = ("If this repeats, install the qemu-guest-agent package in Linux and restart Linux. "
                  "A VM suspended by an older BridgeVM gets the agent's port at its next restart.")


def linux_agent_ready(session):
    guest_ready(session)  # Explain pause, suspend or guest sleep before suggesting an agent install.
    return session.get("guestServiceStarted") is True


def saved_record(options, timeout):
    record, = query(options, "inspect", timeout)["records"]
    return record


def wait_guest(options):
    deadline = time.monotonic() + options.timeout
    linux = saved_record(options, options.timeout).get("guestOS") == "linux"
    identity, restarted, busy = None, options.after_boot is None, None
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            current, session = owned_session(options, remaining)
        except StatusBusy as error:
            busy = error
            time.sleep(min(0.5, remaining))
            continue
        identity = identity or current
        if current != identity:
            raise ControlError(RUN_CHANGED)
        if session.get("connectionState") not in ("booting", "connected") and not guest_ready(session):
            raise ControlError("The VM is no longer booting or running. Check its status in BridgeVM.")
        # The old boot's service stays ready until the guest resets, in the same run.
        boot = session.get("guestBoot")
        restarted = restarted or boot is not None and boot > options.after_boot
        ready = linux_agent_ready(session) if linux else guest_ready(session)
        if ready and restarted:
            if linux:
                return report(options, 0, output="BridgeVM last reported qemu-guest-agent ready in Linux.")
            if "guestServiceStarted" not in session:
                raise ControlError("This app doesn't report Guest Tools service startup. Update BridgeVM to use wait-guest.")
            return report(options, 0, output="Guest Tools command service started.")
        time.sleep(min(0.5, remaining))
    if busy and identity is None:  # No status ever arrived, so nothing is known about the guest.
        raise busy
    if not restarted:
        raise ControlError("The restart isn't confirmed yet. Check the VM for prompts or apps blocking it. It is safe to wait again.")
    if linux:
        raise ControlError("qemu-guest-agent hasn't answered yet. Linux may still be starting: it is safe to wait again. " + NO_LINUX_AGENT)
    raise ControlError("Guest Tools hasn't started yet. Windows may still be starting: it is safe to wait again. "
                       "If this repeats, check Windows in BridgeVM.")


# Match HvfWindowInventoryRequest and HvfGuestResetRecord, including a reboot in the same process.
_RESET = re.compile(rb"PSCI SYSTEM_RESET: reboot [0-9]+/[0-9]+|"
                    rb"stop: PSCI 0x84000009 (?:exiting for process recreation \(exit 42\)|max reboot count [0-9]+ reached)")


def guest_restarted(line: bytes) -> bool:
    """Check one run.log line with its CR/LF terminator removed."""
    return (line in (b"BVAGENT READY", b"BVAGENT re-READY")
            or line.startswith((b"BVAGENT READY ", b"BVAGENT re-READY ", b"BVAGENT SERVICE start"))
            or _RESET.fullmatch(line) is not None)


class Guest:
    """One VM run, one deadline and one place in its log for a whole vmctl command."""
    sent = False  # Whether anything has been written.
    acted = False  # Whether an action that is reported as uncertain has been written.
    asleep = False  # Saw Linux sleep before dispatch or while waiting for a device receipt.
    scroll_size = None  # Check DISPLAYMODE receipts only before a screenshot-based Windows scroll.
    display_mode = None

    def __init__(self, options):
        self.options = options
        self.deadline = time.monotonic() + options.timeout
        self.identity = None
        record = saved_record(options, self.remaining())
        if record["backendKind"] != "hvf-engine":
            raise ControlError("This VM doesn't use BridgeVM's own engine. Choose another ID from list.")
        self.linux = record.get("guestOS") == "linux"
        if self.linux and options.command not in LINUX_COMMANDS:
            raise ControlError(f"{options.command} is only for Windows: it needs Guest Tools. In Linux take a screenshot, "
                               "then use the pointer, text or a key, or run a script with exec.")
        self.bundle = Path(record["bundlePath"])
        self.evidence = self.bundle / "logs/hvf"
        self.check()
        self.log = regular(self.evidence / "run.log", os.O_RDONLY)
        # Start at the last whole line: a restart record can straddle this point.
        end = self.log.seek(0, os.SEEK_END)
        tail = self.log.seek(max(0, end - 4096))
        self.seek(tail + self.log.read(end - tail).rfind(b"\n") + 1)
        self.start = self.log.tell()

    def seek(self, offset):
        self.log.seek(offset)
        self.lines, self.partial = deque(), b""

    def remaining(self):
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise ControlError("Timed out waiting for the guest. A command already sent may still run; it was not "
                               "retried. Check the VM before trying again.")
        return left

    def check(self):
        """The session, if this is still the same run. Allows a late check after the deadline."""
        try:
            identity, session = owned_session(self.options, max(5, self.deadline - time.monotonic()))
        except StatusBusy:
            # Only repeat a read bound to a known run. Never repeat the guest action.
            if self.identity is None or self.deadline <= time.monotonic():
                raise
            identity, session = owned_session(self.options, self.remaining())
        # Advanced Controls can change the live files without changing the saved registration.
        if session.get("standardAutomationPaths") is False:
            raise ControlError("This run uses custom paths. Use the VM window or start with the saved paths for automation.")
        self.identity = self.identity or identity
        if identity != self.identity:
            raise ControlError(RUN_CHANGED)
        return session

    def reference(self, offset):
        # Bind a capture to this VM process and place in its log without disclosing ownership tokens.
        return f"{offset:x}." + hashlib.sha256(json.dumps([self.options.vm, *self.identity, offset]).encode()).hexdigest()

    def resume(self, reference):
        """Read the log from a capture on, so a guest restart since then ends this command."""
        offset = re.match(r"[0-9a-f]{1,16}(?=[.])", reference)
        if not offset or self.reference(int(offset[0], 16)) != reference:
            raise ControlError(RUN_CHANGED)
        self.seek(int(offset[0], 16))

    def poll(self):
        """The next whole log line, or None once caught up. A guest restart ends the command."""
        while not self.lines:
            chunk = self.log.read(1 << 20)
            if not chunk:
                return None
            *lines, self.partial = (self.partial + chunk).split(b"\n")
            self.lines.extend(lines)
        line = self.lines.popleft()
        if self.linux and line.startswith(b"BVSLEEP "):
            if line.rstrip(b"\r") == b"BVSLEEP asleep":
                self.asleep = True
            elif (line.rstrip(b"\r") == b"BVSLEEP awake" and not self.sent
                  and self.options.command == "pointer" and self.options.on):
                raise ControlError("Linux woke up. Take a new screenshot before using the pointer.")
        if self.scroll_size is not None:
            self.check_scroll_display(line.rstrip(b"\r"))
        if guest_restarted(line.rstrip(b"\r")):
            if self.sent:
                raise ControlError("The guest or its agent restarted. The command may have run; it was not repeated. "
                                   "Check the result in the VM before trying again.")
            raise ControlError("The guest or its agent restarted. Check the VM and take a new screenshot before trying again.")
        return line

    def check_scroll_display(self, line):
        # Windows can confirm a new size before display.fb publishes its first frame.
        # Only trust a matching DISPLAYMODE reply, not text printed by another command.
        if line.startswith(b"BVAGENT CMD "):
            mode = re.fullmatch(rb"BVAGENT CMD DISPLAYMODE (\d+) (\d+) exit=0", line)
            self.display_mode = mode.groups() if mode else None
            self.display_confirmed = False
        elif self.display_mode and line.startswith(b"BVAGENT END "):
            expected = b"BVAGENT END DISPLAYMODE " + b" ".join(self.display_mode)
            self.display_mode = None
            if self.display_confirmed and line == expected:
                raise ControlError("The screen size changed. Take a new screenshot.")
        elif self.display_mode and line.startswith((b"| BVDISPLAY ", b"BVDISPLAY ")):
            size = b"x".join(self.display_mode)
            self.display_confirmed = size != self.scroll_size and re.fullmatch(
                rb"BVDISPLAY target=" + size + rb" (?:.* )?after=" + size + rb" (?:.* )?result=0", line.removeprefix(b"| "))

    def catch_up(self):
        while self.poll() is not None:
            pass

    def next_line(self):
        while (line := self.poll()) is None:
            self.remaining()
            try:
                os.kill(self.identity[2], 0)
            except ProcessLookupError:
                raise ControlError("The VM stopped. Check its status in BridgeVM.") from None
            time.sleep(0.05)
        return line

    def send(self, command, *, control=None, action=False, wake=False):
        """Write one command, once. Never call this again for the same action."""
        session = self.check()
        if not guest_ready(session, wake=wake) and not (self.linux and session.get("connectionState") == "booting"):
            if self.sent:
                raise ControlError("The guest stopped taking commands. Check the result in the VM before taking another action.")
            raise ControlError("The guest isn't ready. Nothing was sent. Use wait-guest first.")
        with regular(control or self.bundle / "metadata/hvf.ctl", os.O_WRONLY | os.O_APPEND) as ctl:
            if control:
                # The app seeks before writing, and the VMM can truncate the file under this lock.
                try:
                    fcntl.flock(ctl, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise ControlError("The VM input channel is busy. Nothing was sent; try again.") from None
            self.catch_up()
            if self.asleep and not wake:
                raise ControlError(LINUX_ASLEEP)
            if self.scroll_size and command.startswith("POINTERINPUT "):
                self.scroll_size = None  # A resize after dispatch cannot tell us whether the scroll ran.
            self.remaining()
            self.acted |= action
            self.asleep |= wake and session.get("guestAsleep") is True
            self.sent = True
            data = (command + "\n").encode()
            if ctl.write(data) != len(data):
                raise ControlError("The command was only partly written and may not run. Check the Mac's free space, then the VM.")

    def cancel(self, command):
        """Best effort, after an error or the deadline."""
        try:
            with regular(self.bundle / "metadata/hvf.ctl", os.O_WRONLY | os.O_APPEND) as ctl:
                ctl.write((command + "\n").encode())
        except (ControlError, OSError):
            pass

    def run(self, command, *, label=None, refusal=None, **how):
        """The exit code and output of one command. label: how the relay names it; it redacts input payloads."""
        label = label or command
        self.send(command, **how)
        header, end = f"BVAGENT CMD {label} exit=".encode(), f"BVAGENT END {label}".encode()
        while not (line := self.next_line()).startswith(header):
            if refusal and line.rstrip(b"\r") == refusal[0].encode():
                self.acted = False
                raise ControlError(refusal[1])
            if self.linux and line.startswith(f"BVQGA failed {label[6:]}: ".encode()):
                reason = line.decode("utf-8", "replace").partition(": ")[2].strip()
                if reason == "not finished at the time limit":
                    raise ControlError("The time is up, but the script may still be running in Linux. Check what it did before running it again.")
                raise ControlError(f"Linux: {reason}. It was not retried.")
        code, output, size = int(line[len(header):]), [], 0
        while (line := self.next_line()).rstrip(b"\r") != end:
            size += len(line)
            if size > 8 * 1024 * 1024:
                raise ControlError("Guest reply exceeded 8 MiB; command was not retried.")
            # The probe prints each guest line after `| ` (guest_text.rs guest_lines); an older one bare.
            line = line.decode("utf-8", "replace")
            output.append(line[2:] if line.startswith("| ") else line)
        return code, "\n".join(output)


def regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(fd)
        raise ControlError("A file BridgeVM made for this VM was replaced, so it wasn't used. Shut the VM down and start it again.")
    return os.fdopen(fd, "rb" if flags == os.O_RDONLY else "ab", buffering=0)


def b64(text):
    return base64.b64encode(text.encode()).decode()


def plain_output(output):
    """PowerShell writes progress and errors as CLIXML to a redirected stderr. Keep the messages, drop the rest."""
    if "#< CLIXML" not in output:
        return output

    def messages(block):
        text = html.unescape("".join(re.findall(r'<S S="\w+">(.*?)</S>', block[0], re.S)))
        text = re.sub("_x([0-9A-F]{4})_", lambda match: chr(int(match[1], 16)), text)
        return text.encode("utf-16", "surrogatepass").decode("utf-16", "replace")

    output = re.sub(r"^#< CLIXML\r?\n", "", output, flags=re.M)
    return re.sub(r'<Objs Version="[0-9.]+" xmlns="http://schemas\.microsoft\.com/powershell/2004/04">.*?</Objs>',
                  messages, output, flags=re.S)


def exec_script(guest, options):
    # Universal newline translation would also change multiline literals.
    script = (options.file.read_bytes() if options.file else sys.stdin.buffer.read()).decode("utf-8-sig")
    if guest.linux and not options.file:  # /bin/sh can't run lines that end in CR.
        script = script.replace("\r\n", "\n").replace("\r", "\n")
    if not script.strip():
        raise ControlError("Supply a script on stdin or with --file.")
    if guest.linux:
        return linux_exec(guest, options, script)
    # A unique comment correlates the reply without running code before the user's script.
    payload = f"# vmctl {uuid.uuid4()}\n{script}".encode("utf-16-le")
    command = "powershell.exe -NoProfile -NonInteractive -EncodedCommand " + base64.b64encode(payload).decode()
    if len(command) > 8157:  # cmd.exe /c wrapper leaves this much of Windows' 8191-character limit
        raise ControlError("The script is too long for Windows' cmd.exe limit (about 2,990 characters). Split it, or copy it with put-file and run it from there.")
    code, output = guest.run(command)
    # The relay reports signed Windows codes, but also uses -1 for output protocol errors.
    fields = {"guestExitCode": code} if code < -1 or code > 255 else {}
    return report(options, code, output=plain_output(output), **fields)


UNSUPPORTED_APPS = "This version of Guest Tools does not support Windows app requests. Update Guest Tools."


def start_apps(guest):
    code, output = guest.run(f"STARTAPPS {uuid.uuid4()}")
    if code:
        return code, UNSUPPORTED_APPS if code == 255 else "Windows could not list Start menu apps. Check Guest Tools."
    apps = []
    for row in output.splitlines():
        try:
            name, app_id = (base64.b64decode(field, validate=True).decode("utf-8") for field in row.split("|"))
        except ValueError:
            continue
        name = "".join(c for c in name if c.isprintable()).strip()
        if name and app_id.isprintable():  # These can reach a terminal.
            apps.append({"id": app_id, "name": name})
    return 0, apps


def list_apps(guest, options):
    code, apps = start_apps(guest)
    if code:
        return report(options, code, error=apps)
    summary = f"Windows Start menu apps: {len(apps)}"
    if not options.json:
        summary += "".join(f"\n{app['id']}\t{app['name']}" for app in apps)
    return report(options, 0, output=summary, apps=apps)


def search_key(text):
    """Compare Mac and Windows spellings without rewriting guest labels or IDs."""
    return normalize("NFC", text).casefold()


def launch_app(guest, options):
    code, apps = start_apps(guest)
    if code:
        return report(options, code, error=apps)
    wanted = search_key(options.app)
    found = [a for a in apps if a["id"] == options.app] or [a for a in apps if search_key(a["name"]) == wanted]
    if len(found) != 1:
        near = found or [a for a in apps if any(word in search_key(a["name"]) for word in wanted.split())]
        return report(options, 1, apps=near or apps, error="No single Start menu app has that name. Choose one from apps.")
    # The relay keeps the UUID in the receipt but strips it on the wire. Never retry untagged.
    code, output = guest.run(f"STARTAPP {b64(found[0]['id'])} {uuid.uuid4()}", action=True)
    if code == 0 and output.strip() == "BVSTARTAPP ok":
        return report(options, 0, output="Windows app launch requested.", requested=True)
    if code == 255:
        return report(options, code, error=UNSUPPORTED_APPS)
    if output.strip() in ("BVSTARTAPP refused", "BVSTARTAPP failed"):
        return report(options, code, error="Windows did not accept the launch request. Check the Start menu.")
    return report(options, code or 1, error=UNCERTAIN["launch-app"], requested=None)


def _row(payload):
    _, hwnd, pid, x, y, width, height, title, *tokens = payload.split()
    tokens = dict(token.partition("=")[::2] for token in tokens)
    # HWND stays a string: JSON numbers can lose 64-bit precision.
    return dict(hwnd=hwnd, pid=int(pid), x=int(x), y=int(y), width=int(width), height=int(height),
                title=base64.b64decode(title).decode("utf-8", "replace"),
                foreground=tokens.get("fg") == "1", minimized=tokens.get("min") == "1",
                popup=tokens.get("pop") == "1", taskbar=tokens.get("bar") == "1", owner=tokens.get("own"))


def windows(guest):
    return window_inventory(guest)[0]


def window_inventory(guest):
    """Front-to-back windows and the second display’s desktop bounds, if Guest Tools knows them."""
    second = None
    command = f"WINLIST {uuid.uuid4()}"
    guest.send(command)
    prefix, rows = f"BVAGENT {command} ", []
    while True:
        line = guest.next_line().decode("utf-8", "replace").rstrip("\r")
        if line == f"BVAGENT CMD {command} exit=255":
            raise ControlError("Guest Tools does not support WINLIST. Update Guest Tools.")
        if line == prefix + "WINEND":
            return rows, second
        if line.startswith(prefix + "-> ERR"):
            raise ControlError("Guest Tools could not enumerate windows. Check the Windows session.")
        if line.startswith(prefix + "WIN "):
            if len(rows) == 4096:
                raise ControlError("Too many windows in WINLIST. Check Guest Tools.")
            if not rows:
                place = re.search(r" d2=(-?[0-9]{1,10},-?[0-9]{1,10},[0-9]{1,5},[0-9]{1,5})(?: |$)", line)
                if place:
                    second = tuple(map(int, place[1].split(",")))
            rows.append(_row(line[len(prefix):]))


def window_bounds(guest, target, *, second=False):
    """Observe a foreground app window, not a guarantee that nothing covers it."""
    rows, place = window_inventory(guest)
    front = [w for w in rows if w["foreground"]]
    if len(front) == 1:
        w = front[0]
        if f"{w['hwnd']}:{w['pid']}" == target and not (w["minimized"] or w["popup"] or w["taskbar"]):
            if second:
                if not place:
                    raise ControlError("Windows hasn’t reported the second display’s position. Take a full screenshot with --display 2.")
                left, top, width, height = place
                x, y = w["x"] - left, w["y"] - top
                if 0 <= x < x + w["width"] <= width and 0 <= y < y + w["height"] <= height:
                    return (x, y, w["width"], w["height"]), place
            elif w["x"] >= 0 and w["y"] >= 0:
                return (w["x"], w["y"], w["width"], w["height"]), None
    raise ControlError("This window isn't the one in front, or part of it is off screen. Bring it to the front, or take a full screenshot.")


def window_target(target):
    if not re.fullmatch(r"[0-9]+:[0-9]+", target, re.ASCII):  # Guest Tools checks that it's a listed window.
        raise ControlError("Use HWND:PID from windows.")
    return target


def parse_controls(rows):
    """Controls as the guest's reader lists them (bvagent-window-inventory.ps1). The app chose every label and value."""
    def text(field):
        return "" if field == "-" else base64.b64decode(field, validate=True).decode("utf-8", "replace")

    controls = []
    for row in rows:
        kind, enabled, x, y, width, height, name, automation_id, value = row.split(" ")
        control = dict(type=kind, name=text(name), enabled=enabled == "1",
                       x=int(x), y=int(y), width=int(width), height=int(height))
        if automation_id != "-":
            control["automationId"] = text(automation_id)
        if value == "password":
            control["password"] = True
        elif value.startswith("+"):
            control["value"] = text(value[1:])
        controls.append(control)
    return controls


def window_lines(rows):
    lines = [f"Windows guest windows: {len(rows)}"]
    for row in rows:
        state = next((flag for flag in ("taskbar", "popup", "minimized", "foreground") if row[flag]), "background")
        lines.append(f"{row['hwnd']}:{row['pid']}\t{state}\t{row['width']}x{row['height']} at "
                     f"{row['x']},{row['y']}\t{row['title']!r}")
    return lines


def screen_state(guest, rows=None, title=None):
    """The windows, and the controls of controlsWindow: the front one, or the one with this title. The action before it stands even if this fails."""
    state = {}
    try:
        if rows is None:
            time.sleep(0.3)  # Many apps open a dialog just after they answer.
            rows = windows(guest)
        state["windows"] = rows
        shown = [row for row in rows if not row["taskbar"] and not row["minimized"]]
        # Windows can open an app behind the others, or leave nothing active: then the topmost window counts.
        if title:
            front = [row for row in shown if search_key(title) in search_key(row["title"])]
            if not front:
                raise ControlError("Only minimized windows matched. Restore one and list the windows again to read its controls.")
        else:
            front = [row for row in shown if row["foreground"]] or [row for row in shown if row["title"]]
            if not front:
                raise ControlError("No app window is open, so no controls were read.")
        # An app can put an invisible helper window in front of its real one.
        real = [row for row in shown if row["pid"] == front[0]["pid"] and not row["popup"]] if front[0]["popup"] else []
        for row in front[:1] + real[:1]:
            state["controlsWindow"] = f"{row['hwnd']}:{row['pid']}"
            state["controls"], state["complete"] = read_controls(guest, state["controlsWindow"])
            if state["controls"]:
                break
        else:
            state["stateError"] = NO_CONTROLS if state["complete"] else CONTROL_ERRORS["timeout"]
    except OPERATION_ERRORS as error:
        state["stateError"] = str(error) if isinstance(error, ControlError) else "Could not read the windows and controls."
    return state


def state_lines(state):
    lines = window_lines(state["windows"]) if "windows" in state else []
    if "controls" in state:
        lines += control_lines(state["controls"], state["complete"], state["controlsWindow"])
    return lines + ([state["stateError"]] if "stateError" in state else [])


def list_windows(guest, options):
    title, closed = options.wait_title, options.wait_closed and window_target(options.wait_closed)
    while True:
        rows = windows(guest)
        if title is not None:
            seen = any(search_key(title) in search_key(row["title"]) for row in rows if not row["taskbar"])
        else:
            seen = closed is None or all(f"{row['hwnd']}:{row['pid']}" != closed for row in rows)
        if seen:
            break
        if guest.deadline - time.monotonic() < 1:
            return report(options, 1, windows=rows, error=(
                "The window is still open. Check for a dialog that needs an answer." if title is None else
                "No window with that title appeared. Check the listed windows for a dialog or a different title."))
        time.sleep(0.5)
    if options.target:
        try:
            found, complete = read_controls(guest, options.target)
        except ControlError as error:
            return report(options, 1, error=str(error), windows=rows)
        state = dict(windows=rows, controlsWindow=options.target, controls=found, complete=complete)
        if not found:
            state["stateError"] = NO_CONTROLS if complete else CONTROL_ERRORS["timeout"]
    else:
        state = screen_state(guest, rows, title)
    lines = state_lines(state)
    return report(options, 0, output=lines[0] if options.json else "\n".join(lines), **state)


def focus(guest, options):
    """Request at most one focus change."""
    target, sent = window_target(options.target), False

    def in_front():
        front = [w for w in windows(guest) if w["foreground"]]
        return len(front) == 1 and f"{front[0]['hwnd']}:{front[0]['pid']}" == target and not front[0]["minimized"]

    if not in_front():
        # Old agents reject the nonnumeric WINRESTORE argument. Never downgrade to a bare handle.
        command = f"WINRESTORE focus:{target}:{uuid.uuid4()}"
        guest.send(command, action=True)
        while (line := guest.next_line().decode("utf-8", "replace").rstrip("\r")) != f"BVAGENT {command} -> OK WINRESTORE":
            if line.startswith((f"BVAGENT {command} -> ERR", f"BVAGENT CMD {command} exit=")):
                return report(options, 1, error="Windows kept another window in front. Click this one in a full screenshot, or answer its dialog first.")
        sent = True
        # SW_RESTORE is asynchronous. Only repeat the read, never the focus request.
        guest.deadline = min(guest.deadline, time.monotonic() + 3)
        while not in_front():
            time.sleep(0.1)
    return report(options, 0, output="The window is in front.", requested=sent, foreground=True)


CONTROL_ERRORS = {
    "missing": "No visible control has that type and name. List them again with windows.",
    "ambiguous": "More than one control has that type and name. Add its id if it has one, or use a screenshot and a click.",
    "changed": "The control changed while it was being found. List them again with windows.",
    "disabled": "The control is disabled.",
    "password": "This is a password field. The user must fill it in.",
    "unsettable": "This control's text can't be set by name. Click it, then type.",
    "modal": "This window is waiting for a dialog it opened. Answer the dialog first: list the windows.",
    "unpressable": "The control can't be pressed by name. Use a screenshot and a click.",
    "too-many": "The window has too many controls to be sure this is the right one. Use a screenshot and a click.",
    "window": "The window is closed, minimized or belongs to another process. List the windows again.",
    "desktop": "Windows is locked or shows an administrator prompt. It needs the user.",
    "elevated": "Windows runs its desktop as administrator, so controls can't be read. Use screenshots.",
    "timeout": "Windows or the app was too slow to answer. Wait a few seconds and try again, or use a screenshot.",
}


# Windows reports none, and no error, for a program run as administrator, such as most installers.
NO_CONTROLS = "This window runs as administrator or doesn't describe its controls. Use a screenshot and a click."


def query_controls(guest, request, **how):
    # An older relay answers PING itself rather than treating a new verb as a shell command.
    command = f"PING BVCONTROLS2 {uuid.uuid4()} {request}"
    update = "Update BridgeVM and Guest Tools to use controls."
    # The relay leaves the text for a field out of its log.
    label = command.rpartition(" ")[0] if request.startswith("set ") else command
    code, output = guest.run(command, label=label, refusal=(f"BVAGENT {command} -> PONG", update), **how)
    if code == 255:
        guest.acted = False
        raise ControlError(update)
    lines = output.splitlines()
    reason = lines[-1][4:] if lines and lines[-1].startswith("ERR ") else None
    if reason is None and code == 0 and lines:
        return lines
    if reason is not None and not any(line.startswith("SENT ") for line in lines):
        guest.acted = False
    raise ControlError(CONTROL_ERRORS.get(reason, "Windows could not read or change this window's controls. Update Guest Tools, or use a screenshot."))


def read_controls(guest, target):
    *rows, last = query_controls(guest, "list " + window_target(target).replace(":", " "))
    try:
        return parse_controls(rows if last.startswith("END ") else [*rows, last]), last == "END complete"
    except ValueError:
        raise ControlError("Invalid control list. Check the window and update Guest Tools.") from None


def control_lines(found, complete, window):
    lines = [f"Controls of {window}: {len(found)}" + ("" if complete else " (partial: the app was slow or has more)")]
    for c in found:
        shown = "password" if c.get("password") else repr(c["value"]) if "value" in c else ""
        lines.append(f"{c['type']}\t{c['name']!r}\t{c.get('automationId', '')!r}\t{'' if c['enabled'] else 'disabled'}\t"
                     f"{c['width']}x{c['height']} at {c['x']},{c['y']}\t{shown}")
    return lines


def act_on_control(guest, options, verb, done, *more, **how):
    """One press or text change by exact name, sent at most once."""
    if not (options.name or options.id):
        raise ControlError("Give the control's name or its automationId.")
    if not re.fullmatch("[a-z]{1,16}", options.type) or max(len(options.name), len(options.id or "")) > 256:
        raise ControlError("Use type, name and automationId as windows --json shows them.")
    lines = query_controls(guest, " ".join([
        verb, window_target(options.target).replace(":", " "), options.type,
        *(b64(text) or "-" for text in (options.name, options.id or "", *more))]), action=True, **how)
    state = {} if options.no_state else screen_state(guest)
    if state.get("stateError") in (NO_CONTROLS, CONTROL_ERRORS["timeout"]):
        # The usual advice to click or try again is only for a standalone read.
        state["stateError"] = ("Couldn’t read the controls. Check the result in Windows or take a screenshot. "
                               "Don’t repeat the action.")
    if lines[-1] not in ("DONE", "POSTED"):
        return report(options, 1, error=UNCERTAIN[options.command], requested=None, **state)
    confirmed = lines[-1] == "DONE"
    if not confirmed:  # In the button's message queue, like the user's own click. Nobody says when it's handled.
        done = "Click sent once. Windows doesn't report what the app did with it: check the result."
    output = done if options.json else "\n".join([done, *state_lines(state)])
    return report(options, 0, output=output, requested=True, confirmed=confirmed, **state)


def press_control(guest, options):
    return act_on_control(guest, options, "press", "Pressed once. Check the app for the result.")


def set_field(guest, options):
    text = sys.stdin.buffer.read().decode("utf-8") if options.stdin else options.value
    if len(text.encode("utf-16-le")) > 8192:
        raise ControlError("Text for a field is limited to 4,096 UTF-16 units. Use text for more.")
    return act_on_control(guest, options, "set", "Text set once. Check the app for the result.", text)


def transfer(guest, kind, request, command):
    """Hand one file to the relay's own copy (file_drop.rs, file_out.rs). Its contents never reach the log."""
    guest.send(command, action=kind == "DROP")
    while True:
        words = guest.next_line().decode("utf-8", "replace").split()
        if words[:2] == ["BVAGENT", kind] and words[3:4] == [request] and words[2] in ("done", "failed", "none"):
            return words[2], words[4:]


def put_file(guest, options):
    name = normalize("NFC", options.name or options.file.name)
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        raise ControlError("Use a file name without a folder for --name.")
    if not options.file.is_file():
        raise ControlError("Choose an existing file on this Mac. Put a folder in a ZIP first.")
    if guest.linux:
        return linux_put(guest, options, name)
    # The app also opens this private folder. The caller's TMPDIR can be on a
    # removable drive the app can't read. Exiting also cancels a queued copy.
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="bridgevm-put-") as temp:
        folder = os.path.realpath(temp)
        shutil.copyfile(options.file, Path(folder) / name)
        request = str(uuid.uuid4())
        state, words = transfer(guest, "DROP", request, f"BVDROP {request} {b64(folder)} name")
    if state != "done":
        reason = " ".join(words)
        return report(options, 1, error=(
            UNCERTAIN["put-file"] if reason.startswith(("stalled", "agent-restarted")) else
            "The Mac couldn’t read the staged file. Check its permissions and try again."
            if reason.startswith(("staging-unreadable", "read-error")) else
            "Update Guest Tools to copy files." if reason.startswith("agent-too-old") else
            "Windows can't use this file name. Choose another name." if reason.startswith("guest-error bad-name") else
            "Windows did not save the file. Check its free space and that the desktop is signed in, then try again."))
    fields = dict(word.partition("=")[::2] for word in words)
    # An app older than this script doesn't say which name Windows used when the first was taken.
    final = base64.b64decode(fields["name"]).decode() if "name" in fields else None
    message = (f"Copied to the Windows desktop as {final!r}." if final else
               "Copied to the Windows desktop. The final name wasn’t reported. "
               "Check the desktop for a renamed copy; don’t send it again.")
    return report(options, 0, output=message,
                  file=dict(folder="Desktop", name=final, bytes=int(fields["bytes"])))


def windows_get(guest, options, folder):
    request = str(uuid.uuid4())
    try:
        state, words = transfer(guest, "DRAGOUT", request,
                                f"BVDRAGOUT {request} {b64(str(folder))} {b64(options.path)}")
    except BaseException:
        guest.cancel(f"BVDRAGOUT cancel {request}")
        raise
    if state != "done":
        reason = " ".join(words)
        raise ControlError(
            r"Windows has no file at that path, or Guest Tools needs an update. Use a full path such as "
            r"C:\Users\Public\Documents\result.txt, not a folder." if state == "none" else
            "Guest Tools restarted before the file reached your Mac. Try copying it again." if reason == "agent-restarted" else
            "The file is too large to copy this way. Use the shared folder." if reason.startswith("too-large") else
            "This Mac doesn't have enough free space for the file." if reason.startswith("low-space") else
            "The file changed while it was being copied. Wait until Windows has finished writing it, then try again."
            if reason.startswith("changed") else "The file could not be copied. Check Windows, then try again.")
    # file_out.rs separates items with LF. Unicode line separators belong to the name.
    return folder / (folder / "items").read_text(encoding="utf-8").partition("\n")[0][2:]


def publish_download(staged, output):
    """Expose a completed file only if the name is still free, on the same volume."""
    if sys.platform != "darwin":
        os.link(staged, output)  # The temporary directory removes the staging name.
        return
    # Mac destinations need not support hard links. Never fall back to a replacing rename.
    import ctypes
    move = ctypes.CDLL(None, use_errno=True).renamex_np
    move.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    move.restype = ctypes.c_int
    if move(os.fsencode(staged), os.fsencode(output), 0x4) != 0:  # RENAME_EXCL
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(output))


def copy_to_new_file(staged, output):
    """exFAT has neither exclusive rename nor hard links. Copy only through our own new descriptor."""
    import ctypes
    copy = ctypes.CDLL(None, use_errno=True).fcopyfile
    copy.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]
    copy.restype = ctypes.c_int
    with staged.open("rb") as source, output.open("xb") as target:
        try:
            if copy(source.fileno(), target.fileno(), None, 0xf) != 0:  # COPYFILE_ALL, including quarantine
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code))
            if not os.path.samestat(os.fstat(target.fileno()), output.lstat()):
                raise FileExistsError("Another file took this name during the copy.")
        except BaseException:
            if os.path.lexists(output) and os.path.samestat(os.fstat(target.fileno()), output.lstat()):
                output.unlink()
            raise


def save_download(staged, output):
    try:
        publish_download(staged, output)
        return
    except OSError as error:
        if error.errno == errno.ENOTSUP and sys.platform == "darwin":
            return copy_to_new_file(staged, output)
        if error.errno != errno.EXDEV:
            raise
    # On another volume, check exclusive rename before copying gigabytes.
    # Without it, copying here and again to the final name would need twice the space.
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".bridgevm-get-") as local:
        ready = Path(local) / "file"
        probe = Path(local) / "probe"
        probe.touch()
        try:
            publish_download(probe, ready)
        except OSError as error:
            if error.errno == errno.ENOTSUP and sys.platform == "darwin":
                return copy_to_new_file(staged, output)
            raise
        try:
            subprocess.run(["/bin/cp", "-p", staged, ready], check=True, capture_output=True)
        except subprocess.CalledProcessError:
            raise ControlError("Could not save the file. Check the destination’s free space and permissions.") from None
        publish_download(ready, output)


def get_file(guest, options):
    if os.path.lexists(options.output):
        raise FileExistsError(f"{options.output} already exists. Choose a new path.")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="bridgevm-get-") as temp:
        folder = Path(os.path.realpath(temp)) / "file"
        staged = (linux_get if guest.linux else windows_get)(guest, options, folder)
        info = staged.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise ControlError("Choose a single file, not a folder.")
        save_download(staged, options.output)
    return report(options, 0, output=str(options.output), file=dict(name=options.output.name, bytes=info.st_size))


SECOND_DISPLAY = "display2:"


def read_ref(text):
    """A screenshot's ref: its run, screen size, region, window and digest."""
    if text.startswith(SECOND_DISPLAY):
        raise ControlError("Second display screenshots are view only. Use the VM window for pointer input.")
    try:
        run, size, region, window, digest = text.split("/")
        width, height = map(int, size.split("x"))
        if not (0 < width <= 16384 and 0 < height <= 16384):
            raise ValueError
        crop = None
        if region != "full":
            left, top, w, h = map(int, region.split(","))
            if not (0 <= left < left + w <= width and 0 <= top < top + h <= height):
                raise ValueError
            crop = left, top, w, h
        if window != "-" and (crop is None or not re.fullmatch(r"[0-9]+:[0-9]+", window)):
            raise ValueError
        return run, (width, height), crop, window, digest
    except ValueError:
        raise ControlError("Use the ref of a screenshot of this VM.") from None


def screenshot(guest, options):
    waiting = options.after_change is not None
    crop = size = digest = None
    window = options.window or "-"
    if waiting and options.display is not None:
        raise ControlError("Use --after-change alone. Its ref already identifies the display.")
    second = options.after_change.startswith(SECOND_DISPLAY) if waiting else options.display == 2
    if second and guest.linux:
        raise ControlError("The second display is for Windows only. Take a screenshot without --display 2.")
    if waiting:
        run, size, crop, window, digest = read_ref(options.after_change.removeprefix(SECOND_DISPLAY))
        guest.resume(run)
    elif options.window is not None:
        window = window_target(options.window)
        if guest.linux:
            raise ControlError("Linux doesn't report its windows. Take a full screenshot or a crop.")
        crop, place = window_bounds(guest, window, second=second)
        if place:
            size = place[2:]
    elif options.crop is not None:
        if not re.fullmatch(r"[0-9]{1,5}(?:,[0-9]{1,5}){3}", options.crop):
            raise ControlError("Expected --crop X,Y,WIDTH,HEIGHT in pixels of the VM's screen.")
        crop = tuple(map(int, options.crop.split(",")))
    try:
        with regular(guest.evidence / ("display2.fb" if second else "display.fb"), os.O_RDONLY) as source:
            png, metadata = capture(source, guest.remaining() if waiting else min(guest.remaining(), 5), crop=crop,
                                    include_digest=True, after_digest=digest, expected_size=size)
    except NoChange:
        png = None
    except CropError:
        raise
    except (ValueError, FileNotFoundError):
        if second:
            raise ControlError("No picture on the second display yet. Check Settings > Display > Second display and wait for Windows to draw.") from None
        raise ControlError("The VM has no complete picture yet. Wait a few seconds, then try again.") from None
    if options.window and window_bounds(guest, window, second=second) != (crop, place):
        raise ControlError("The window moved or resized. Take the screenshot again.")
    guest.check()
    if waiting:
        guest.catch_up()
    if png is None:
        return report(options, 1, changed=False, error="Nothing changed there before the deadline.")
    size = metadata.get("sourceWidth", metadata["width"]), metadata.get("sourceHeight", metadata["height"])
    region = "full" if crop is None else ",".join(map(str, crop))
    metadata["ref"] = f"{guest.reference(guest.start)}/{size[0]}x{size[1]}/{region}/{window}/{metadata.pop('rgbDigest')}"
    if second:
        metadata["display"] = 2
        metadata["ref"] = SECOND_DISPLAY + metadata["ref"]
    # A partial PNG would block a retry. Publish only after the write and close succeed.
    with tempfile.TemporaryDirectory(dir=options.output.parent, prefix=".bridgevm-shot-") as temp:
        staged = Path(temp) / "frame.png"
        staged.write_bytes(png)
        save_download(staged, options.output)
    return report(options, 0, output=str(options.output), metadata=metadata, **({"changed": True} if waiting else {}))


def aim(value, size=None, crop=None, *, linux=False):
    """Convert image pixels to device coordinates, or check raw Linux coordinates when there's no ref."""
    match = re.fullmatch(r"(move|click|doubleclick|rightclick|middleclick|drag|scroll):(-?[0-9]+@)?([0-9]+x[0-9]+(?:,[0-9]+x[0-9]+)?)",
                         value, re.ASCII)
    if not match or (match[1] == "drag") != ("," in match[3]) or (match[1] == "scroll") != bool(match[2]):
        raise ControlError("Use move, click, doubleclick, rightclick or middleclick:XxY, drag:XxY,XxY or scroll:TICKS@XxY. Nothing was sent.")
    wheel = match[2] or ""
    if linux and wheel:
        ticks = int(wheel[:-1])
        if not -128 <= ticks <= 127 or ticks == 0:
            raise ControlError("Use -128 to -1 or 1 to 127 scroll ticks. Nothing was sent.")
        wheel = f"{ticks}@"
    points = []
    for point in match[3].split(","):
        x, y = map(int, point.split("x"))
        if size is None:
            # The VMM doesn't acknowledge moves. Don't report an impossible move as sent.
            if max(x, y) > 32767:
                raise ControlError("Linux pointer coordinates must be between 0 and 32767. Nothing was sent.")
            points.append(f"{x}x{y}")
            continue
        left, top, width, height = crop or (0, 0, *size)
        if x >= width or y >= height:
            raise ControlError(f"Outside the image, which is {width}x{height}.")
        # Aim at the center of each pixel before Guest Tools expands 0..32767 to SendInput units.
        points.append(f"{(2 * (x + left) + 1) * 16384 // size[0]}x{(2 * (y + top) + 1) * 16384 // size[1]}")
    return match[1], wheel + ",".join(points)


def check_desktop(guest, output):
    if "unicode-input-incomplete inserted=0 requested=" in output:  # Windows takes keys and clicks only from its user there.
        guest.acted = False
        raise ControlError("Nothing was sent. " + CONTROL_ERRORS["desktop"])


def insert(guest, verb, value, **how):
    """Guest Tools validates the value, inserts it once and answers with the event count, or exits nonzero."""
    request = str(uuid.uuid4())
    code, output = guest.run(f"{verb} {request} {b64(value)}", label=f"{verb} {request}", **how)
    check_desktop(guest, output)
    receipt = re.search(rf"^BVINPUT_INSERTED {request} ([0-9]+)\r?$", output, re.M)
    if code == 0 and not receipt:
        raise ControlError("Could not confirm input insertion; input was not replayed. Check Windows.")
    return code, output, receipt and int(receipt[1])


# Linux VMs take the VMM's own keyboard, mouse and screen. BridgeVM knows when a device took the input, not what Linux did.
LINUX_COMMANDS = ("exec", "put-file", "get-file", "key", "text", "pointer", "resize", "screenshot")
LINUX_SENT = "Sent to the VM's keyboard or mouse. Linux doesn't confirm input: take a screenshot to check it."


def linux_shell(guest, script, **how):
    """Run a script once with /bin/sh through qemu-guest-agent (the probe's qemu_guest_agent.rs)."""
    if "\0" in script or len(script.encode()) > 60000:
        raise ControlError("A shell script can have up to 60,000 bytes and no NUL characters.")
    if not linux_agent_ready(guest.check()):
        if guest.sent:
            raise ControlError("Linux stopped taking commands before the file could be saved to its destination. " + NO_LINUX_AGENT)
        raise ControlError("qemu-guest-agent isn't answering in Linux. Nothing was sent. Use wait-guest first. " + NO_LINUX_AGENT)
    request = uuid.uuid4()
    return guest.run(f"BVQGA exec {request} {max(1, int(guest.remaining()))} {b64(script)}", label=f"BVQGA {request}", **how)


def linux_exec(guest, options, script):
    code, output = linux_shell(guest, script)
    return report(options, code, output=output)


# Run as root with $stage (a private folder holding `file`) and $name set. The copy is written as the user at the screen,
# so root never writes in a folder that user controls. Prints the file's path in base64.
LINUX_PUBLISH = r'''
umask 022
save='cd "$1" 2>/dev/null || exit 1
# Keep incomplete bytes out of the final name. Move into . so a new folder
# taking the name cannot turn the destination into a nested path.
tmp=$(mktemp -d ./.bridgevm-XXXXXXXXXX) || exit 1
trap "rm -rf $tmp" EXIT
cat > "$tmp/$2" || exit 1
case $2 in ?*.*) stem=${2%.*} end=.${2##*.} ;; *) stem=$2 end= ;; esac
new=$2 staged=$2 n=1
while :; do
  if [ ! -e "./$new" ] && [ ! -L "./$new" ]; then
    if [ "$staged" != "$new" ]; then
      mv "$tmp/$staged" "$tmp/$new" || exit 1
      staged=$new
    fi
    mv -n "$tmp/$new" .
    # Some mv versions report success even when they skipped an existing file.
    [ -e "$tmp/$new" ] || break
    [ -e "./$new" ] || [ -L "./$new" ] || exit 1
  fi
  n=$((n + 1)); [ $n -lt 1000 ] || exit 1
  # Keep numbered names within 255 bytes. Trim whole UTF-8 characters only.
  LC_ALL=C
  suffix=" ($n)"
  if [ $((${#end} + ${#suffix})) -ge 255 ]; then stem=$stem$end; end=; fi
  limit=$((255 - ${#end} - ${#suffix}))
  if [ ${#stem} -gt $limit ]; then
    cont=$(printf "\200-\277")
    while :; do
      last=${stem#"${stem%?}"}
      stem=${stem%?}
      case $last in [$cont]) continue ;; esac
      [ ${#stem} -le $limit ] && break
    done
  fi
  new="$stem$suffix$end"
done
printf %s "${1%/}/$new" | base64 | tr -d "\n"'
user=
for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
  show() { loginctl show-session "$id" -p "$1" 2>/dev/null | cut -d= -f2-; }
  [ "$(show Active) $(show Remote) $(show Class)" = "yes no user" ] || continue
  user=$(show Name)
  case $(show Type) in wayland|x11|mir) break ;; esac
done
[ -n "$user" ] || user=$(who 2>/dev/null | awk '$2 ~ /^(tty|:)/ {print $1; exit}')
home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6)
if [ -n "$user" ] && [ -d "$home" ]; then
  as_user() { runuser -u "$user" -- env HOME="$home" "$@"; }
  desktop=$(as_user xdg-user-dir DESKTOP 2>/dev/null)
  [ -d "$desktop" ] || desktop=$home/Desktop
  for folder in "$desktop" "$home"; do
    as_user sh -c "$save" sh "$folder" "$name" < "$stage/file" 2>/dev/null && exit
  done
fi
folder=/var/tmp/bridgevm
mkdir "$folder" 2>/dev/null
# Any user can make this folder first: only root's own is used.
[ ! -L "$folder" ] && [ -O "$folder" ] && sh -c "$save" sh "$folder" "$name" < "$stage/file"
'''


def linux_copy(guest, verb, source, target):
    """One file through the probe's agent connection. Its contents never reach the log. Returns its size."""
    request = str(uuid.uuid4())
    guest.send(f"BVQGA {verb} {request} {max(1, int(guest.remaining()))} {b64(str(source))} {b64(str(target))}")
    while True:
        line = guest.next_line().decode("utf-8", "replace").strip()
        if line.startswith(f"BVQGA done {request} bytes="):
            return int(line.rpartition("=")[2])
        if line.startswith(f"BVQGA failed {request}: "):
            raise ControlError(f"Linux: {line.partition(': ')[2]}. It was not retried.")


def linux_put(guest, options, name):
    code, stage = linux_shell(guest, "umask 077; mktemp -d /var/tmp/bridgevm-put.XXXXXXXXXX")
    stage = stage.strip()
    if code or not re.fullmatch(r"/var/tmp/bridgevm-put\.\w{10}", stage, re.ASCII):
        raise ControlError("Linux could not make a temporary folder in /var/tmp. Check its free space.")
    remove = f"rm -rf {stage}"
    try:
        size = linux_copy(guest, "put", options.file.resolve(), stage + "/file")
        code, output = linux_shell(guest, f"stage={stage} name={shlex.quote(name)}\ntrap '{remove}' EXIT\n{LINUX_PUBLISH}", action=True)
    except BaseException:
        guest.cancel(f"BVQGA exec {uuid.uuid4()} 60 {b64(remove)}")
        raise
    if code:
        return report(options, 1, error="Linux did not save the file. Check its free space, then try again.")
    folder, _, final = base64.b64decode(output).decode().rpartition("/")
    return report(options, 0, output=f"Copied to {folder}/{final} in Linux.", file=dict(folder=folder, name=final, bytes=size))


def linux_get(guest, options, folder):
    if not options.path.startswith("/"):
        raise ControlError("Use a full Linux path, such as /home/me/result.txt.")
    folder.mkdir()
    staged = folder / "file"
    linux_copy(guest, "get", options.path, staged)
    mark = f"0083;{int(time.time()):x};BridgeVM;{str(uuid.uuid4()).upper()}"
    if sys.platform == "darwin":  # The tests also run on Linux.
        subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", mark, staged], check=True, capture_output=True)
    return staged


def linux_send(guest, *lines, wake=False):
    """A sleeping guest consumes the input for wake, but the VMM still logs it as accepted."""
    guest.send("\n".join(lines), control=guest.evidence / "input.ctl", wake=wake)
    for line in lines:
        verb, _, value = line.partition(" ")
        if value.startswith("move:"):
            continue  # The VMM doesn't log each move.
        taken = {"KEY": "command=Key(", "POINTER": f'command=Pointer("{value}")', "RESIZE": f"resize={value}"}[verb]
        while not (seen := guest.next_line().decode("utf-8", "replace")).startswith("live input accepted: " + taken):
            if seen.startswith("live input rejected: "):
                raise ControlError("BridgeVM rejected this input. Check the key, position or size.")
        # The native status can lag the VMM. Older helpers have no receipt suffix.
        guest.asleep |= seen.rstrip().endswith(" asleep")
        if guest.asleep and not wake:
            raise ControlError(LINUX_ASLEEP)


def linux_input_result(guest, options):
    if guest.asleep:
        if options.value.startswith("up:"):
            return report(options, 0, output="Sent the key release once. Linux may be asleep. Check the VM before continuing.")
        return report(options, 0, wakeAttempted=True, output="Tried to wake Linux. If already awake, it may have received the input. "
                      "Check the VM and take a new screenshot before sending more input.")
    return report(options, 0, output=LINUX_SENT)


def linux_text(guest, options, text):
    parts = re.findall(r"[ -~]{1,32}|\r?\n|\t", text)
    if "".join(parts) != text:
        raise ControlError("A Linux VM takes only the characters on a US keyboard: printable ASCII, Tab and new lines. Nothing was sent.")
    sent = 0
    try:
        for part in parts:
            named = {"\t": "tab", "\n": "enter", "\r\n": "enter"}.get(part)
            linux_send(guest, "KEY " + (named or "text-hex:" + part.encode().hex()))
            sent += len(part)
    except OPERATION_ERRORS as error:
        stopped = f"Text stopped after {sent} characters; more may still arrive. It was not repeated. Take a screenshot."
        if guest.sent and guest.asleep:
            return report(options, 1, confirmedCodepoints=sent, wakeAttempted=True,
                          error="Linux fell asleep. Some text may have arrived or only woken it. Check the screen before typing again.")
        if sent and str(error) == LINUX_ASLEEP:
            stopped = f"Linux fell asleep after {sent} characters were sent. Wake it and check the text. Nothing was repeated."
        return failed(options, ControlError(stopped) if guest.sent else error, confirmedCodepoints=sent)
    return report(options, 0, output=LINUX_SENT, confirmedCodepoints=sent)


def check_pointer_frame(guest, size):
    # The VMM can recreate the framebuffer at the same size before publishing any pixels.
    try:
        with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
            current = dimensions(source, min(guest.remaining(), 5), require_published=True)
    except (ValueError, FileNotFoundError):
        raise ControlError("Could not check the screen size. Take a new screenshot.") from None
    if current != size:
        raise ControlError("The screen size changed. Take a new screenshot.")


def linux_pointer(guest, options):
    if options.on is not None:
        run, size, crop, *_ = read_ref(options.on)
        action, place = aim(options.value, size, crop, linux=True)
        check_pointer_frame(guest, size)
        guest.resume(run)
    else:
        action, place = aim(options.value, linux=True)
    lines = {"doubleclick": ["POINTER double-click:" + place], "rightclick": ["POINTER right-click:" + place],
             "middleclick": ["POINTER middle-press:" + place, "POINTER release:" + place],
             "drag": ["POINTER drag:" + place.replace(",", ":")]}.get(action, [f"POINTER {action}:{place}"])
    linux_send(guest, *lines, wake=action == "click")
    return linux_input_result(guest, options)


def linux_resize(guest, options):
    linux_send(guest, "RESIZE " + options.value)
    deadline = time.monotonic() + min(guest.remaining(), 10)
    published = None
    while (left := deadline - time.monotonic()) > 0:
        # A resize can replace the file or set its dimensions before publishing the first picture.
        try:
            with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
                size = dimensions(source, min(left, 0.2), require_published=True)
        except (FileNotFoundError, ValueError):
            pass
        else:
            published = "{}x{}".format(*size)
            if published == options.value:
                break
        time.sleep(max(0, min(deadline - time.monotonic(), 0.2)))
    # A new run can publish a matching picture at the same path.
    guest.check()
    guest.catch_up()
    if published == options.value:
        return report(options, 0, output=f"Linux now shows {published}.")
    if published:
        return report(options, 1, lastPublishedSize=published,
                      error=f"Could not confirm {options.value}. The last Linux picture was {published}. "
                            "Take a new screenshot before using the pointer.")
    raise ControlError("Could not confirm the new Linux display size. Take a screenshot to see its size.")


def key(guest, options):
    if guest.linux:
        if not re.fullmatch(r"((down|up):)?[a-z0-9]+(\+[a-z0-9]+)*", options.value, re.ASCII):
            raise ControlError("Use a key name or shortcut, for example enter, ctrl+c or win.")
        # Let releases through even if a held key was pressed before sleep.
        linux_send(guest, "KEY " + options.value, wake=not options.value.startswith("down:"))
        return linux_input_result(guest, options)
    code, output, _ = insert(guest, "KEYINPUT", options.value)
    if "unsupported-key-input" in output:
        return report(options, code, error="Windows can't be sent this key. Nothing was sent. Use lowercase names, for example enter, "
                      "f5, ctrl+s or ctrl+shift+left, and text for characters.")
    if code:
        return report(options, code, error="The key isn't confirmed and wasn't repeated. Check Windows, and update Guest Tools.")
    return report(options, code, output=output)


def pointer(guest, options):
    if guest.linux:
        return linux_pointer(guest, options)
    action, value = options.value.partition(":")[0], options.value
    if options.on is not None:
        run, size, crop, window, _ = read_ref(options.on)
        action, points = aim(value, size, crop)
        guest.resume(run)
        if action == "scroll":
            # Guest Tools takes no frame or window with a scroll. Check both before dispatch.
            guest.scroll_size = b"%dx%d" % size
            if window != "-" and window_bounds(guest, window)[0] != crop:
                raise ControlError("The window moved or resized. Take a new screenshot.")
            check_pointer_frame(guest, size)
            value = f"scroll:{points}"
        else:  # Guest Tools checks the size and window just before sending.
            value = f"{action}:{size[0]}x{size[1]}/{points}"
            if window != "-":
                value += f"@{window}:" + ",".join(map(str, crop))
    elif action == "drag":
        raise ControlError("A drag needs --on with the ref of a screenshot.")
    code, output, count = insert(guest, "POINTERINPUT", value, action=action == "drag")
    # Guest Tools uses four events for a double-click and a press, twelve
    # moves and a release for a drag. Never replay a partial gesture.
    expected = {"doubleclick": 4, "drag": 14}.get(action)
    if code == 0 and expected is not None and count != expected:
        raise ControlError("Double-click not confirmed. One click may have happened. It was not replayed. Check Windows."
                           if action == "doubleclick" else UNCERTAIN["pointer"])
    if code == 0 and action == "drag":
        return report(options, 0, insertedEvents=count, output="Guest Tools reports the press, moves and release inserted. "
                      "That is not proof the app handled a drag. Take a new screenshot.")
    if code == 0 and action == "doubleclick":
        return report(options, 0, insertedEvents=count, output="Guest Tools reports four events inserted. "
                      "The first click may change the target. Check whether the app handled a double-click.")
    if code == 0 or action not in ("drag", "doubleclick") and not options.on:
        return report(options, code, output=output)
    reason = output.rpartition(" ")[2].strip('"')  # PowerShell quotes the module's reason after its own words.
    if reason == "pointer-drag-held":
        error = UNCERTAIN["pointer"]
    elif reason == "pointer-drag-incomplete":
        error = "The drag stopped partway and the button was released there. It was not replayed. Take a new screenshot to see what moved."
    elif options.on and reason == "pointer-input-display":
        error = ("Nothing was sent. Check that Windows has only one active display, then take a new screenshot at the current size. "
                 "With two displays, use the VM window instead.")
    elif code == 255 or reason.startswith(("pointer-input-", "unsupported-pointer-input")):
        error = ("Nothing was sent. Use a single primary display, check for overlays over the window, update Guest Tools "
                 "and take a new screenshot.")
    else:
        error = ("Input not confirmed; part of it may have happened. It was not replayed. Check Windows, update Guest Tools "
                 "and take a new screenshot.")
    return report(options, code, error=error)


def resize(guest, options):
    size = re.fullmatch(r"([1-9][0-9]{2,4})x([1-9][0-9]{2,4})", options.value)
    if not size:
        raise ControlError("Expected WIDTHxHEIGHT in pixels.")
    if guest.linux:
        return linux_resize(guest, options)
    code, output = guest.run(
        "RESIZE " + options.value, label="DISPLAYMODE {} {}".format(*size.groups()), control=guest.evidence / "input.ctl",
        # The VMM does not ask Windows for a mode it cannot advertise.
        refusal=(f"live input rejected: kind=resize {options.value} (no-gpu/out-of-range)",
                 "BridgeVM rejected this display size. Check the guest display driver and size, "
                 "or save a startup resolution while Windows is shut down."))
    if re.search(rf"^BVDISPLAY target={options.value} (?:.* )?after={options.value} (?:.* )?result=0\r?$", output, re.M):
        return report(options, code, output=output)
    return report(options, 1, output=output, error=None if code else "Windows did not confirm the requested size.")


def send_text(guest, options):
    text = sys.stdin.buffer.read().decode("utf-8") if options.stdin else options.value
    if not 0 < len(text.encode("utf-16-le")) <= 131072:
        raise ControlError("Text must contain 1..65536 UTF-16 code units.")
    if guest.linux:
        return linux_text(guest, options, text)
    sent = 0

    def stopped(reason):
        unit = "codepoint" if sent == 1 else "codepoints"
        return (f"{reason} after {sent} confirmed {unit} (guest receipts only). Input may be partial or still pending; "
                "it was not replayed. Check Windows before retrying.")

    # Never ask INPUTCAPS first: Guest Tools take that for a new host and let go of the keys `key down:` holds.
    queued = True
    while sent < len(text):
        # 64 KiB of UTF-8 per request, without splitting a character. RichEdit gets one replacement
        # per request: keep CRLF in one edit. Keys are confirmed once queued, so only a little goes ahead of the window.
        chunk = text[sent:sent + (65536 if queued else 1000)].encode()[:65536].decode(errors="ignore")
        if chunk[-1] == "\r" and text[sent + len(chunk):][:1] == "\n":
            chunk = chunk[:-1]
        # Typed as keys, CR and LF are a line break each.
        typed = chunk if queued else chunk.replace("\r\n", "\r")
        request = str(uuid.uuid4())
        try:
            code, output = guest.run(f"TEXTINPUT {request} {b64(typed)}" + (" S" if queued else ""), label="TEXTINPUT " + request)
            check_desktop(guest, output)
        except OPERATION_ERRORS as error:
            # Readiness errors can suggest retrying the whole command, duplicating the prefix.
            return failed(options, ControlError(stopped("Text stopped")) if sent else error, confirmedCodepoints=sent)
        if code:
            return report(options, code, output=f"{stopped('Text stopped')}\n{output}", confirmedCodepoints=sent)
        answer = output.split()
        if queued and answer == ["BVTEXT_UNSUPPORTED", request]:
            queued = False  # Positively no text dispatched: this window takes it as keys.
            continue
        # The editor reports UTF-16 units; the key path reports two events per unit actually sent.
        units = len(typed.encode("utf-16-le")) // 2
        expected = ["BVTEXT_DISPATCHED", request, str(units)] if queued else ["BVINPUT_INSERTED", request, str(units * 2)]
        if answer != expected:
            return report(options, 1, error=stopped("Invalid text receipt"), confirmedCodepoints=sent)
        sent += len(chunk)
    return report(options, 0, output=f"BVCLI_TEXT accepted_codepoints={sent} (guest input/window dispatch receipts)",
                  confirmedCodepoints=sent, note="Windows confirmed input, not what the app accepted. Check the result.")


def vm_id(value):
    # The forwarded bridgevm command has no separator before the ID.
    if value.startswith("-"):
        raise argparse.ArgumentTypeError("VM IDs starting with '-' are not accepted by the CLI")
    return value


class SingleOption(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest) is not None:
            raise argparse.ArgumentError(self, "cannot be used multiple times")
        setattr(namespace, self.dest, values)


def parser():
    result = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, epilog=(
        "Loop: start VM, wait-guest VM, launch-app VM NAME, windows VM, press-control or set-field, stop VM.\n"
        "Without named controls, and in Linux: screenshot, then pointer --on REF, text or key.\n\n"
        "These go to `bridgevm app` as they are (see `bridgevm app --help`):\n  " + ", ".join(NATIVE_COMMANDS)))
    result.add_argument("--bridgevm", default="/Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm",
                        help="The app's command line tool, if BridgeVM isn't in /Applications")
    result.add_argument("--library", action=SingleOption, help="Another VM library (absolute path)")
    result.add_argument("--timeout", type=float, default=40, help="Seconds to wait for the guest (default: 40)")
    commands = result.add_subparsers(dest="command", required=True, metavar="COMMAND")
    for name in NATIVE_COMMANDS:
        # Take everything after the name as it is, including --json and --help.
        commands.add_parser(name, add_help=False, prefix_chars="\0").add_argument("operands", nargs=argparse.REMAINDER)

    def guest_command(name, text):
        command = commands.add_parser(name, help=text, description=text)
        command.add_argument("vm", type=vm_id, help="VM ID from list")
        command.add_argument("--json", action="store_true", help="Print one JSON object on one line, also on failure")
        command.add_argument("--timeout", type=float, default=argparse.SUPPRESS, help="Seconds to wait for the guest (default: 40)")
        return command

    window = dict(metavar="HWND:PID", help="Window from windows")
    command = guest_command("wait-guest", "Wait for the Guest Tools command service to start in Windows or for qemu-guest-agent to answer "
                            "in Linux. This checks BridgeVM’s status, not a live guest reply. Wake sleeping Linux first.")
    command.add_argument("--after-boot", type=int, metavar="N", help="After a restart, wait for a newer boot than N, "
                         "the guestBoot that restart --json returned")
    command = guest_command("windows", "List the windows, and the controls of the front one or of the one you name")
    command.add_argument("target", nargs="?", **window)
    waiting = command.add_mutually_exclusive_group()
    waiting.add_argument("--wait-title", metavar="TEXT", help="First wait until a window title contains TEXT")
    waiting.add_argument("--wait-closed", metavar="HWND:PID", help="First wait until this window is gone")
    press = guest_command("press-control", "Press one control once, then show the windows and controls")
    field = guest_command("set-field", "Replace the text of one field once, never a password, then show the windows and controls")
    for command in (press, field):
        command.add_argument("target", **window)
        command.add_argument("type", help="Its type from windows, e.g. button or edit")
        command.add_argument("name", help='Its exact name from windows ("" for a control without one)')
        command.add_argument("--id", metavar="AUTOMATION_ID", help="Its automationId, if several share the name")
        command.add_argument("--no-state", action="store_true", help="Don't read the windows and controls afterwards")
    guest_command("focus-window", "Bring a window to the front").add_argument("target", **window)
    guest_command("apps", "List the Start menu apps in Windows")
    guest_command("launch-app", "Open a Start menu app in Windows").add_argument("app", help="Its name, or its ID from apps")
    text = guest_command("text", "Type text, even a single 7, into the focused field. In Windows, line breaks may press Enter "
                         "and submit a form. A receipt confirms input, not what the app accepted.")
    for command, meaning in ((field, 'New text ("" clears the field)'), (text, "The text")):
        source = command.add_mutually_exclusive_group(required=True)
        source.add_argument("value", nargs="?", help=meaning)
        source.add_argument("--stdin", action="store_true", help="Read the text as UTF-8 from standard input")
    guest_command("key", "Tap a key or shortcut: enter, f5, ctrl+shift+left, win+r. To wake sleeping Linux, tap shift once, "
                  "then check status and take a new screenshot.").add_argument(
        "value", help="Lowercase, modifiers in the order win, ctrl, alt, shift. down:ctrl holds a key until up:ctrl")
    command = guest_command("screenshot", "Save the VM's screen, or part of it, as a new PNG and print its ref")
    command.add_argument("output", type=Path, help="New PNG file (never overwritten)")
    command.add_argument("--display", type=int, choices=(1, 2), help="1: primary (default); 2: second Windows display, view only")
    region = command.add_mutually_exclusive_group()
    region.add_argument("--window", metavar="HWND:PID", help="Only this window, which must be in front")
    region.add_argument("--crop", metavar="X,Y,WIDTH,HEIGHT", help="Only this part, in pixels of the VM's screen")
    region.add_argument("--after-change", metavar="REF", help="Wait until the area of that screenshot looks different")
    command = guest_command("pointer", "Click, drag or scroll. A click may only wake Linux, or reach an app if already awake. "
                           "Prefer one Shift tap to wake it.")
    command.add_argument("value", help="click, doubleclick, rightclick, middleclick or move:XxY, drag:XxY,XxY, scroll:TICKS@XxY (positive is up)")
    command.add_argument("--on", metavar="REF", help="Count X and Y in pixels of the screenshot with this ref, and refuse if the VM "
                         "restarted or its window moved. On Windows, moves, clicks and drags with --on require one active display. "
                         "Without --on, coordinates go from 0 to 32767 across the screen")
    guest_command("resize", "Change the display size now").add_argument("value", metavar="WIDTHxHEIGHT")
    guest_command("exec", "Run a script: PowerShell in Windows, /bin/sh as root in Linux").add_argument(
        "--file", type=Path, help="The script (default: standard input)")
    command = guest_command("put-file", "Copy a Mac file to the VM’s desktop without overwriting. "
                            "Linux also tries the user’s home folder, then /var/tmp/bridgevm. Check the reported location.")
    command.add_argument("file", type=Path, help="File on this Mac")
    command.add_argument("--name", help="Another name to use in the VM")
    command = guest_command("get-file", "Copy a file from the VM to this Mac")
    command.add_argument("path", help=r"Full path in the VM: C:\Users\Public\result.txt or /home/me/result.txt")
    command.add_argument("output", type=Path, help="New file on this Mac (never overwritten)")
    return result


def report(options, code, *, output=None, metadata=None, error=None, **fields):
    """Print one guest result."""
    status = code if 0 <= code <= 255 else 1
    if options.json:
        result = dict(schema="bridgevm.vmctl.v1", command=options.command, vm=options.vm,
                      ok=status == 0, exitCode=status, output=output, metadata=metadata, error=error)
        if options.command in REQUESTS:
            fields.setdefault("requested", False)  # None: sent, but not confirmed.
        print(json.dumps({key: value for key, value in result.items() if value is not None} | fields))
    elif metadata is not None:
        print(json.dumps(metadata if output is None else dict(metadata, output=output)))
    elif output is not None:
        print(output)
    else:
        print("vmctl: " + error, file=sys.stderr)
    return status


def failed(options, error, **fields):
    # System exceptions may contain paths or input bytes. Only our own diagnostics are safe in the JSON envelope.
    if not options.json or isinstance(error, (ControlError, CropError)):
        message = str(error)
    elif isinstance(error, FileExistsError):
        message = "A file or folder with this name already exists. Choose a new path."
    elif isinstance(error, OSError):
        message = "Could not access BridgeVM or a required file. Check the VM, paths and permissions."
    else:
        message = "Invalid input or BridgeVM response. Check the VM before retrying."
    return report(options, 1, error=message, **fields)


COMMANDS = {"exec": exec_script, "apps": list_apps, "launch-app": launch_app, "windows": list_windows,
            "focus-window": focus, "press-control": press_control,
            "set-field": set_field, "key": key, "text": send_text, "pointer": pointer, "resize": resize,
            "screenshot": screenshot, "put-file": put_file, "get-file": get_file}


def main(argv=None):
    options = parser().parse_args(argv)
    if options.command in NATIVE_COMMANDS:
        try:
            return subprocess.run(native(options, options.command, *options.operands)).returncode
        except OSError:
            print("vmctl: Couldn't run the BridgeVM CLI. Set --bridgevm to the bridgevm executable "
                  "in your current app's Contents/Resources/target/release folder.", file=sys.stderr)
            return 1
    guest = None
    # Unwind on a client's cancellation too, so no staged copy of a file is left behind.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        if not 0 < options.timeout <= 900:
            raise ControlError("--timeout must be between 0 and 900 seconds.")
        if options.command == "wait-guest":
            return wait_guest(options)
        guest = Guest(options)
        return COMMANDS[options.command](guest, options)
    except OPERATION_ERRORS as error:
        if guest and guest.acted:
            if guest.linux and options.command == "put-file":
                return report(options, 1, error="Copy not confirmed. The file may still arrive. Before copying it again, "
                              "check the Linux desktop, the user’s home folder and /var/tmp/bridgevm.")
            return report(options, 1, error=UNCERTAIN[options.command],
                          **({"requested": None} if options.command in REQUESTS else {}))
        if guest and guest.sent and guest.asleep and options.command in ("key", "pointer") and not options.value.startswith("up:"):
            return failed(options, error, wakeAttempted=True)
        return failed(options, error)
    finally:
        if guest:
            guest.log.close()


if __name__ == "__main__":
    sys.exit(main())
