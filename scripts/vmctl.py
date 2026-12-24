#!/usr/bin/env python3
"""Developer CLI for the installed app and its own-HVF guest agent (stdlib only)."""
from __future__ import annotations

import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import unicodedata
import uuid

from vmctl_frame import CropError, NoChange, capture, dimensions
from vmctl_windows import WindowError, focus_window, guest_restarted, parse_buttons, track_session, window_target, windows


NO_VM = ("doctor", "list")
COMMAND_KEY_MODES = ("mac", "windows")
STARTUP_RESOLUTIONS = ("auto", "1024x768", "1280x800", "1440x900", "1680x1050", "1920x1080", "1920x1200",
                       "2560x1440", "2560x1600")
TOGGLES = {"set-network": "--network", "set-durable-disk-writes": "--durable-disk-writes",
           "set-auto-start": "--auto-start", "set-retina": "--retina", "set-hardware-cursor": "--hardware-cursor"}
NATIVE_COMMANDS = NO_VM + ("inspect", "settings", "snapshot-list", "readiness", "status", "install-status",
                           "start", "pause", "resume", "suspend", "stop", "set-resources", "set-resolution",
                           "set-command-key", *TOGGLES)


def private_diagnostics(options):
    # Keep native diagnostics private even in plain text mode for these commands.
    return getattr(options, "json", False) or getattr(options, "command", None) in (
        "frame-size", "apps", "launch-app", "windows", "focus-window", "controls", "input-capabilities", "caret")


class ControlError(Exception):
    """User-facing diagnostic. In JSON mode never include raw input, paths or subprocess output."""


OPERATION_ERRORS = (ControlError, OSError, ValueError, LookupError, TypeError, AttributeError, subprocess.TimeoutExpired)


def native(options, command, *operands, query=False, timeout=None):
    args = [options.bridgevm, "app", command, *operands]
    if options.library is not None:  # Forward even an empty path for rejection, never select the default.
        args += ["--library", options.library]
    if not query:
        return subprocess.run(args, capture_output=False, text=True, check=False).returncode
    result = subprocess.run([*args, "--json"], capture_output=True, text=True, check=False, timeout=timeout)
    if result.returncode:
        if private_diagnostics(options):
            # Don't expose native diagnostics or run a second query for a machine-readable failure.
            raise ControlError(f"BridgeVM {command} failed. Check the VM ID and that BridgeVM is open.")
        # A failed --json query puts its sentence on stderr, or only JSON on stdout (status: the
        # whole report); the plain command says what happened in words.
        if result.stderr.strip():
            raise ControlError(result.stderr.strip())
        if timeout is not None:  # Don't start another query for diagnostics during a bounded wait.
            raise ControlError(f"Could not check the VM. Run vmctl.py status {options.vm} for details.")
        plain = subprocess.run(args, capture_output=True, text=True, check=False)
        raise ControlError((plain.stderr.strip() or plain.stdout.strip()) or f"bridgevm app {command} failed.")
    return json.loads(result.stdout)


def owned_session(options, *, timeout=None):
    value = native(options, "status", options.vm, query=True, timeout=timeout)
    sessions = [s for s in value["sessions"] if s["ownership"] == "owned"]
    if len(sessions) != 1 or sessions[0].get("configurationMatch") != "same":
        if private_diagnostics(options):
            raise ControlError("The VM isn't running in BridgeVM or its settings changed. Check its status.")
        raise ControlError(f"{options.vm} isn't running in BridgeVM, or runs with settings changed since "
                           f"it started. Start it with: vmctl.py start {options.vm}")
    session = sessions[0]
    process = session.get("ownedProcess") or {}
    app, token, pid = value.get("appInstanceID"), process.get("token"), process.get("processID")
    if not app or not token or type(pid) is not int or not 0 < pid < 2**31:
        raise ControlError("BridgeVM did not identify a running VM. Check its status.")
    os.kill(pid, 0)
    return (app, token, pid), session


def guest_ready(session, *, require_service=False):
    if session.get("suspending"):
        raise ControlError("Windows is being suspended. Wait for the VM to stop, then use Start to continue it.")
    if session.get("paused"):
        raise ControlError("Windows is paused. Choose Resume in BridgeVM before sending guest commands.")
    if session.get("connectionState") != "connected":
        return False
    # Existing commands also support older apps that only report the connection.
    started = session.get("guestServiceStarted")
    if require_service and not isinstance(started, bool):
        raise ControlError("This app doesn't report Guest Tools service startup. Update BridgeVM to use wait-guest.")
    return started is not False


def wait_guest(options):
    deadline = time.monotonic() + options.timeout
    identity = None
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            current, session = owned_session(options, timeout=remaining)
        except subprocess.TimeoutExpired:
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        if identity is None:
            identity = current
        elif current != identity:
            raise ControlError("BridgeVM app or VM run changed. Check its status before trying again.")
        if (session.get("connectionState") not in ("booting", "connected") or session.get("pendingStart")
                or (session.get("lastOwnedExit") or {}).get("process") == session["ownedProcess"]):
            raise ControlError("The VM is no longer booting or running. Check its status in BridgeVM.")
        if guest_ready(session, require_service=True):
            return report(options, 0, output="Guest Tools command service started.")
        time.sleep(min(0.5, remaining))
    raise ControlError("Timed out waiting for the Guest Tools command service. Check Windows in BridgeVM.")


class Guest:
    deadline = None
    capability_header = None

    def __init__(self, options):
        self.options = options
        if (getattr(options, "command", None) in ("focus-window", "controls", "caret")
                or getattr(options, "window", None) is not None or getattr(options, "expect_window", None) is not None
                or (getattr(options, "value", None) or "").startswith("drag:")):
            self.deadline = time.monotonic() + options.timeout
        if (getattr(options, "command", None) == "frame-size" or getattr(options, "with_change_ref", False)
                or getattr(options, "after_change", None) is not None):
            self.deadline = time.monotonic() + options.timeout
        self.identity = self.current()
        inventory = native(options, "inspect", options.vm, query=True, timeout=self.remaining())
        records = inventory["records"]
        if len(records) != 1 or records[0]["backendKind"] != "hvf-engine":
            raise ControlError("Select one saved own-HVF VM ID from list.")
        self.bundle = Path(records[0]["bundlePath"])
        self.evidence = self.bundle / "logs/hvf"
        self.check()

    def remaining(self):
        if self.deadline is None:
            return None
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise ControlError("The operation timed out. Check Windows before trying again.")
        return left

    def run_reference(self, log, offset):
        # Bind the capture to this VM process and log without disclosing ownership tokens.
        info = os.fstat(log.fileno())
        fields = [self.options.vm, *self.identity, info.st_dev, info.st_ino, offset]
        return f"{offset:x}." + hashlib.sha256(json.dumps(fields).encode()).hexdigest()

    def check_reference(self, log, reference):
        # A guest reset or Tools restart can occur without replacing the host process.
        match = re.fullmatch(r"([0-9a-f]{1,16})[.][0-9a-f]{64}", reference)
        offset = int(match[1], 16) if match else -1
        if offset < 0 or self.run_reference(log, offset) != reference or offset > log.tell():
            raise ControlError("VM run changed. Take a new screenshot before sending input.")
        if log.tell() - offset > 8 * 1024 * 1024:
            raise ControlError("Too much activity since capture. Take a new screenshot before sending input.")
        log.seek(offset)
        lines = log.read(8 * 1024 * 1024 + 1)
        if len(lines) > 8 * 1024 * 1024 or any(guest_restarted(line) for line in lines.splitlines()):
            raise ControlError("Windows or Guest Tools may have restarted. Take a new screenshot before sending input.")
        log.seek(offset + lines.rfind(b"\n") + 1)  # Keep a split restart record visible through the reply.

    def current(self, *, after_reply=False):
        identity, session = owned_session(self.options, timeout=self.remaining())
        # Advanced Controls can change the live files without changing the saved registration.
        if session.get("standardAutomationPaths") is False:
            raise ControlError("This run uses custom paths. Use the VM window or start with the saved paths for automation.")
        if self.options.command == "controls":
            if (session.get("pendingStart") or not guest_ready(session, require_service=True)
                    or (session.get("lastOwnedExit") or {}).get("process") == session["ownedProcess"]):
                raise ControlError("Check VM status and wait for Guest Tools before listing buttons.")
            return identity
        # A queued command could run much later on Resume. Keep accepting already completed replies.
        host_capture = self.options.command == "screenshot" and getattr(self.options, "window", None) is None
        if self.options.command == "frame-size":
            if session.get("standardAutomationPaths") is not True:
                raise ControlError("Use an updated BridgeVM app with the saved paths to check the frame size.")
            # Like a host-only screenshot, a published size doesn't require Guest Tools or Resume.
            if (session.get("pendingStart") or session.get("connectionState") == "stopped"
                    or (session.get("lastOwnedExit") or {}).get("process") == session["ownedProcess"]):
                raise ControlError("Check that the VM is running in BridgeVM.")
            return identity
        if self.options.command == "caret":
            # Unlike an action receipt, a position is not useful after disconnect or pause.
            if (not guest_ready(session, require_service=True) or session.get("pendingStart")
                    or (session.get("lastOwnedExit") or {}).get("process") == session["ownedProcess"]):
                raise ControlError("Check that Windows is running and Guest Tools has started in the current app.")
        elif not after_reply and not host_capture and not guest_ready(session):
            raise ControlError("Wait for Guest Tools to start in Windows, then try the command again.")
        return identity

    def check(self, *, after_reply=False):
        if self.current(after_reply=after_reply) != self.identity:
            raise ControlError("VM run changed; command was not retried.")

    def check_continuation(self, log, path):
        # A new Guest Tools session can start without changing the VM run token.
        previous, offset = self.previous_reply
        current = os.fstat(log.fileno())
        if (not os.path.samestat(previous, current) or not os.path.samestat(current, path.lstat())
                or current.st_size < offset):
            raise ControlError("Run log changed since the previous reply. Check VM status.")
        log.seek(offset)
        gap = log.read(8 * 1024 * 1024 + 1)
        if len(gap) > 8 * 1024 * 1024 or log.tell() < current.st_size:
            raise ControlError("Could not verify the guest session since the previous reply. Check VM status.")
        check_guest_restart(gap)
        if self.capability_header is not None:
            self.check_caret_tail(gap)
        # Keep a partial record visible if its newline arrives after submission.
        log.seek(offset + gap.rfind(b"\n") + 1)
        return gap

    def run(self, command, timeout=None, vmm=False, expected=None, frame_size=None, expect_run=None):
        # Each call has its own write boundary: a completed list is not a submitted launch.
        self.command_written = False
        encoded = (command + "\n").encode()
        if len(encoded) > 87435:
            raise ControlError("Command exceeds guest control line limit.")
        log_path = self.evidence / "run.log"
        with regular(log_path, os.O_RDONLY) as log:
            # Only replies produced after this invocation may satisfy the request.
            end = log.seek(0, os.SEEK_END)
            if command.startswith("INPUTCAPS ") and getattr(self.options, "command", None) == "caret":
                # Don't lose a split restart record at the start of negotiation.
                start = log.seek(max(0, end - 4096))
                log.seek(start + log.read(end - start).rfind(b"\n") + 1)
            self.check()
            if frame_size is not None:
                # Check after the native status call: a resize can finish while it runs.
                with regular(self.evidence / "display.fb", os.O_RDONLY) as source:
                    if dimensions(source, min(self.remaining() or self.options.timeout, 5)) != frame_size:
                        raise ControlError("Framebuffer size changed. Take a new screenshot before sending input.")
            if expect_run is not None:
                log.seek(0, os.SEEK_END)
                if not os.path.samestat(os.fstat(log.fileno()), log_path.lstat()):
                    raise ControlError("Run log changed. Take a new screenshot before sending input.")
                self.check_reference(log, expect_run)
            control = self.evidence / "input.ctl" if vmm else self.bundle / "metadata/hvf.ctl"
            with regular(control, os.O_WRONLY | os.O_APPEND) as ctl:
                if vmm:
                    # The app seeks before writing, and the VMM can truncate the file under this lock.
                    try:
                        fcntl.flock(ctl, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        raise ControlError("The VM input channel is busy. Try resizing again.") from None
                if command.startswith(("STARTAPP ", "TEXTINPUT ", "CARET ", "PING BVCONTROLS1 ")):
                    self.check_continuation(log, log_path)
                if self.deadline is not None:
                    timeout = self.remaining()  # Never submit a click after the inventory used up the deadline.
                written = os.write(ctl.fileno(), encoded)
                self.command_written = written > 0
                if written != len(encoded):
                    raise ControlError("Incomplete control write; command was not retried.")
            reply = self.reply(log, log_path, expected or command, timeout,
                              pixel_input=frame_size is not None or expect_run is not None)
            if command.startswith(("STARTAPPS ", "INPUTCAPS ", "TEXTINPUT ")):
                self.previous_reply = os.fstat(log.fileno()), log.tell()
            return reply

    def check_caret_tail(self, data):
        if self.capability_header and self.capability_header.search(data):
            raise ControlError("Conflicting input capability replies. Check Guest Tools.")
        # Don't submit or accept a position across an unfinished restart or reply.
        pending = data.rpartition(b"\n")[2]
        if pending and any(tag.startswith(pending) or pending.startswith(tag)
                           for tag in (b"BVAGENT ", b"PSCI SYSTEM_RESET:", b"stop: PSCI 0x84000009")):
            raise ControlError("Incomplete host record during the caret query. Check Guest Tools.")

    def check_caret_reply(self, log, path, result, match, finish):
        # Status can take long enough for a split restart or another frame to arrive.
        current = path.lstat()
        extra = current.st_size - log.tell()
        if not os.path.samestat(current, os.fstat(log.fileno())) or extra < 0:
            raise ControlError("Run log changed during the caret query. Check VM status.")
        if len(result) + extra > 8 * 1024 * 1024:
            raise ControlError("Could not verify the caret reply. Check Guest Tools.")
        result += log.read(extra)
        if (log.tell() != current.st_size or match.group(1) != b"0" or b"\nBVAGENT " in result[match.end() - 1:finish]
                or match.re.search(result, match.end() - 1)):
            raise ControlError("Could not confirm a single caret query reply. Check Guest Tools.")
        check_guest_restart(result)
        self.check_caret_tail(result)
        self.remaining()
        return result

    def reply(self, log, path, command, timeout=None, *, pixel_input=False):
        deadline = time.monotonic() + (self.options.timeout if timeout is None else timeout)
        result = b""
        if command.split(" ", 1)[0] in ("KEYINPUT", "TEXTINPUT", "POINTERINPUT"):
            command = " ".join(command.split(" ")[:2])  # relay redacts the input payload
        start = re.compile(rb"(?:^|\n)BVAGENT CMD " + re.escape(command.encode()) + rb" exit=(-?\d+)\r?\n")
        end = b"\nBVAGENT END " + command.encode()
        query = getattr(self.options, "command", None)
        continuation = command.startswith(("STARTAPPS ", "INPUTCAPS ", "TEXTINPUT ", "CARET "))
        controls = command.startswith("PING BVCONTROLS1 ")
        legacy_pong = b"BVAGENT " + command.encode() + b" -> PONG" if controls else None
        # The VMM does not ask Windows for a mode it cannot advertise.
        refusal = None
        if command.startswith("DISPLAYMODE "):
            size = command.removeprefix("DISPLAYMODE ").replace(" ", "x")
            line = f"live input rejected: kind=resize {size} (no-gpu/out-of-range)"
            refusal = re.compile(rb"^" + re.escape(line.encode()) + rb"\r?\n", re.M)
        while time.monotonic() < deadline:
            os.kill(self.identity[2], 0)
            if os.fstat(log.fileno()).st_ino != path.stat().st_ino:
                raise ControlError("Run log replaced; command was not retried.")
            chunk = log.read(65536)
            result += chunk
            if chunk and (pixel_input or continuation or controls or command.startswith("STARTAPP ")):
                check_guest_restart(result)
            if chunk and refusal and refusal.search(result):
                self.check(after_reply=True)
                raise ControlError("BridgeVM rejected this display size. Check the guest display driver and size, "
                                   "or save a startup resolution while Windows is shut down.")
            if chunk and controls and legacy_pong in result.splitlines():
                raise ControlError("Update BridgeVM and Guest Tools to list buttons.")
            match = start.search(result)
            if match:
                finish = result.find(end + b"\n", match.end())
                if finish < 0:
                    finish = result.find(end + b"\r\n", match.end())
                if finish >= 0:
                    if query == "input-capabilities" and start.search(result, match.end() - 1):
                        raise ControlError("Conflicting input capability replies. Check Guest Tools.")
                    self.check(after_reply=True)
                    if query == "caret":
                        result = self.check_caret_reply(log, path, result, match, finish)
                        if command.startswith("INPUTCAPS "):
                            self.capability_header = start
                    if continuation:
                        # The next read must include a partial restart record after END.
                        log.seek(result.rfind(b"\n") + 1 - len(result), os.SEEK_CUR)
                    if controls and match[1] not in (b"0", b"1", b"255"):
                        raise ControlError("Invalid button reply. Check Guest Tools.")
                    output = result[match.end():finish].decode("utf-8", "replace")
                    return int(match.group(1)), "\n".join(map(guest_line, output.split("\n")))
            if len(result) > 8 * 1024 * 1024:
                raise ControlError("Guest reply exceeded 8 MiB; command was not retried.")
            if len(chunk) < 65536:  # caught up with the log; more already there is read at once
                time.sleep(0.05)
        raise ControlError("Timed out waiting for guest reply; command may still run. It was not retried.")


def check_guest_restart(data):
    if any(guest_restarted(line.removesuffix(b"\r")) for line in data.split(b"\n")[:-1]):
        raise ControlError("Windows or Guest Tools restarted during the request. Check Windows before trying again.")


def guest_line(line):
    """A line of guest output as the guest printed it: the probe prints each after `| ` (guest_text.rs
    guest_lines), so none can end the reply or pass for a host record; an older probe prints it bare."""
    return line[2:] if line.startswith("| ") else line


def regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(fd)
        raise ControlError("Expected an account-owned regular control/evidence file.")
    return os.fdopen(fd, "rb" if flags == os.O_RDONLY else "ab", buffering=0)


def powershell(script):
    # A unique comment correlates the reply without running code before the user's script.
    payload = ("# vmctl " + str(uuid.uuid4()) + "\n" + script).encode("utf-16-le")
    command = "powershell.exe -NoProfile -NonInteractive -EncodedCommand " + base64.b64encode(payload).decode()
    if len(command) > 8157:  # cmd.exe /c wrapper leaves this much of Windows' 8191-character limit
        raise ControlError("PowerShell source exceeds the guest cmd.exe limit; place a larger script in the shared folder and invoke its guest path.")
    return command


def valid_app_id(value):
    # Test-BvStartAppId in bvagent.ps1: registered IDs and known-folder paths, not shell arguments.
    return (0 < len(value.encode("utf-16-le")) <= 2048 and value == value.strip(" \\")
            and ".." not in value and "\\\\" not in value
            and all(c in " ._+()[]{}~#@!\\-" or unicodedata.category(c)[0] in "LMN" for c in value))


def start_apps(output):
    # The agent sends at most 2,000 base64(name)|base64(AppID) rows in 512 KiB.
    if len(output.encode("utf-8")) > 512 * 1024:
        raise ControlError("Windows returned an oversized app list.")
    apps, seen = [], set()
    for row in output.splitlines():
        if len(row) > 8192 or row.count("|") != 1:
            continue
        try:
            name, app_id = (base64.b64decode(field, validate=True).decode("utf-8") for field in row.split("|"))
        except ValueError:
            continue
        name = "".join(c for c in name if unicodedata.category(c) not in ("Cc", "Cf", "Cn", "Zl", "Zp")).strip()
        if not name or len(name.encode("utf-16-le")) > 512 or not valid_app_id(app_id) or app_id.lower() in seen:
            continue
        seen.add(app_id.lower())
        apps.append({"id": app_id, "name": name})
        if len(apps) == 2000:
            break
    if not apps and output.strip():
        raise ControlError("Windows returned an invalid app list. Check Guest Tools.")
    return apps


UNSUPPORTED_APPS = "This version of Guest Tools does not support Windows app requests. Update Guest Tools."
UNKNOWN_LAUNCH = "Could not confirm the launch request. Check Windows before retrying."


def app_command(guest, options):
    deadline = time.monotonic() + options.timeout
    code, output = guest.run("STARTAPPS " + str(uuid.uuid4()))
    if code:
        message = UNSUPPORTED_APPS if code == 255 else "Windows could not list Start menu apps. Check Guest Tools."
        return report(options, code, error=message)
    apps = start_apps(output)
    if options.command == "apps":
        summary = f"Windows Start menu apps: {len(apps)}"
        if not options.json:
            summary += "".join(f"\n{app['id']}\t{app['name']}" for app in apps)
        return report(options, 0, output=summary, apps=apps)

    if not any(app["id"] == options.app_id for app in apps):
        raise ControlError("Choose an exact app ID from the current Windows app list.")
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise ControlError("Timed out listing Windows apps. No launch was sent.")
    # The relay keeps the UUID in the receipt but strips it on the wire. Never retry untagged.
    command = "STARTAPP " + base64.b64encode(options.app_id.encode()).decode() + " " + str(uuid.uuid4())
    try:
        code, output = guest.run(command, timeout=remaining)
    except OPERATION_ERRORS:
        if not guest.command_written:
            raise
        return report(options, 1, error=UNKNOWN_LAUNCH, requested=None)
    receipt = output.removesuffix("\n").removesuffix("\r")
    if code == 0 and receipt == "BVSTARTAPP ok":
        return report(options, 0, output="Windows app launch requested.", requested=True)
    if code == 255:
        return report(options, code, error=UNSUPPORTED_APPS)
    if code == 1 and receipt in ("BVSTARTAPP refused", "BVSTARTAPP failed"):
        return report(options, code, error="Windows did not accept the launch request. Check the Start menu.")
    return report(options, code or 1, error=UNKNOWN_LAUNCH, requested=None)


# Exact optional markers from HvfInputCapabilityReceipt. Never return guest-provided names.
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
    "caret": "BVINPUT_TEXT {} CARET",
    "queuedTextDispatch": "BVINPUT_TEXT {} QUEUED_DISPATCH",
    "drag": "BVINPUT_POINTER {} DRAG",
}


def input_flags(request, output):
    # v3 requires all three encodings and a single 64 KiB limit. Ignore extra keywords,
    # but not contradictory limits or repeated core markers. Only later markers grant flags.
    core = False
    header = "BVINPUT_CAPS " + request
    known = {marker.format(request): name for name, marker in INPUT_FLAGS.items()}
    flags = dict.fromkeys(INPUT_FLAGS, False)
    invalid = "Invalid input capability reply. Check Guest Tools."
    for raw in output.split("\n"):
        line = raw.removesuffix("\r")
        if line == header or line.startswith(header + " "):
            if core or len(line.encode()) > 512:
                raise ControlError(invalid)
            fields = [field for field in line[len(header):].split(" ") if field]
            if (not fields or fields[0] != "3"
                    or any(fields.count(verb) != 1 for verb in ("TEXTINPUT", "KEYINPUT", "POINTERINPUT"))
                    or [field for field in fields[1:] if field.lstrip("+-").isdecimal()] != ["65536"]):
                raise ControlError(invalid)
            core = True
        elif line.partition(" ")[0] == "BVINPUT_CAPS_FAILED":
            raise ControlError(invalid)
        elif core and line in known:
            flags[known[line]] = True
    if not core:
        raise ControlError(invalid)
    return flags


def input_capabilities(guest, options):
    request = str(uuid.uuid4())
    code, output = guest.run("INPUTCAPS " + request)
    if code:
        return report(options, code, error="Windows could not report input capabilities. Check or update Guest Tools.")
    flags = input_flags(request, output)
    capabilities = dict(version=3, actions=["text", "key", "pointer"], maxPayloadBytes=65536, flags=flags)
    summary = "Guest Tools reports input v3: text, key, pointer (65536 bytes per request)."
    if not options.json:
        summary += "\nReported extensions: " + (", ".join(name for name in flags if flags[name]) or "none")
    return report(options, 0, output=summary, inputCapabilities=capabilities)


def caret(guest, options):
    request = str(uuid.uuid4())
    code, output = guest.run("INPUTCAPS " + request)
    if code or not input_flags(request, output)["caret"]:
        raise ControlError("Guest Tools did not report caret support. Check or update Guest Tools.")
    code, output = guest.run("CARET " + str(uuid.uuid4()))
    invalid = "Invalid caret reply. Check Guest Tools."
    line = output.removesuffix("\r")
    if code:
        raise ControlError(invalid)
    if line == "BVCARET none":
        return report(options, 0, output="Guest Tools reported no caret.", caret=None)
    # HvfGuestCaret.parse: physical virtual-desktop pixels, including zero-width carets.
    match = re.fullmatch(r"BVCARET ([0-9]{1,5}) ([0-9]{1,5}) ([0-9]{1,5}) ([0-9]{1,5})", line)
    if not match:
        raise ControlError(invalid)
    x, y, width, height = map(int, match.groups())
    if max(x, y, width, height) > 16384 or not height:
        raise ControlError(invalid)
    return report(options, 0, output=f"Guest caret: {width}x{height} at {x},{y} (Windows pixels).",
                  caret=dict(x=x, y=y, width=width, height=height))


def input_command(verb, value):
    return verb + " " + str(uuid.uuid4()) + " " + base64.b64encode(value.encode()).decode()


def window_bounds(guest, target):
    """Observe a foreground app window, not a guarantee that nothing covers it."""
    if not re.fullmatch(r"[1-9][0-9]{0,19}:[1-9][0-9]{0,9}", target):
        raise ControlError("Use HWND:PID from windows --json.")
    hwnd, pid = target.split(":")
    foreground = [w for w in windows(guest, deadline=guest.deadline) if w["foreground"]]
    if len(foreground) == 1:
        w = foreground[0]
        if (w["hwnd"] == hwnd and w["pid"] == int(pid) and not w["minimized"] and not w["popup"]
                and not w["taskbar"] and w["x"] >= 0 and w["y"] >= 0):
            return w["x"], w["y"], w["width"], w["height"]
    raise ControlError("Check the foreground window, its process and its position in Windows.")


def controls(options):
    hwnd, pid = window_target(options.target)
    guest = Guest(options)
    path = guest.evidence / "run.log"
    with regular(path, os.O_RDONLY) as log:
        track_session(guest, log)
        bounds = window_bounds(guest, options.target)
        x, y, width, height = bounds
        if x + width > 16384 or y + height > 16384:
            raise ControlError("Keep the foreground window on a single primary display.")
        # Older relays forward PING rather than treating a new verb as a shell command.
        request = f"BVCONTROLS1 {uuid.uuid4()} {hwnd} {pid}"
        code, payload = guest.run("PING " + request)
        if code == 255:
            raise ControlError("Update BridgeVM and Guest Tools to list buttons.")
        if code:
            raise ControlError("Could not list buttons. Check the foreground window, Guest Tools and desktop button observer.")
        buttons = parse_buttons(payload, request, bounds)
        guest.check_continuation(log, path)
        if window_bounds(guest, options.target) != bounds:
            raise ControlError("The window moved or resized. Check the foreground window again.")
        # Recheck the entire observation, including later log chunks and the final WINLIST.
        records = guest.check_continuation(log, path).splitlines()
        label = b"BVAGENT CMD PING " + request.encode() + b" exit="
        if sum(line.startswith(label) for line in records) != 1:
            raise ControlError("Missing or conflicting button replies. Check Guest Tools.")
        guest.remaining()
    window = dict(hwnd=hwnd, pid=pid, x=x, y=y, width=width, height=height)
    summary = f"Windows buttons: {len(buttons)}"
    if not options.json:
        summary += "".join(f"\n{b['width']}x{b['height']} at {b['x']},{b['y']}\t{b['name']!r}\t{b['automationId']!r}"
                           for b in buttons)
    return report(options, 0, output=summary, window=window, buttons=buttons)


def change_capture(guest, options, crop):
    """A fixed 2D region on one framebuffer and VM run. Never write guest commands."""
    if options.output.exists():
        raise ControlError("The screenshot file already exists. Choose a new path.")
    path = guest.evidence / "display.fb"
    log_path = guest.evidence / "run.log"
    previous = options.after_change
    if options.window is not None or (previous is not None and crop is not None):
        raise ControlError("Start with a fixed crop or full frame, then use --after-change without a region.")
    with regular(path, os.O_RDONLY) as source, regular(log_path, os.O_RDONLY) as log:
        fb = os.fstat(source.fileno())

        def check():
            try:
                os.kill(guest.identity[2], 0)
            except ProcessLookupError:
                raise ControlError("The VM stopped. Check its status in BridgeVM.") from None
            if not os.path.samestat(fb, path.lstat()) or not os.path.samestat(os.fstat(log.fileno()), log_path.lstat()):
                raise ControlError("The framebuffer or run log changed. Take a new screenshot.")

        def context(run, size, area, digest):
            fields = [*guest.identity, fb.st_dev, fb.st_ino, run, size, area, digest]
            return hashlib.sha256(json.dumps(fields).encode()).hexdigest()

        end = log.seek(0, os.SEEK_END)
        start = log.seek(max(0, end - 4096))
        ref = guest.run_reference(log, start + log.read(end - start).rfind(b"\n") + 1)
        expected = digest = None
        if previous is not None:
            match = re.fullmatch(r"([0-9a-f]{1,16}[.][0-9a-f]{64}):([1-9][0-9]{0,4})x([1-9][0-9]{0,4}):"
                                 r"(full|[0-9]{1,5}(?:,[0-9]{1,5}){3}):([0-9a-f]{64}):([0-9a-f]{64})", previous)
            if not match:
                raise ControlError("Use changeRef from a previous screenshot of this VM.")
            old, w, h, region, identity, digest = match.groups()
            guest.check_reference(log, old)
            expected = int(w), int(h)
            crop = None if region == "full" else tuple(map(int, region.split(",")))
            if context(old, expected, crop, digest) != identity:
                raise ControlError("The framebuffer or region changed. Take a new screenshot.")
        # Keep even a one-pixel crop's digest specific to this private VM run.
        check()
        try:
            timeout = guest.remaining() if previous is not None else min(guest.remaining(), 5)
            png, meta = capture(source, timeout, crop=crop, include_digest=True,
                                after_digest=digest, expected_size=expected, check=check,
                                digest_prefix=json.dumps(guest.identity).encode())
        except NoChange:
            png = None
        guest.deadline = max(guest.deadline, time.monotonic() + 5)  # Check ownership even on an unchanged timeout.
        guest.check()
        check()
        if previous is not None:
            log.seek(0, os.SEEK_END)
            guest.check_reference(log, old)
        if png is None:
            return report(options, 1, changed=False, error="No RGB change observed before the deadline.")
        size = meta.get("sourceWidth", meta["width"]), meta.get("sourceHeight", meta["height"])
        region = "full" if crop is None else ",".join(map(str, crop))
        digest = meta.pop("rgbDigest")
        meta["changeRef"] = f"{ref}:{size[0]}x{size[1]}:{region}:{context(ref, size, crop, digest)}:{digest}"
        if options.with_run_ref:
            meta["runRef"] = ref
    with options.output.open("xb") as output:
        output.write(png)
    return report(options, 0, output=str(options.output), metadata=meta, **({"changed": True} if previous is not None else {}))


def report_frame_size(guest, options):
    path = guest.evidence / "display.fb"
    with regular(path, os.O_RDONLY) as source:
        opened = os.fstat(source.fileno())

        def published_size():
            try:
                size = dimensions(source, min(guest.remaining(), 5), require_published=True)
            except ValueError as error:
                raise ControlError("No complete 2D frame available. Check the VM and try again.") from error
            current = path.lstat()
            if not os.path.samestat(opened, current) or current.st_uid != os.getuid():
                raise ControlError("The framebuffer changed. Check the VM and try again.")
            return size

        published_size()
        guest.check()
        # The same file can be resized or become busy while native status runs.
        width, height = published_size()
        guest.remaining()
    return report(options, 0, metadata=dict(scope="last-published-2d-frame", width=width, height=height))


def pixel_pointer(value, size):
    if value.startswith("drag:"):
        ends = value.removeprefix("drag:").split(",")
        if len(ends) != 2 or ends[0] == ends[1]:
            raise ControlError("Use drag:XxY,XxY with two different pixels.")
        # Each end is a pixel like a click's.
        (start, frame), (end, _) = (pixel_pointer("move:" + place, size) for place in ends)
        return "drag" + start.removeprefix("move") + "," + end.partition("/")[2], frame
    match = re.fullmatch(r"(move|click|doubleclick|rightclick|middleclick):([0-9]{1,5})x([0-9]{1,5})", value)
    if not match or not re.fullmatch(r"[1-9][0-9]{0,4}x[1-9][0-9]{0,4}", size):
        raise ControlError("Use move, click, doubleclick, rightclick or middleclick with XxY and --pixels WIDTHxHEIGHT.")
    action, x, y = match.groups()
    x, y = int(x), int(y)
    width, height = map(int, size.split("x"))
    if max(width, height) > 16384 or x >= width or y >= height:
        raise ControlError("Invalid frame size or pixel outside the uncropped framebuffer.")
    # Aim at the center of each pixel before Guest Tools expands 0..32767 to SendInput units.
    point = f"{(2 * x + 1) * 16384 // width}x{(2 * y + 1) * 16384 // height}"
    return f"{action}:{size}/{point}", (width, height)


def input_event_count(verb, value):
    # Count only after Guest Tools accepts the action. BuildKey and BuildPointer in
    # bvagent-{key,pointer}-input.cs validate the grammar and insert one batch.
    if verb == "key":
        return (value.count("+") + 1) * (1 if value.startswith(("down:", "up:")) else 2)
    action, _, rest = value.partition(":")
    if action == "doubleclick":
        return 4
    payload, _, modifiers = rest.partition(":")
    count = 2 if action in ("click", "rightclick", "middleclick", "scroll") else 1
    if action == "scrollunits":  # One move, then one wheel event per nonzero axis.
        count += sum(axis != "0" for axis in payload.partition("@")[0].split(","))
    return count + 2 * len(modifiers)


DRAG_FAILURES = {
    "pointer-drag-held": "Windows may still hold the left button down. Check Windows before sending anything else; a click there releases it.",
    "pointer-drag-incomplete": "The drag stopped partway and the button was released there. Take a new screenshot to see what moved.",
    # Refused before the press, so these are certain.
    "pointer-input-display": "Nothing was dragged. Use a single primary display and take a new screenshot.",
    "pointer-input-window": "Nothing was dragged. Check for overlays and take a new screenshot of the window.",
}


def drag_result(options, code, receipts, request_id):
    if code == 0 and receipts == [["BVINPUT_INSERTED", request_id, "14"]]:
        return report(options, 0, insertedEvents=14, output="Guest Tools reports the press, moves and release inserted. "
                      "That is not proof the app handled a drag. Take a new screenshot.")
    known = None
    if len(receipts) == 1 and receipts[0][0] == "BVINPUT_FAILED":
        known = receipts[0][-1].strip('"')  # PowerShell quotes the module's reason after its own words.
    detail = DRAG_FAILURES.get(known, "Drag not confirmed; part of it may have happened. Check Windows and take a new screenshot.")
    return report(options, code or 1, error=detail + " The drag was not replayed.")


def input_receipts(output, request_id):
    markers = {"BVTEXT_DISPATCHED", "BVTEXT_UNSUPPORTED", "BVINPUT_INSERTED", "BVINPUT_FAILED"}
    receipts = []
    for line in output.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] in markers and fields[1] == request_id:
            receipts.append(fields)
    return receipts


def text_error(reason, confirmed):
    unit = "codepoint" if confirmed == 1 else "codepoints"
    return ControlError(f"{reason} after {confirmed} confirmed {unit} (guest receipts only). "
                        "Input may be partial or still pending; it was not replayed. Check Windows before retrying.")


def stdin_text():
    # Avoid universal newline conversion. A UTF-16 code unit takes at most three UTF-8 bytes.
    data = getattr(sys.stdin, "buffer", sys.stdin).read(3 * 65536 + 1)
    if len(data) > 3 * 65536:
        raise ControlError("Text must contain 1..65536 UTF-16 code units.")
    try:
        return data.decode("utf-8") if isinstance(data, bytes) else data
    except UnicodeDecodeError:
        raise ControlError("Supply UTF-8 text on stdin.") from None


def send_text(guest, text, *, progress=None):
    if not text or len(text.encode("utf-16-le")) > 131072:
        raise ControlError("Text must contain 1..65536 UTF-16 code units.")
    deadline = time.monotonic() + guest.options.timeout
    # Count only complete, correlated receipts, never parse a guest diagnostic.
    if progress is None:
        progress = {}
    progress["confirmedCodepoints"] = 0

    def request(value, confirmed, *, queued=False):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise text_error("Text deadline exceeded", confirmed)
        command = input_command("TEXTINPUT", value) + (" S" if queued else "")
        try:
            code, output = guest.run(command, timeout=remaining)
        except OPERATION_ERRORS as error:
            if not confirmed:
                raise
            # Readiness errors can suggest retrying the whole command, duplicating the prefix.
            raise text_error("Text stopped", confirmed) from error
        if code:
            output = f"{text_error('Text stopped', confirmed)}\n{output}"
        return code, output, command.split()[1]

    capability_id = str(uuid.uuid4())
    code, capabilities = guest.run("INPUTCAPS " + capability_id, timeout=max(0.001, deadline - time.monotonic()))
    offset = 0
    if code == 0 and ("BVINPUT_TEXT " + capability_id + " QUEUED_DISPATCH") in capabilities.splitlines():
        # Chunk by UTF-8 bytes without splitting a scalar; keep one deadline.
        while offset < len(text):
            end, byte_count = offset, 0
            while end < len(text) and byte_count + len(text[end].encode()) <= 65536:
                byte_count += len(text[end].encode())
                end += 1
            # RichEdit gets one replacement per request. Keep CRLF in one edit.
            if text[end - 1:end + 1] == "\r\n":
                end -= 1
            chunk = text[offset:end]
            code, output, request_id = request(chunk, offset, queued=True)
            if code:
                return code, output
            receipts = input_receipts(output, request_id)
            units = len(chunk.encode("utf-16-le")) // 2
            if receipts == [["BVTEXT_DISPATCHED", request_id, str(units)]]:
                offset = end
                progress["confirmedCodepoints"] = end
            elif receipts == [["BVTEXT_UNSUPPORTED", request_id]]:
                break  # Positively no text dispatched; retain the paced compatibility path.
            else:
                raise text_error("Invalid text dispatch receipt", offset)
        if offset == len(text):
            return 0, f"BVCLI_TEXT dispatched_codepoints={offset} (guest window dispatch receipts)"
    # Older agents and unsupported editors keep receipt-paced complete scalars.
    for index, char in enumerate(text[offset:], start=offset):
        code, output, request_id = request(char, index)
        if code:
            return code, output
        event_count = len(char.encode("utf-16-le"))  # a press and release for each UTF-16 unit
        if input_receipts(output, request_id) != [["BVINPUT_INSERTED", request_id, str(event_count)]]:
            raise text_error("Invalid text insertion receipt", index)
        progress["confirmedCodepoints"] = index + 1
    return 0, f"BVCLI_TEXT accepted_codepoints={len(text)} (guest input/window dispatch receipts)"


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
        description = None
        if name in ("pause", "resume", "suspend"):
            description = f"Request {name.capitalize()} for a VM this app started."
        if name == "set-hardware-cursor":
            description = ("Save Use Mac pointer for Windows while shut down. Requires the VirtIO display driver. "
                           "A driver change on a later 2D start takes effect after another Windows restart.")
        if name == "set-retina":
            description = ("Save experimental Retina resolution for a shut-down Windows VM with the signed 2D driver "
                           "and 3D off. Once enabled, turning it off overrides custom scaling on resize.")
        command = commands.add_parser(name, help=description or "Delegate to bridgevm app " + name,
                                      description=description)
        if name not in NO_VM:
            command.add_argument("vm", type=vm_id, help="Exact VM ID")
        if name in ("set-retina", "set-hardware-cursor"):
            command.allow_abbrev = False
        if name in TOGGLES:
            command.add_argument(TOGGLES[name], dest="toggle", choices=("on", "off"), required=True, action=SingleOption)
        if name == "set-command-key":
            command.allow_abbrev = False
            command.add_argument("--command-key", required=True, action=SingleOption, choices=COMMAND_KEY_MODES,
                                 help="Save Mac shortcuts (mac) or Windows key (windows). Shut down Windows first.")
        if name == "set-resolution":
            command.add_argument("--resolution", required=True, action=SingleOption, choices=STARTUP_RESOLUTIONS,
                                 help="Save a startup mode, or clear the override with auto. Does not resize a live VM.")
        if name == "set-resources":
            command.add_argument("--cpus", required=True, type=int, action=SingleOption)
            command.add_argument("--memory-mib", required=True, type=int, action=SingleOption)
        command.add_argument("--json", action="store_true")

    def guest_command(name, **kwargs):
        command = commands.add_parser(name, **kwargs)
        command.add_argument("vm", type=vm_id, help="Exact running own-HVF VM ID")
        command.add_argument("--json", action="store_true", help="Print one bridgevm.vmctl.v1 result")
        return command

    description = "Wait for Guest Tools to start its command service using only app status."
    guest_command("wait-guest", help=description, description=description)
    guest_command("windows", help="List guest windows and their bounds in Windows pixels")
    guest_command("focus-window", help="Request focus for a listed Windows app window and check the result").add_argument(
        "target", metavar="HWND:PID", help="Copy the handle and process ID pair from windows")
    guest_command("controls", help="List foreground Windows app buttons using the separate desktop button observer").add_argument(
        "target", metavar="HWND:PID", help="Exact foreground handle and process ID from windows --json")
    guest_command("apps", help="List Windows Start menu apps and IDs")
    guest_command("launch-app", help="Request a Windows Start menu app").add_argument(
        "app_id", metavar="APP_ID", help="Exact ID returned by apps")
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
    """Print one guest result. Native commands keep their own output and status."""
    status = code if 0 <= code <= 255 else 1
    if options.json and options.command not in NATIVE_COMMANDS:
        result = dict(schema="bridgevm.vmctl.v1", command=options.command, vm=options.vm,
                      ok=status == 0, exitCode=status, output=output, metadata=metadata, error=error)
        if options.command in ("launch-app", "focus-window"):
            # Before dispatch (including Guest initialization) no action was requested.
            # Preserve an explicit None when a submitted launch could not be confirmed.
            fields.setdefault("requested", False)
        print(json.dumps({key: value for key, value in result.items() if value is not None} | fields))
    elif metadata is not None:
        print(json.dumps(metadata if output is None else dict(metadata, output=output)))
    elif output is not None:
        print(output)
    else:
        print("vmctl: " + error, file=sys.stderr)
    return status


def main(argv=None):
    options = parser().parse_args(argv)
    progress = {}
    try:
        if not 0 < options.timeout <= 900:
            raise ControlError("--timeout must be between 0 and 900 seconds.")
        if options.command in NATIVE_COMMANDS:
            operands = [] if options.command in NO_VM else [options.vm]
            if options.command in TOGGLES:
                operands += [TOGGLES[options.command], options.toggle]
            if options.command == "set-command-key":
                operands += ["--command-key", options.command_key]
            if options.command == "set-resolution":
                operands += ["--resolution", options.resolution]
            if options.command == "set-resources":
                operands += ["--cpus", str(options.cpus), "--memory-mib", str(options.memory_mib)]
            if options.json:
                operands.append("--json")
            return native(options, options.command, *operands)
        if options.command == "wait-guest":
            return wait_guest(options)
        if options.command == "controls":
            return controls(options)
        crop = None
        if options.command == "screenshot" and options.crop is not None:
            if not re.fullmatch(r"[0-9]{1,5}(?:,[0-9]{1,5}){3}", options.crop):
                raise ControlError("Expected --crop X,Y,WIDTH,HEIGHT in framebuffer pixels.")
            crop = tuple(map(int, options.crop.split(",")))
        guest = Guest(options)
        if options.command == "windows":
            rows = windows(guest)
            summary = f"Windows guest windows: {len(rows)}"
            if not options.json:
                for row in rows:
                    state = next((flag for flag in ("taskbar", "popup", "minimized", "foreground") if row[flag]), "background")
                    summary += (f"\n{row['hwnd']}:{row['pid']}\t{state}\t{row['width']}x{row['height']} at "
                                f"{row['x']},{row['y']}\t{row['title']!r}")
            return report(options, 0, output=summary, windows=rows)
        if options.command == "focus-window":
            guest.command_written = False
            try:
                sent = focus_window(guest, options.target)
            except OPERATION_ERRORS:
                if guest.command_written:
                    return report(options, 1, requested=None, error="Focus not confirmed. Check Windows and Guest Tools. "
                                  "The request may still take effect; it was not repeated.")
                raise
            if sent is None:
                return report(options, 1, error="Windows refused focus. Check the window and update Guest Tools.")
            return report(options, 0, output="Window observed in the foreground.", requested=sent, foreground=True)
        if options.command in ("apps", "launch-app"):
            return app_command(guest, options)
        if options.command == "input-capabilities":
            return input_capabilities(guest, options)
        if options.command == "caret":
            return caret(guest, options)
        if options.command == "text":
            code, output = send_text(guest, stdin_text() if options.stdin else options.value, progress=progress)
            return report(options, code, output=output, **progress)
        if options.command == "frame-size":
            return report_frame_size(guest, options)
        if options.command == "screenshot":
            if options.with_change_ref or options.after_change is not None:
                return change_capture(guest, options, crop)
            if options.with_run_ref or options.window is not None:
                with regular(guest.evidence / "run.log", os.O_RDONLY) as log:
                    # Include an unfinished record: a READY/reset line can straddle capture.
                    end = log.seek(0, os.SEEK_END)
                    start = log.seek(max(0, end - 4096))
                    tail = log.read(end - start)
                    reference = guest.run_reference(log, start + tail.rfind(b"\n") + 1)
            if options.window is not None:
                crop = window_bounds(guest, options.window)
            with regular(guest.evidence / "display.fb", os.O_RDONLY) as source:
                timeout = guest.remaining() if options.window is not None else options.timeout
                png, metadata = capture(source, min(timeout, 5), crop=crop)
            if options.window is not None:
                if window_bounds(guest, options.window) != crop:
                    raise ControlError("The window moved or resized. Check Windows before capturing again.")
                hwnd, pid = options.window.split(":")
                metadata["window"] = {"hwnd": hwnd, "pid": int(pid)}
            guest.check()
            if options.window is not None:
                with regular(guest.evidence / "run.log", os.O_RDONLY) as log:
                    log.seek(0, os.SEEK_END)
                    guest.check_reference(log, reference)
                guest.remaining()
            if options.with_run_ref:
                metadata["runRef"] = reference
            with options.output.open("xb") as output:
                output.write(png)
            return report(options, 0, output=str(options.output), metadata=metadata)
        frame_size = None
        doubleclick = options.command == "pointer" and options.value.startswith("doubleclick:")
        if options.command == "exec":
            # Universal newline translation would also change multiline literals.
            script = options.file.read_bytes().decode("utf-8-sig") if options.file else sys.stdin.read()
            if not script.strip():
                raise ControlError("Supply PowerShell on stdin or with --file.")
            command = powershell(script)
        elif options.command == "resize":
            match = re.fullmatch(r"([1-9][0-9]{2,4})x([1-9][0-9]{2,4})", options.value)
            if not match or any(int(n) > 16384 for n in match.groups()):
                raise ControlError("Expected WIDTHxHEIGHT, each 100..16384.")
            command = "RESIZE " + options.value
        else:
            verb = {"key": "KEYINPUT", "pointer": "POINTERINPUT"}[options.command]
            value = options.value
            drag = options.command == "pointer" and value.startswith("drag:")
            if drag and (options.pixels is None or options.expect_run is None):
                raise ControlError("Use drag:XxY,XxY with --pixels and --expect-run from one screenshot.")
            if options.command == "pointer" and options.pixels is not None:
                value, frame_size = pixel_pointer(value, options.pixels)
            elif doubleclick:
                point = re.fullmatch(r"doubleclick:(0|[1-9][0-9]{0,4})x(0|[1-9][0-9]{0,4})", value)
                if not point or max(map(int, point.groups())) > 32767:
                    raise ControlError("Use doubleclick:XxY with coordinates 0..32767 and no modifiers.")
            if drag:
                request = str(uuid.uuid4())
                supported, reply = guest.run("INPUTCAPS " + request)
                if supported or not input_flags(request, reply)["drag"]:
                    raise ControlError("Guest Tools did not report drag support. Update Guest Tools. No drag was sent.")
            if options.command == "pointer" and options.expect_window is not None:
                if not frame_size or not options.expect_run:
                    raise ControlError("Use --expect-window with --pixels and --expect-run.")
                target, _, rect = options.expect_window.rpartition(":")
                x, y, width, height = window_bounds(guest, target)
                px, py = map(int, options.value.split(":")[1].split(",")[0].split("x"))
                if (rect != f"{x},{y},{width},{height}" or x + width > frame_size[0] or y + height > frame_size[1]
                        or not (x <= px < x + width and y <= py < y + height)):
                    raise ControlError("Check the window bounds and take a new screenshot before sending input.")
                value += "@" + options.expect_window
            command = input_command(verb, value)
        if options.command == "resize":
            code, output = guest.run(command, vmm=True, expected="DISPLAYMODE " + " ".join(match.groups()))
        elif options.command == "pointer" and (frame_size or options.expect_run is not None):
            try:
                code, output = guest.run(command, frame_size=frame_size, expect_run=options.expect_run)
            except OPERATION_ERRORS:
                if drag and guest.command_written:
                    # Guest Tools can still finish and release it, unless it stopped or restarted halfway.
                    return report(options, 1, error=DRAG_FAILURES["pointer-drag-held"] + " No reply came; the drag was not replayed.")
                raise
        else:
            code, output = guest.run(command)
        if options.command == "pointer" and drag:
            request = command.split()[1]
            return drag_result(options, code, input_receipts(output, request), request)
        if code and doubleclick:
            return report(options, code, error="Double-click insertion not confirmed; input was not replayed. "
                          "Check Windows for partial input or overlays and make sure Guest Tools are up to date.")
        if code and frame_size:
            if options.expect_window is not None:
                return report(options, code, error="Window input not confirmed. Check for overlays, update Guest Tools and take a new screenshot before trying again.")
            return report(options, code, error="Pixel input not confirmed. Check Guest Tools and the single primary display before trying again.")
        if not code and options.command in ("key", "pointer"):
            request_id = command.split()[1]
            count = input_event_count(options.command, options.value)
            if input_receipts(output, request_id) != [["BVINPUT_INSERTED", request_id, str(count)]]:
                raise ControlError("Could not confirm input insertion; input was not replayed.")
            if doubleclick:
                return report(options, 0, insertedEvents=count, output="Guest Tools reports four events inserted. "
                              "The first click may change the target. Check whether the app handled a double-click.")
        if options.command == "resize" and not re.search(
            rf"^BVDISPLAY target={options.value} (?:[^\r\n]* )?after={options.value} (?:[^\r\n]* )?result=0\r?$",
            output, re.M
        ):
            return report(options, 1, output=output, error=None if code else "Windows did not confirm the requested size.")
        return report(options, code, output=output)
    except OPERATION_ERRORS as error:
        # System exceptions may contain paths, input bytes, or subprocess arguments. Only our own
        # diagnostics are safe to include as-is in the guest JSON envelope.
        if not private_diagnostics(options) or options.command in NATIVE_COMMANDS or isinstance(error, (ControlError, CropError, WindowError)):
            message = str(error)
        elif isinstance(error, FileExistsError) and options.command == "screenshot":
            message = "The screenshot file already exists. Choose a new path."
        elif isinstance(error, OSError):
            message = "Could not access BridgeVM or a required file. Check the VM, paths and permissions."
        elif isinstance(error, subprocess.TimeoutExpired):
            message = "BridgeVM did not respond. Check the VM before retrying."
        else:
            message = "Invalid input or BridgeVM response. Check the VM before retrying."
        return report(options, 1, error=message, **progress)


if __name__ == "__main__":
    sys.exit(main())
