"""One private pipe pair and two launcher-created files for a single Linux probe."""

import base64
import fcntl
import json
import os
import select
import stat
import sys
import time

from vmctl_frame import CropError, capture, dimensions


MAX_LINE = 4096
MAX_PIXELS = 4096 * 2160
MAX_PNG = 8 * 1024 * 1024
MAX_TEXT = 32  # The probe takes at most 32 keys per line, and takes a line as a unit.
# Prebuild only named taps. Request text reaches a control line only as hex, see text_line().
KEY_TAPS = {name: f"KEY {name}\n".encode("ascii")
            for name in ("enter", "esc", "space", "tab", "left", "right", "up", "down", "backspace", "delete",
                         "home", "end", "pageup", "pagedown",
                         # No chord that can switch consoles, end the session or close a window or shell.
                         "ctrl+a", "ctrl+c", "ctrl+l", "ctrl+s", "ctrl+v", "ctrl+z", "alt+tab", "shift+tab")}
POWER_BUTTON = b"POWERBUTTON\n"


def text_line(text):
    if isinstance(text, str) and 0 < len(text) <= MAX_TEXT and all(" " <= c <= "~" for c in text):
        return f"KEY text-hex:{text.encode('ascii').hex()}\n".encode("ascii")
    return None


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate key")
    return obj


def requests(child):
    # Never wait for a newline, even when a client leaves a partial request open.
    line = b""
    while child.poll() is None:
        if not select.select([0], [], [], 0.1)[0]:
            continue
        chunk = os.read(0, MAX_LINE)
        if not chunk:
            return
        *complete, line = (line + chunk).split(b"\n")
        # Keep one excess byte until LF, never reinterpret a long line's suffix.
        line = line[:MAX_LINE + 1]
        for request in complete:
            if child.poll() is not None:
                return
            yield request if len(request) <= MAX_LINE else b""


def check_file(file):
    info = os.fstat(file.fileno())
    if not (stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
            and os.path.samestat(info, os.lstat(file.name))):
        raise ValueError("session file changed")


def screenshot(source, crop, digest_prefix=b""):
    check_file(source)
    # A bounded crop even for a full frame: the writer can resize after dimensions().
    size = dimensions(source, timeout=0.5)
    area = (0, 0, *size) if crop is None else crop
    if area[2] * area[3] > MAX_PIXELS:
        return {"ok": False, "error": "too-large"}
    png, metadata = capture(source, timeout=0.5, crop=area, include_digest=bool(digest_prefix),
                            digest_prefix=digest_prefix)
    check_file(source)
    if size != (metadata["sourceWidth"], metadata["sourceHeight"]) or not metadata["sequence"]:
        raise ValueError("display changed or not published")
    if len(png) > MAX_PNG:
        return {"ok": False, "error": "too-large"}
    return {"ok": True, "metadata": metadata, "pngBase64": base64.b64encode(png).decode("ascii")}


class Console:
    def __init__(self, files, display, control, *, allow_input=False):
        # The BVFB writer opens an existing file and grows it in place. Pin both
        # inodes before spawning, never follow a replacement or create on request.
        def create(path, flags):
            return os.open(path, flags | os.O_CREAT | os.O_EXCL, 0o600)

        self.display = files.enter_context(open(display, "rb", buffering=0, opener=create))
        self.control = files.enter_context(open(control, "ab", buffering=0, opener=create))
        self.allow_input = allow_input
        self.write_uncertain = False
        self.power_attempted = False
        self.connected = True

    def send(self, message):
        # One outstanding reply. If it cannot finish, never append another JSON
        # object to the partial line or let a stopped reader prevent cleanup.
        if not self.connected:
            return
        data = memoryview((json.dumps(message, separators=(",", ":")) + "\n").encode())
        deadline = time.monotonic() + 30
        stalled = time.monotonic() + 2
        blocking = os.get_blocking(1)
        try:
            os.set_blocking(1, False)
            while data:
                left = min(stalled, deadline) - time.monotonic()
                if left <= 0 or not select.select([], [1], [], left)[1]:
                    break
                try:
                    count = os.write(1, data)
                except BlockingIOError:
                    continue
                if not count:
                    break
                data = data[count:]
                stalled = time.monotonic() + 2
        except OSError:
            pass
        finally:
            os.set_blocking(1, blocking)
        self.connected = not data

    def _queue(self, child, press, can_reply=None):
        if self.write_uncertain:
            return {"ok": False, "error": "unconfirmed"}
        fd = self.control.fileno()
        try:
            # The probe can compact input.ctl under this lock. Never wait for it.
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                check_file(self.control)
                if child.poll() is not None:
                    return {"ok": False, "error": "exited"}
                # A socket client may have left during frame validation. This cannot undo a write.
                if can_reply is not None and not can_reply():
                    return {"ok": False, "error": "control-unavailable"}
                # A short append could leave a partial command. Never replay or append to it.
                self.write_uncertain = True
                if press == POWER_BUTTON:
                    self.power_attempted = True
                if os.write(fd, press) != len(press):
                    return {"ok": False, "error": "unconfirmed"}
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
        except (OSError, ValueError):
            return {"ok": False, "error": "unconfirmed" if self.write_uncertain else "control-unavailable"}
        self.write_uncertain = False
        return {"ok": True, "requested": True} if press == POWER_BUTTON else {"ok": True, "queued": True}

    def reply(self, child, line):
        try:
            request = json.loads(line.decode("utf-8"), object_pairs_hook=unique_object)
        except (ValueError, RecursionError):
            request = None
        return self.answer(child, request)

    def answer(self, child, request, *, digest_prefix=b"", can_reply=None):
        if request == {"command": "status"}:
            return {"ok": True, "running": child.poll() is None}
        if request == {"command": "request-power-button"}:
            if self.power_attempted:
                return {"ok": False, "error": "already-requested"}
            return self._queue(child, POWER_BUTTON, can_reply)
        if (self.allow_input and isinstance(request, dict) and request.keys() == {"command", "key"}
                and request["command"] == "key" and isinstance(request["key"], str) and request["key"] in KEY_TAPS):
            return self._queue(child, KEY_TAPS[request["key"]], can_reply)
        if (self.allow_input and isinstance(request, dict) and request.keys() == {"command", "text"}
                and request["command"] == "text" and text_line(request["text"])):
            reply = self._queue(child, text_line(request["text"]), can_reply)
            return dict(reply, charactersQueued=len(request["text"])) if reply["ok"] else reply
        if (isinstance(request, dict) and request.get("command") == "screenshot"
                and request.keys() <= {"command", "crop"}):
            crop = request.get("crop")
            if "crop" in request and not (isinstance(crop, list) and len(crop) == 4
                                          and all(type(v) is int and 0 <= v <= 16384 for v in crop)
                                          and crop[2] and crop[3]):
                return {"ok": False, "error": "invalid-crop"}
            try:
                reply = screenshot(self.display, crop, digest_prefix)
                # The pinned framebuffer outlives its writer, including during PNG encoding.
                if reply["ok"] and child.poll() is not None:
                    return {"ok": False, "error": "exited"}
                return reply
            except CropError:
                return {"ok": False, "error": "invalid-crop"}
            except (OSError, ValueError):
                return {"ok": False, "error": "frame-unavailable"}
        return {"ok": False, "error": "invalid-request"}

    def serve(self, child):
        try:
            for line in requests(child):
                self.send(self.reply(child, line))
                if not self.connected:
                    break
        except OSError:
            pass  # A lost input pipe, like EOF, detaches without stopping the VM.
        if child.poll() is None:
            try:
                print("Control detached. The Linux VM is still running.", file=sys.stderr)
            except OSError:
                pass  # The client may have closed its diagnostic pipe too.
        return child.wait()
