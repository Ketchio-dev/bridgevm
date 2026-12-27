"""JSON control of one Linux probe, over a private socket or a pipe pair: one request, one reply."""

import base64
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import select
import socket
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from vmctl_frame import CropError, capture, dimensions  # noqa: E402


MAX_PNG = 8 * 1024 * 1024
NOTCH = {"up": 1, "down": -1}
MODES = ("1280x800", "1440x900", "1600x900", "1920x1080")
# No chord that can switch consoles, end the session or close a window or shell.
KEYS = ("enter", "esc", "space", "tab", "left", "right", "up", "down", "backspace", "delete", "home", "end", "pageup",
        "pagedown", "ctrl+a", "ctrl+c", "ctrl+l", "ctrl+s", "ctrl+v", "ctrl+z", "alt+tab", "shift+tab")
GRANTS = {"key": "input", "text": "input", "click": "click", "double-click": "click", "drag": "click",
          "resize": "resize", "scroll": "scroll"}


class Refused(Exception):
    pass


def same_user(connection):
    # A volume without ownership ignores the socket's mode, so ask the kernel who connected.
    uid, gid = ctypes.c_uint(), ctypes.c_uint()
    failed = ctypes.CDLL(None).getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid))
    return not failed and uid.value == os.geteuid()


class Console:
    def __init__(self, display, control, allow=()):
        display.touch(0o600)
        self.display = open(display, "rb", buffering=0)
        self.control = open(control, "ab", buffering=0, opener=lambda path, flags: os.open(path, flags, 0o600))
        self.allow = allow
        self.session = None
        self.frame = None
        self.power_pressed = False

    def answer(self, child, line):
        try:
            reply = {"ok": True, **self.act(child, json.loads(line))}
        except Refused as refusal:
            reply = {"ok": False, "error": str(refusal)}
        except (LookupError, TypeError, ValueError, AttributeError, RecursionError):
            reply = {"ok": False, "error": "invalid-request"}
        return dict(reply, sessionId=self.session) if self.session else reply

    def act(self, child, request):
        command = request["command"]
        running = child.poll() is None
        if command == "status":
            reply = {"running": running}
            if request.get("includePermissions"):
                reply["launcherPermissions"] = {grant: grant in self.allow for grant in GRANTS.values()}
            return reply
        if not running:
            raise Refused("exited")
        if command == "frame-size":
            width, height = self.read(dimensions, timeout=0.5, require_published=True)
            return {"metadata": {"scope": "last-published-2d-frame", "width": width, "height": height}}
        if command == "screenshot":
            return self.screenshot(request.get("crop"))
        if request.get("sessionId") != self.session:
            raise Refused("stale-session")
        if command == "request-power-button":
            if self.power_pressed:
                raise Refused("already-requested")
            self.frame, self.power_pressed = None, True
            self.queue("POWERBUTTON")
            return {"requested": True}
        if GRANTS[command] not in self.allow:
            raise Refused("invalid-request")
        # Any action spends the last screenshot.
        frame, self.frame = self.frame, None
        if command == "key":
            self.queue(f"KEY {KEYS[KEYS.index(request['key'])]}")
        elif command == "text":
            if not re.fullmatch("[ -~]{1,32}", request["text"]):  # The probe takes at most 32 keys per line.
                raise Refused("invalid-request")
            self.queue(f"KEY text-hex:{request['text'].encode().hex()}")
            return {"queued": True, "charactersQueued": len(request["text"])}
        else:
            self.pointer(command, request, frame)
        return {"queued": True}

    def read(self, function, **options):
        try:
            return function(self.display, **options)
        except CropError:
            raise Refused("invalid-crop")
        except (OSError, ValueError):
            raise Refused("frame-unavailable")

    def screenshot(self, crop):
        area = tuple(crop) if crop else None
        if area is not None and (len(area) != 4 or any(type(value) is not int for value in area)):
            raise Refused("invalid-crop")
        png, metadata = self.read(capture, timeout=0.5, crop=area)
        if area is None:
            # A resize can land between a separate size check and the capture.
            area = (0, 0, metadata["width"], metadata["height"])
            metadata.update(sourceWidth=area[2], sourceHeight=area[3], cropX=0, cropY=0)
        if len(png) > MAX_PNG:
            raise Refused("too-large")
        reply = {"metadata": metadata, "pngBase64": base64.b64encode(png).decode()}
        if self.session:
            reply["frameId"] = secrets.token_hex(16)
            self.frame = reply["frameId"], area, png, metadata
        return reply

    def pointer(self, command, request, frame):
        if not frame or frame[0] != request["frameId"]:
            raise Refused("stale-frame")
        _, area, png, metadata = frame
        size = metadata["sourceWidth"], metadata["sourceHeight"]
        if command == "resize":
            line = f"RESIZE {MODES[MODES.index(request['mode'])]}"
            if self.read(dimensions, timeout=0.2, require_published=True) != size:
                raise Refused("stale-frame")
        else:
            verb = f"scroll:{NOTCH[request['direction']]}@" if command == "scroll" else command + ":"
            ends = [("x", "y"), ("toX", "toY")][:2 if command == "drag" else 1]
            line = f"POINTER {verb}{':'.join(self.target(request[x], request[y], area, size) for x, y in ends)}"
            # Never act on a screen the client has not seen: the returned pixels must still be there.
            now, current = self.read(capture, timeout=0.2, crop=area)
            if now != png or (current["sourceWidth"], current["sourceHeight"]) != size:
                raise Refused("stale-frame")
        self.queue(line)

    @staticmethod
    def target(x, y, area, size):
        """A pixel's centre on the probe's absolute 15-bit tablet."""
        if type(x) is not int or type(y) is not int or not (0 <= x < area[2] and 0 <= y < area[3]):
            raise Refused("invalid-request")
        return "x".join(str((2 * (pixel + offset) + 1) * 16384 // length)
                        for pixel, offset, length in zip((x, y), area, size))

    def queue(self, line):
        data = line.encode() + b"\n"
        try:
            fcntl.flock(self.control, fcntl.LOCK_EX)  # The probe compacts the file under this lock.
            try:
                written = os.write(self.control.fileno(), data)
            finally:
                fcntl.flock(self.control, fcntl.LOCK_UN)
        except OSError:
            written = 0
        if written != len(data):
            raise Refused("unconfirmed")

    def listen(self, path):
        self.session = secrets.token_hex(16)
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(path))
        path.chmod(0o600)
        self.listener.listen(4)
        self.listener.settimeout(0.1)
        print(f"Control socket: {path}", flush=True)

    def serve_socket(self, child):
        while child.poll() is None:
            try:
                connection, _ = self.listener.accept()
                with connection:
                    self.handle(child, connection)
            except OSError:
                pass  # No client yet, or one that left. Neither stops the VM.
        self.listener.close()
        return child.wait()

    def handle(self, child, connection):
        if not same_user(connection):
            return
        connection.settimeout(2)
        with connection.makefile("rb") as lines:
            line = lines.readline(4096)
        # Skip requests that waited here until their client gave up. Half-closed clients still get a reply.
        poller = select.poll()
        poller.register(connection, select.POLLOUT)
        if line.endswith(b"\n") and [event for _, event in poller.poll(0)] == [select.POLLOUT]:
            connection.sendall(json.dumps(self.answer(child, line)).encode() + b"\n")

    def serve_stdio(self, child):
        pending = b""
        while child.poll() is None:
            if not select.select([0], [], [], 0.1)[0]:
                continue
            data = os.read(0, 4096)
            *lines, pending = (pending + data).split(b"\n")
            if not data or not all(self.send(self.answer(child, line)) for line in lines):
                break  # The client detached. The VM keeps running.
        return child.wait()

    @staticmethod
    def send(message):
        data = json.dumps(message).encode() + b"\n"
        try:
            while data:
                data = data[os.write(1, data):]
        except OSError:
            return False
        return True
