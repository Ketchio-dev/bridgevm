#!/usr/bin/env python3
"""Developer CLI for the installed app and its own-HVF guest agent (stdlib only)."""
from __future__ import annotations

import argparse
import base64
from collections import deque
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
from vmctl_windows import ControlError, focus_window, guest_restarted, parse_controls, window_bounds, window_target, windows


# Passed through as they are: the native CLI has its own options, checks and exit codes.
NATIVE_COMMANDS = ("doctor", "list", "inspect", "settings", "snapshot-list", "readiness", "status", "install-status",
                   "start", "pause", "resume", "suspend", "stop", "set-resources", "set-resolution", "set-command-key",
                   "set-network", "set-durable-disk-writes", "set-auto-start", "set-retina", "set-hardware-cursor")
OPERATION_ERRORS = (ControlError, OSError, ValueError, LookupError)
RUN_CHANGED = "VM run changed. Check its status, and take a new screenshot before sending pixel input."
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
        if options.json:
            raise ControlError(f"BridgeVM {command} failed. Check the VM ID and that BridgeVM is open.")
        # A failed --json query puts its sentence on stderr, or only JSON on stdout (status: the
        # whole report); the plain command says what happened in words.
        if not result.stderr.strip():
            result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        raise ControlError(result.stderr.strip() or result.stdout.strip() or f"bridgevm app {command} failed.")
    except subprocess.TimeoutExpired:
        raise ControlError("Timed out waiting for BridgeVM. Check the VM in the app before trying again.") from None


def owned_session(options, timeout):
    """The run of this VM that BridgeVM owns: its session, and an identity that changes with each run."""
    status = query(options, "status", timeout)
    session = next((s for s in status["sessions"]
                    if s["ownership"] == "owned" and s.get("configurationMatch") == "same"), None)
    if session is None:
        raise ControlError(f"{options.vm} isn't running in BridgeVM, or runs with settings changed since "
                           "it started. Start it, or shut it down and start it again.")
    process = session["ownedProcess"]
    # An exited runner may still be marked owned during teardown.
    if session.get("pendingStart") or (session.get("lastOwnedExit") or {}).get("process") == process:
        raise ControlError("The VM is no longer booting or running. Check its status in BridgeVM.")
    return (status["appInstanceID"], process["token"], process["processID"]), session


def guest_ready(session):
    if session.get("suspending"):
        raise ControlError("The VM is being suspended. Wait for it to stop, then use Start to continue it.")
    if session.get("paused"):
        raise ControlError("The VM is paused. Resume it before sending anything.")
    # Older apps only report the connection.
    return session.get("connectionState") == "connected" and session.get("guestServiceStarted") is not False


NO_LINUX_AGENT = ("If this repeats, install the qemu-guest-agent package in Linux and restart Linux. "
                  "A VM suspended by an older BridgeVM gets the agent's port at its next restart.")


def linux_agent_ready(session):
    guest_ready(session)  # Says when the VM is paused or being suspended.
    return session.get("guestServiceStarted") is True


def saved_record(options, timeout):
    record, = query(options, "inspect", timeout)["records"]
    return record


def wait_guest(options):
    deadline = time.monotonic() + options.timeout
    linux = saved_record(options, options.timeout).get("guestOS") == "linux"
    identity = None
    while (remaining := deadline - time.monotonic()) > 0:
        current, session = owned_session(options, remaining)
        identity = identity or current
        if current != identity:
            raise ControlError(RUN_CHANGED)
        if session.get("connectionState") not in ("booting", "connected"):
            raise ControlError("The VM is no longer booting or running. Check its status in BridgeVM.")
        if linux:
            if linux_agent_ready(session):
                return report(options, 0, output="qemu-guest-agent answers in Linux.")
        elif guest_ready(session):
            if "guestServiceStarted" not in session:
                raise ControlError("This app doesn't report Guest Tools service startup. Update BridgeVM to use wait-guest.")
            return report(options, 0, output="Guest Tools command service started.")
        time.sleep(min(0.5, remaining))
    if linux:
        raise ControlError("qemu-guest-agent hasn't answered yet. Linux may still be starting: it is safe to wait again. " + NO_LINUX_AGENT)
    raise ControlError("Guest Tools hasn't started yet. Windows may still be starting: it is safe to wait again. "
                       "If this repeats, check Windows in BridgeVM.")


class Guest:
    """One VM run, one deadline and one place in its log for a whole vmctl command."""
    sent = False  # Whether anything has been written.
    acted = False  # Whether an action that is reported as uncertain has been written.

    def __init__(self, options):
        self.options = options
        self.deadline = time.monotonic() + options.timeout
        self.identity = None
        record = saved_record(options, self.remaining())
        if record["backendKind"] != "hvf-engine":
            raise ControlError("Select one saved own-HVF VM ID from list.")
        self.linux = record.get("guestOS") == "linux"
        if self.linux and options.command not in LINUX_COMMANDS:
            raise ControlError(f"{options.command} needs Guest Tools, which Linux VMs don't have. "
                               "Use exec, put-file, get-file, screenshot, key, text, pointer or resize.")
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
        identity, session = owned_session(self.options, max(5, self.deadline - time.monotonic()))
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
        if guest_restarted(line.rstrip(b"\r")):
            raise ControlError("Windows or Guest Tools restarted. Check Windows and take a new screenshot before trying again.")
        return line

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

    def send(self, command, *, control=None, action=False):
        """Write one command, once. Never call this again for the same action."""
        session = self.check()
        if not guest_ready(session) and not (self.linux and session.get("connectionState") == "booting"):
            raise ControlError("Guest Tools isn't ready. Use wait-guest, then try again.")
        with regular(control or self.bundle / "metadata/hvf.ctl", os.O_WRONLY | os.O_APPEND) as ctl:
            if control:
                # The app seeks before writing, and the VMM can truncate the file under this lock.
                try:
                    fcntl.flock(ctl, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise ControlError("The VM input channel is busy. Nothing was sent; try again.") from None
            self.catch_up()
            self.remaining()
            self.acted |= action
            self.sent = True
            data = (command + "\n").encode()
            if ctl.write(data) != len(data):
                raise ControlError("Incomplete control write; command was not retried.")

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
                raise ControlError("Linux: " + line.decode("utf-8", "replace").partition(": ")[2].strip() + ". It was not retried.")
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
        raise ControlError("Expected an account-owned regular control/evidence file.")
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
    script = options.file.read_bytes().decode("utf-8-sig") if options.file else sys.stdin.read()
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
    return report(options, code, output=plain_output(output))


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


def launch_app(guest, options):
    code, apps = start_apps(guest)
    if code:
        return report(options, code, error=apps)
    wanted = options.app.casefold()
    found = [a for a in apps if a["id"] == options.app] or [a for a in apps if a["name"].casefold() == wanted]
    if len(found) != 1:
        near = found or [a for a in apps if any(word in a["name"].casefold() for word in wanted.split())]
        return report(options, 1, apps=near or apps, error="No single Start menu app has that name. Choose one from apps.")
    # The relay keeps the UUID in the receipt but strips it on the wire. Never retry untagged.
    code, output = guest.run(f"STARTAPP {b64(found[0]["id"])} {uuid.uuid4()}", action=True)
    if code == 0 and output.strip() == "BVSTARTAPP ok":
        return report(options, 0, output="Windows app launch requested.", requested=True)
    if code == 255:
        return report(options, code, error=UNSUPPORTED_APPS)
    if output.strip() in ("BVSTARTAPP refused", "BVSTARTAPP failed"):
        return report(options, code, error="Windows did not accept the launch request. Check the Start menu.")
    return report(options, code or 1, error=UNCERTAIN["launch-app"], requested=None)


# Exact optional markers from HvfInputCapability. Never return guest-provided names.
INPUT_FLAGS = {
    "shiftEnterSpace": "BVINPUT_KEYS {} SHIFT_ENTER_SPACE",
    "ctrlShiftChords": "BVINPUT_CHORDS {} CTRL_SHIFT_CHORDS",
    "modifierChords": "BVINPUT_CHORDS {} MODIFIER_CHORDS",
    "printScreen": "BVINPUT_KEYS {} PRINTSCREEN",
    "keyHold": "BVINPUT_KEYS {} HOLD",
    "scrollUnits": "BVINPUT_POINTER {} SCROLL_UNITS",
    "pointerModifiers": "BVINPUT_POINTER {} MODIFIERS",
    "middleButton": "BVINPUT_POINTER {} MIDDLE",
    "xButtons": "BVINPUT_POINTER {} XBUTTONS",
    "doubleClick": "BVINPUT_POINTER {} DOUBLECLICK",
    "physicalKeys": "BVINPUT_KEYS {} PHYSICAL",
    "relativePointer": "BVINPUT_POINTER {} RELATIVE",
    "caret": "BVINPUT_TEXT {} CARET",
    "queuedTextDispatch": "BVINPUT_TEXT {} QUEUED_DISPATCH",
    "drag": "BVINPUT_POINTER {} DRAG",
}


def input_capabilities(guest, options):
    request = str(uuid.uuid4())
    code, output = guest.run("INPUTCAPS " + request)
    lines = output.splitlines()
    if code or not any(line.startswith(f"BVINPUT_CAPS {request} 3 ") for line in lines):
        return report(options, code or 1, error="Windows could not report input capabilities. Check or update Guest Tools.")
    flags = {name: marker.format(request) in lines for name, marker in INPUT_FLAGS.items()}
    capabilities = dict(version=3, actions=["text", "key", "pointer"], maxPayloadBytes=65536, flags=flags)
    summary = "Guest Tools reports input v3: text, key, pointer (65536 bytes per request)."
    if not options.json:
        summary += "\nReported extensions: " + (", ".join(name for name in flags if flags[name]) or "none")
    return report(options, 0, output=summary, inputCapabilities=capabilities)


def caret(guest, options):
    code, output = guest.run(f"CARET {uuid.uuid4()}")
    output = output.strip()
    if output == "BVCARET none":
        return report(options, 0, output="Guest Tools reported no caret.", caret=None)
    # HvfGuestCaret.parse: physical virtual-desktop pixels, including zero-width carets.
    match = re.fullmatch(r"BVCARET ([0-9]{1,5}) ([0-9]{1,5}) ([0-9]{1,5}) ([0-9]{1,5})", output)
    if code or not match:
        raise ControlError("Guest Tools did not report a caret. Check or update Guest Tools.")
    x, y, width, height = map(int, match.groups())
    return report(options, 0, output=f"Guest caret: {width}x{height} at {x},{y} (Windows pixels).",
                  caret=dict(x=x, y=y, width=width, height=height))


def window_lines(rows):
    lines = [f"Windows guest windows: {len(rows)}"]
    for row in rows:
        state = next((flag for flag in ("taskbar", "popup", "minimized", "foreground") if row[flag]), "background")
        lines.append(f"{row['hwnd']}:{row['pid']}\t{state}\t{row['width']}x{row['height']} at "
                     f"{row['x']},{row['y']}\t{row['title']!r}")
    return lines


def screen_state(guest, options, rows=None, target=None):
    """With --state: the windows and the controls of the target or front one. The action before it stands even if this fails."""
    if not options.state:
        return {}
    state = {}
    try:
        if rows is None:
            time.sleep(0.3)  # Many apps open a dialog just after they answer.
            rows = windows(guest)
        state["windows"] = rows
        front = [target] if target else [f"{row['hwnd']}:{row['pid']}" for row in rows if row["foreground"] and not row["taskbar"]]
        if len(front) != 1:
            raise ControlError("No app window is in front, so no controls were read.")
        state["controls"], state["complete"] = read_controls(guest, front[0])
    except OPERATION_ERRORS as error:
        state["stateError"] = str(error) if isinstance(error, ControlError) else "Could not read the windows and controls."
    return state


def state_lines(state):
    lines = window_lines(state["windows"]) if "windows" in state else []
    if "controls" in state:
        lines += control_lines(state["controls"], state["complete"])
    return lines + ([state["stateError"]] if "stateError" in state else [])


def list_windows(guest, options):
    title, closed = options.wait_title, options.wait_closed and window_target(options.wait_closed)
    while True:
        rows = windows(guest)
        if title is not None:
            seen = any(title.casefold() in row["title"].casefold() for row in rows if not row["taskbar"])
        else:
            seen = closed is None or all(f"{row['hwnd']}:{row['pid']}" != closed for row in rows)
        if seen:
            break
        if guest.deadline - time.monotonic() < 1:
            return report(options, 1, windows=rows, error=(
                "The window is still open. Check for a dialog that needs an answer." if title is None else
                "No window with that title appeared. Check the listed windows for a dialog or a different title."))
        time.sleep(0.5)
    state = {"windows": rows} | screen_state(guest, options, rows, options.window)
    lines = state_lines(state)
    return report(options, 0, output=lines[0] if options.json else "\n".join(lines), **state)


def focus(guest, options):
    sent = focus_window(guest, options.target)
    if sent is None:
        return report(options, 1, error="Windows refused focus. Check the window and update Guest Tools.")
    return report(options, 0, output="Window observed in the foreground.", requested=sent, foreground=True)


CONTROL_ERRORS = {
    "missing": "No visible control has that type and name. List the controls again.",
    "ambiguous": "More than one control has that type and name. Add its automationId, or use a screenshot and a click.",
    "changed": "The control changed while it was being found. List the controls again.",
    "disabled": "The control is disabled.",
    "password": "This is a password field. The user must fill it in.",
    "unsettable": "This control's text can't be set by name. Click it, then type.",
    "modal": "This window is waiting for a dialog it opened. Answer the dialog first: list the windows.",
    "unpressable": "The control can't be pressed by name. Use a screenshot and a click.",
    "too-many": "The window has too many controls to be sure this is the right one. Use a screenshot and a click.",
    "window": "The window is closed, minimized or belongs to another process. List the windows again.",
    "desktop": "Windows is locked or shows an administrator prompt. It needs the user.",
    "elevated": "Windows runs its desktop as administrator, so controls can't be read. Use screenshots.",
    "timeout": "The app isn't responding. Wait, or check its window for a dialog.",
}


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


def control_lines(found, complete):
    lines = [f"Windows controls: {len(found)}" + ("" if complete else " (partial: the app was slow or has more)")]
    for c in found:
        shown = "password" if c.get("password") else repr(c["value"]) if "value" in c else ""
        lines.append(f"{c['type']}\t{c['name']!r}\t{c.get('automationId', '')!r}\t{'' if c['enabled'] else 'disabled'}\t"
                     f"{c['width']}x{c['height']} at {c['x']},{c['y']}\t{shown}")
    return lines


def controls(guest, options):
    found, complete = read_controls(guest, options.target)
    lines = control_lines(found, complete)
    return report(options, 0, output=lines[0] if options.json else "\n".join(lines), controls=found, complete=complete)


def act_on_control(guest, options, verb, done, *more, **how):
    """One press or text change by exact name, sent at most once."""
    if not (options.name or options.id):
        raise ControlError("Give the control's name or its automationId.")
    if not re.fullmatch("[a-z]{1,16}", options.type) or max(len(options.name), len(options.id or "")) > 256:
        raise ControlError("Use type, name and automationId from controls --json.")
    lines = query_controls(guest, " ".join([
        verb, window_target(options.target).replace(":", " "), options.type,
        *(b64(text) or "-" for text in (options.name, options.id or "", *more))]), action=True, **how)
    state = screen_state(guest, options)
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
    # Removing the staged copy on any exit also stops a copy that is still waiting for its turn.
    with tempfile.TemporaryDirectory(prefix="bridgevm-put-") as temp:
        folder = os.path.realpath(temp)
        shutil.copyfile(options.file, Path(folder) / name)
        request = str(uuid.uuid4())
        state, words = transfer(guest, "DROP", request, f"BVDROP {request} {b64(folder)} name")
    if state != "done":
        reason = " ".join(words)
        return report(options, 1, error=(
            "Update Guest Tools to copy files." if reason.startswith("agent-too-old") else
            "Windows can't use this file name. Choose another name." if reason.startswith("guest-error bad-name") else
            "Windows did not save the file. Check its free space and that the desktop is signed in, then try again."))
    fields = dict(word.partition("=")[::2] for word in words)
    # An app older than this script doesn't say which name Windows used when the first was taken.
    final = base64.b64decode(fields["name"]).decode() if "name" in fields else None
    where = f"as {final!r}" if final else "(update BridgeVM to see its final name)"
    return report(options, 0, output=f"Copied to the Windows desktop {where}.",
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
            "The file is too large to copy this way. Use the shared folder." if reason.startswith("too-large") else
            "This Mac doesn't have enough free space for the file." if reason.startswith("low-space") else
            "The file changed while it was being copied. Wait until Windows has finished writing it, then try again."
            if reason.startswith("changed") else "The file could not be copied. Check Windows, then try again.")
    return folder / (folder / "items").read_text().splitlines()[0][2:]


def get_file(guest, options):
    if os.path.lexists(options.output):
        raise FileExistsError(f"{options.output} already exists. Choose a new path.")
    with tempfile.TemporaryDirectory(prefix="bridgevm-get-") as temp:
        folder = Path(os.path.realpath(temp)) / "file"
        staged = (linux_get if guest.linux else windows_get)(guest, options, folder)
        size = staged.stat().st_size
        options.output.open("xb").close()  # Claim the name; cp then keeps the quarantine mark.
        try:
            subprocess.run(["/bin/cp", "-p", staged, options.output], check=True, capture_output=True)
        except BaseException:
            options.output.unlink()
            raise
    return report(options, 0, output=str(options.output), file=dict(name=options.output.name, bytes=size))


def frame_size(guest, options):
    with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
        try:
            width, height = dimensions(source, min(guest.remaining(), 5), require_published=True)
        except ValueError as error:
            raise ControlError("No complete 2D frame available. Check the VM and try again.") from error
    return report(options, 0, metadata=dict(scope="last-published-2d-frame", width=width, height=height))


def screenshot(guest, options):
    waiting = options.after_change is not None
    crop = size = digest = None
    if waiting:
        if options.crop is not None or options.window is not None:
            raise ControlError("Start with a fixed crop or full frame, then use --after-change without a region.")
        # A changeRef is runRef:WIDTHxHEIGHT:region:digest.
        try:
            reference, dimension, region, digest = options.after_change.split(":")
            size = tuple(map(int, dimension.split("x")))
            crop = None if region == "full" else tuple(map(int, region.split(",")))
        except ValueError:
            raise ControlError("Use changeRef from a previous screenshot of this VM.") from None
        guest.resume(reference)
    elif options.window is not None:
        crop = window_bounds(guest, options.window)
    elif options.crop is not None:
        if not re.fullmatch(r"[0-9]{1,5}(?:,[0-9]{1,5}){3}", options.crop):
            raise ControlError("Expected --crop X,Y,WIDTH,HEIGHT in framebuffer pixels.")
        crop = tuple(map(int, options.crop.split(",")))
    referenced = waiting or options.with_change_ref
    with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
        try:
            png, metadata = capture(source, guest.remaining() if waiting else min(guest.remaining(), 5), crop=crop,
                                    include_digest=referenced, after_digest=digest, expected_size=size)
        except NoChange:
            png = None
    if options.window is not None:
        if window_bounds(guest, options.window) != crop:
            raise ControlError("The window moved or resized. Check Windows before capturing again.")
        hwnd, pid = options.window.split(":")
        metadata["window"] = {"hwnd": hwnd, "pid": int(pid)}
    guest.check()
    if waiting:
        guest.catch_up()
    if png is None:
        return report(options, 1, changed=False, error="No RGB change observed before the deadline.")
    reference = guest.reference(guest.start)
    if referenced:
        size = metadata.get("sourceWidth", metadata["width"]), metadata.get("sourceHeight", metadata["height"])
        region = "full" if crop is None else ",".join(map(str, crop))
        metadata["changeRef"] = f"{reference}:{size[0]}x{size[1]}:{region}:{metadata.pop('rgbDigest')}"
    if options.with_run_ref:
        metadata["runRef"] = reference
    with options.output.open("xb") as output:
        output.write(png)
    return report(options, 0, output=str(options.output), metadata=metadata, **({"changed": True} if waiting else {}))


def pixel_pointer(value, size):
    """A click or drag on frame pixels, as Guest Tools takes it: checked against the display just before sending."""
    match = re.fullmatch(r"(move|click|doubleclick|rightclick|middleclick|drag):([0-9]+x[0-9]+(?:,[0-9]+x[0-9]+)?)", value, re.ASCII)
    frame = re.fullmatch(r"([1-9][0-9]{0,4})x([1-9][0-9]{0,4})", size)
    if not match or not frame:
        raise ControlError("Use move, click, doubleclick, rightclick or middleclick with XxY, or drag with XxY,XxY, "
                           "and --pixels WIDTHxHEIGHT.")
    width, height = map(int, frame.groups())
    points = []
    for point in match[2].split(","):
        x, y = map(int, point.split("x"))
        if x >= width or y >= height:
            raise ControlError("Pixel outside the uncropped framebuffer.")
        # Aim at the center of each pixel before Guest Tools expands 0..32767 to SendInput units.
        points.append(f"{(2 * x + 1) * 16384 // width}x{(2 * y + 1) * 16384 // height}")
    return f"{match[1]}:{size}/{','.join(points)}"


def insert(guest, verb, value, **how):
    """Guest Tools validates the value, inserts it once and answers with the event count, or exits nonzero."""
    request = str(uuid.uuid4())
    code, output = guest.run(f"{verb} {request} {b64(value)}", label=f"{verb} {request}", **how)
    receipt = re.search(rf"^BVINPUT_INSERTED {request} ([0-9]+)\r?$", output, re.M)
    if code == 0 and not receipt:
        raise ControlError("Could not confirm input insertion; input was not replayed. Check Windows.")
    return code, output, receipt and int(receipt[1])


# Linux VMs take the VMM's own keyboard, mouse and screen. BridgeVM knows when a device took the input, not what Linux did.
LINUX_COMMANDS = ("exec", "put-file", "get-file", "key", "text", "pointer", "resize", "frame-size", "screenshot")
LINUX_SENT = "Sent to the VM's keyboard or mouse. Linux doesn't confirm input: take a screenshot to check it."


def linux_shell(guest, script, **how):
    """Run a script once with /bin/sh through qemu-guest-agent (the probe's qemu_guest_agent.rs)."""
    if "\0" in script or len(script.encode()) > 60000:
        raise ControlError("A shell script can have up to 60,000 bytes and no NUL characters.")
    if not linux_agent_ready(guest.check()):
        raise ControlError("qemu-guest-agent isn't answering in Linux. Nothing was sent. " + NO_LINUX_AGENT)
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
case $2 in ?*.*) stem=${2%.*} end=.${2##*.} ;; *) stem=$2 end= ;; esac
new=$2 n=1
until [ ! -e "./$new" ] && [ ! -L "./$new" ] && (set -C; : > "./$new") 2>/dev/null; do
  [ -e "./$new" ] || [ -L "./$new" ] || exit 1
  n=$((n + 1)); [ $n -lt 1000 ] || exit 1
  new="$stem ($n)$end"
done
cat > "./$new" || { rm -f "./$new"; exit 1; }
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
    subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine", mark, staged], check=True, capture_output=True)
    return staged


def linux_send(guest, *lines):
    """Write device lines (live_input.rs) once and wait until the VMM has queued them."""
    guest.send("\n".join(lines), control=guest.evidence / "input.ctl")
    for line in lines:
        verb, _, value = line.partition(" ")
        if value.startswith("move:"):
            continue  # The VMM doesn't log each move.
        taken = {"KEY": "command=Key(", "POINTER": f'command=Pointer("{value}")', "RESIZE": f"resize={value}"}[verb]
        while not (seen := guest.next_line().decode("utf-8", "replace")).startswith("live input accepted: " + taken):
            if seen.startswith("live input rejected: "):
                raise ControlError("BridgeVM rejected this input. Check the key, position or size.")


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
        return failed(options, ControlError(stopped) if guest.sent else error, confirmedCodepoints=sent)
    return report(options, 0, output=LINUX_SENT, confirmedCodepoints=sent)


def linux_pointer(guest, options):
    value = options.value
    if options.expect_window is not None:
        raise ControlError("Linux VMs don't report their windows. Use --pixels without --expect-window.")
    if options.pixels is not None:
        size, _, points = pixel_pointer(value, options.pixels).partition(":")[2].partition("/")
        with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
            if "{}x{}".format(*dimensions(source, min(guest.remaining(), 5))) != size:
                raise ControlError("The screen size changed. Take a new screenshot.")
        value = value.partition(":")[0] + ":" + points
    if options.expect_run is not None:
        guest.resume(options.expect_run)
    match = re.fullmatch(r"(move|click|doubleclick|rightclick|middleclick|drag|scroll):([0-9x@,-]+)", value, re.ASCII)
    if not match:
        raise ControlError("Use move, click, doubleclick, rightclick or middleclick with XxY, drag with XxY,XxY, or scroll:TICKS@XxY.")
    action, place = match.groups()
    linux_send(guest, *{"doubleclick": ["POINTER double-click:" + place], "rightclick": ["POINTER right-click:" + place],
                        "middleclick": ["POINTER middle-press:" + place, "POINTER release:" + place],
                        "drag": ["POINTER drag:" + place.replace(",", ":")]}.get(action, [f"POINTER {action}:{place}"]))
    return report(options, 0, output=LINUX_SENT)


def linux_resize(guest, options):
    linux_send(guest, "RESIZE " + options.value)
    deadline = time.monotonic() + min(guest.remaining(), 10)
    while time.monotonic() < deadline:
        with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
            if "{}x{}".format(*dimensions(source, 5)) == options.value:
                return report(options, 0, output=f"Linux now shows {options.value}.")
        time.sleep(0.2)
    raise ControlError("Linux hasn't switched to the requested size. Take a screenshot to see its size.")


def key(guest, options):
    if guest.linux:
        if not re.fullmatch(r"((down|up):)?[a-z0-9]+(\+[a-z0-9]+)*", options.value, re.ASCII):
            raise ControlError("Use a key name or shortcut, for example enter, ctrl+c or win.")
        linux_send(guest, "KEY " + options.value)
        return report(options, 0, output=LINUX_SENT)
    code, output, _ = insert(guest, "KEYINPUT", options.value)
    return report(options, code, output=output)


def pointer(guest, options):
    if guest.linux:
        return linux_pointer(guest, options)
    action, value = options.value.partition(":")[0], options.value
    if options.pixels is not None:
        value = pixel_pointer(value, options.pixels)
    if (action == "drag" or options.expect_window is not None) and None in (options.pixels, options.expect_run):
        raise ControlError("Use a drag or --expect-window with --pixels and --expect-run from one screenshot.")
    if options.expect_window is not None:
        value += "@" + options.expect_window
    if options.expect_run is not None:
        guest.resume(options.expect_run)
    code, output, count = insert(guest, "POINTERINPUT", value, action=action == "drag")
    if code == 0 and action == "drag":
        return report(options, 0, insertedEvents=count, output="Guest Tools reports the press, moves and release inserted. "
                      "That is not proof the app handled a drag. Take a new screenshot.")
    if code == 0 and action == "doubleclick":
        return report(options, 0, insertedEvents=count, output="Guest Tools reports four events inserted. "
                      "The first click may change the target. Check whether the app handled a double-click.")
    if code == 0 or action not in ("drag", "doubleclick") and options.pixels is None:
        return report(options, code, output=output)
    reason = output.rpartition(" ")[2].strip('"')  # PowerShell quotes the module's reason after its own words.
    if reason == "pointer-drag-held":
        error = UNCERTAIN["pointer"]
    elif reason == "pointer-drag-incomplete":
        error = "The drag stopped partway and the button was released there. It was not replayed. Take a new screenshot to see what moved."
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

    request = str(uuid.uuid4())
    _, output = guest.run("INPUTCAPS " + request)
    queued = f"BVINPUT_TEXT {request} QUEUED_DISPATCH" in output.splitlines()
    while sent < len(text):
        chunk = text[sent]
        if queued:
            # 64 KiB of UTF-8 per request, without splitting a character. RichEdit gets one replacement
            # per request: keep CRLF in one edit.
            chunk = text[sent:sent + 65536].encode()[:65536].decode(errors="ignore")
            if chunk[-1] == "\r" and text[sent + len(chunk):][:1] == "\n":
                chunk = chunk[:-1]
        request = str(uuid.uuid4())
        try:
            code, output = guest.run(f"TEXTINPUT {request} {b64(chunk)}" + (" S" if queued else ""), label="TEXTINPUT " + request)
        except OPERATION_ERRORS as error:
            # Readiness errors can suggest retrying the whole command, duplicating the prefix.
            return failed(options, ControlError(stopped("Text stopped")) if sent else error, confirmedCodepoints=sent)
        if code:
            return report(options, code, output=f"{stopped('Text stopped')}\n{output}", confirmedCodepoints=sent)
        answer = output.split()
        if queued and answer == ["BVTEXT_UNSUPPORTED", request]:
            queued = False  # Positively no text dispatched. Older agents take one character per receipt.
            continue
        if answer[:2] != ["BVTEXT_DISPATCHED" if queued else "BVINPUT_INSERTED", request]:
            return report(options, 1, error=stopped("Invalid text receipt"), confirmedCodepoints=sent)
        sent += len(chunk)
    return report(options, 0, output=f"BVCLI_TEXT accepted_codepoints={sent} (guest input/window dispatch receipts)",
                  confirmedCodepoints=sent)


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
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--bridgevm", default="/Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm")
    result.add_argument("--library", action=SingleOption, help="Native app library (absolute path)")
    result.add_argument("--timeout", type=float, default=40, help="Guest readiness or reply deadline in seconds (default: 40)")
    commands = result.add_subparsers(dest="command", required=True)
    for name in NATIVE_COMMANDS:
        # Take everything after the name as it is, including --json and --help.
        command = commands.add_parser(name, help="Delegate to bridgevm app " + name, add_help=False, prefix_chars="\0")
        command.add_argument("operands", nargs=argparse.REMAINDER)

    def guest_command(name, **kwargs):
        command = commands.add_parser(name, **kwargs)
        command.add_argument("vm", type=vm_id, help="Exact running own-HVF VM ID")
        command.add_argument("--json", action="store_true", help="Print one bridgevm.vmctl.v1 result")
        return command

    description = "Wait for Guest Tools to start its command service using only app status."
    guest_command("wait-guest", help=description, description=description)
    state = "Also list the windows and the front window's controls, read afterwards"
    windows_command = guest_command("windows", help="List guest windows and their bounds in Windows pixels")
    windows_command.add_argument("--state", action="store_true", help="Also list the front window's controls")
    windows_command.add_argument("--window", metavar="HWND:PID", help="With --state, list this window's controls instead")
    waiting = windows_command.add_mutually_exclusive_group()
    waiting.add_argument("--wait-title", metavar="TEXT", help="Wait for a window whose title contains TEXT, in any case")
    waiting.add_argument("--wait-closed", metavar="HWND:PID", help="Wait until this window is no longer listed")
    put = guest_command("put-file", help="Copy one Mac file to the user's desktop in the VM, never replacing a file there")
    put.add_argument("file", type=Path, help="File on this Mac")
    put.add_argument("--name", help="Name to use in the VM (default: the Mac file's name)")
    get = guest_command("get-file", help="Copy one file from the VM to this Mac")
    get.add_argument("path", help=r"Full path in the VM, e.g. C:\Users\Public\Documents\result.txt or /home/me/result.txt")
    get.add_argument("output", type=Path, help="New file on this Mac (never overwritten)")
    guest_command("focus-window", help="Request focus for a listed Windows app window and check the result").add_argument(
        "target", metavar="HWND:PID", help="Copy the handle and process ID pair from windows")
    guest_command("controls", help="List a window's visible controls: type, name, state, bounds and value").add_argument(
        "target", metavar="HWND:PID", help="Handle and process ID pair from windows")
    press = guest_command("press-control", help="Press one control once by its type and exact name")
    field = guest_command("set-field", help="Replace the text of one field once by its type and exact name, never a password field")
    for command in (press, field):
        command.add_argument("target", metavar="HWND:PID", help="Handle and process ID pair from windows")
        command.add_argument("type", help="Type from controls, e.g. button or edit")
        command.add_argument("name", help='Exact name from controls ("" for a control without one)')
        command.add_argument("--id", metavar="AUTOMATION_ID", help="Also require this automationId, if several share the name")
        command.add_argument("--state", action="store_true", help=state)
    source = field.add_mutually_exclusive_group(required=True)
    source.add_argument("value", nargs="?", help='New text ("" clears the field)')
    source.add_argument("--stdin", action="store_true", help="Read the new text as UTF-8 through EOF")
    guest_command("apps", help="List Windows Start menu apps and IDs")
    guest_command("launch-app", help="Request a Windows Start menu app").add_argument(
        "app", metavar="NAME_OR_ID", help="Its name in the Start menu, or its exact ID from apps")
    guest_command("exec").add_argument("--file", type=Path, help="PowerShell source; otherwise read stdin")
    guest_command("input-capabilities", help="Show reported Guest Tools input support without sending input")
    guest_command("caret", help="Query the Windows user desktop's text caret rectangle without reading text")
    guest_command("key", help="Send a named key or shortcut, not literal text", description=(
        "Use lowercase names and modifiers in win, ctrl, alt, shift order. For literal digits, letters or "
        "punctuation use text, e.g. vmctl.py text MY_VM 7. Prefer one shortcut to a hold. If keyHold is "
        "supported, pair down:ctrl with up:ctrl. Check Windows before retrying uncertain input."
    )).add_argument("value", help="e.g. enter, ctrl+7, ctrl+shift+left, win+r")
    source = guest_command("text", help="Send literal Unicode text, including single digits", description=(
        "Send text to the focused control, not physical keystrokes. Use key for shortcuts. "
        "confirmedCodepoints counts guest receipts, not visible text. Check Windows before retrying."
    )).add_mutually_exclusive_group(required=True)
    source.add_argument("value", nargs="?", help="Unicode text (no clipboard use)")
    source.add_argument("--stdin", action="store_true", help="Read UTF-8 text through EOF, keeping line endings")
    pointer = guest_command("pointer")
    pointer.add_argument("value", help="e.g. click:16000x16000 or doubleclick:16000x16000; default coordinates 0..32767. "
                         "drag:X1xY1,X2xY2 requires --pixels, --expect-run and updated Guest Tools. "
                         "Double-click requires updated Guest Tools. The first click may change the target.")
    pointer.add_argument("--expect-run", help="Require the runRef from screenshot --with-run-ref before sending input")
    pointer.add_argument("--expect-window", metavar="HWND:PID:X,Y,WIDTH,HEIGHT", action=SingleOption,
                         help="Recheck the window, bounds and hit target with --pixels and --expect-run (updated Guest Tools)")
    pointer.add_argument("--pixels", metavar="WIDTHxHEIGHT",
                         help="Move or click at a zero-based pixel from the top left of the uncropped primary 2D frame. "
                              "Checks size, not freshness. Use only with a single primary display.")
    guest_command("resize").add_argument("value", help="WidthxHeight, e.g. 2560x1600")
    description = "Read the last published 2D frame size without reading pixels. The frame may be stale."
    guest_command("frame-size", help=description, description=description)
    screenshot = guest_command("screenshot")
    screenshot.add_argument("output", type=Path, help="New PNG path (never overwritten)")
    screenshot.add_argument("--with-run-ref", action="store_true", help="Include an opaque runRef for pointer --expect-run")
    change = screenshot.add_mutually_exclusive_group()
    change.add_argument("--with-change-ref", action="store_true", help="Include a changeRef for a full frame or fixed crop")
    change.add_argument("--after-change", metavar="REF", action=SingleOption,
                        help="Wait for different RGB pixels in the same region; use a previous changeRef")
    region = screenshot.add_mutually_exclusive_group()
    region.add_argument("--window", metavar="HWND:PID", action=SingleOption,
                        help="Crop a foreground app on a single primary display (requires Guest Tools; includes overlays)")
    region.add_argument("--crop", metavar="X,Y,WIDTH,HEIGHT",
                        help="Exact rectangle in framebuffer pixels from the top left (no clipping)")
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
        message = "A file with this name already exists. Choose a new path."
    elif isinstance(error, OSError):
        message = "Could not access BridgeVM or a required file. Check the VM, paths and permissions."
    else:
        message = "Invalid input or BridgeVM response. Check the VM before retrying."
    return report(options, 1, error=message, **fields)


COMMANDS = {"exec": exec_script, "apps": list_apps, "launch-app": launch_app, "windows": list_windows,
            "focus-window": focus, "controls": controls, "press-control": press_control,
            "set-field": set_field, "input-capabilities": input_capabilities, "caret": caret,
            "key": key, "text": send_text, "pointer": pointer, "resize": resize, "frame-size": frame_size,
            "screenshot": screenshot, "put-file": put_file, "get-file": get_file}


def main(argv=None):
    options = parser().parse_args(argv)
    if options.command in NATIVE_COMMANDS:
        return subprocess.run(native(options, options.command, *options.operands)).returncode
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
            return report(options, 1, error=UNCERTAIN[options.command],
                          **({"requested": None} if options.command in REQUESTS else {}))
        return failed(options, error)
    finally:
        if guest:
            guest.log.close()


if __name__ == "__main__":
    sys.exit(main())
