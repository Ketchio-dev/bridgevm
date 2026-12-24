"""One request per connection for clients that outlive or reconnect to the launcher."""

import ctypes
import json
import os
import secrets
import select
import socket
import stat
import struct
import time

from desktop_stdio import Console, MAX_LINE, check_file, unique_object
from vmctl_frame import capture, dimensions


RESIZE_LINES = {mode: f"RESIZE {mode}\n".encode("ascii")
                for mode in ("1280x800", "1440x900", "1600x900", "1920x1080")}


def same_user(connection):
    uid, gid = ctypes.c_uint(), ctypes.c_uint()
    result = ctypes.CDLL(None).getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid))
    return result == 0 and uid.value == os.geteuid()


def read_request(connection):
    deadline = time.monotonic() + 2
    data = bytearray()
    while len(data) <= MAX_LINE:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        connection.settimeout(remaining)
        block = connection.recv(MAX_LINE + 1 - len(data))
        if not block:
            return None
        data.extend(block)
        if b"\n" in block:
            if data.count(b"\n") != 1 or not data.endswith(b"\n"):
                return None
            try:
                return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object)
            except (ValueError, RecursionError):
                return None
    return None


class SocketConsole(Console):
    def __init__(self, files, display, control, *, allow_input=False, allow_click=False, allow_resize=False, allow_scroll=False):
        super().__init__(files, display, control, allow_input=allow_input)
        self.session = secrets.token_hex(16)
        self.allow_click = allow_click
        self.allow_resize = allow_resize
        self.allow_scroll = allow_scroll
        self.frame = None
        path = display.parent / "control.sock"
        directory = path.parent.lstat()
        if (not stat.S_ISDIR(directory.st_mode) or directory.st_uid != os.geteuid()
                or stat.S_IMODE(directory.st_mode) != 0o700):
            raise OSError("Use a private scratch directory on a volume that supports permissions.")
        if len(os.fsencode(path)) > 103:
            raise OSError("Control socket path too long. Use a shorter scratch directory.")
        self.listener = files.enter_context(socket.socket(socket.AF_UNIX))
        self.listener.bind(str(path))
        created = path.lstat()

        def remove_socket():
            try:
                if os.path.samestat(created, path.lstat()):
                    path.unlink()
            except FileNotFoundError:
                pass

        files.callback(remove_socket)
        path.chmod(0o600)
        self.listener.listen(4)
        self.listener.settimeout(0.1)
        print(f"Control socket: {path}", flush=True)

    def exchange(self, child, request, *, can_reply=None):
        if not isinstance(request, dict):
            return {"ok": False, "error": "invalid-request"}
        if request == {"command": "frame-size"}:
            # Observe the pinned publication without creating or spending a frame ID.
            if child.poll() is not None:
                return {"ok": False, "error": "exited"}
            try:
                check_file(self.display)
                width, height = dimensions(self.display, timeout=0.5, require_published=True)
                check_file(self.display)
            except (ValueError, OSError):
                return {"ok": False, "error": "frame-unavailable"}
            if child.poll() is not None:
                return {"ok": False, "error": "exited"}
            return dict(ok=True, metadata=dict(scope="last-published-2d-frame", width=width, height=height))
        command = request.get("command")
        permissions = dict(input=self.allow_input, click=self.allow_click,
                           resize=self.allow_resize, scroll=self.allow_scroll)
        if (command == "status" and request.keys() == {"command", "includePermissions"}
                and type(request["includePermissions"]) is bool):
            reply = self.answer(child, {"command": "status"})
            return dict(reply, launcherPermissions=permissions) if request["includePermissions"] else reply
        pointer_click = command in ("click", "double-click", "drag")
        if pointer_click or command in ("request-power-button", "key", "text", "resize", "scroll"):
            if request.pop("sessionId", None) != self.session:
                return {"ok": False, "error": "stale-session"}
            # A disabled action never reaches frame validation or the write queue.
            grant = "input" if command in ("key", "text") else "click" if pointer_click else command
            if command != "request-power-button" and not permissions[grant]:
                return {"ok": False, "error": "invalid-request"}
            if pointer_click or command in ("resize", "scroll"):
                return self.frame_action(child, request, can_reply)
        elif command not in ("status", "screenshot"):
            return {"ok": False, "error": "invalid-request"}
        if command != "status":
            self.frame = None
        pointer = self.allow_click or self.allow_scroll
        reply = self.answer(child, request, digest_prefix=self.session.encode() if pointer else b"", can_reply=can_reply)
        if (pointer or self.allow_resize) and command == "screenshot" and reply["ok"]:
            reply["frameId"] = secrets.token_hex(16)
            digest = reply["metadata"].pop("rgbDigest", None)
            self.frame = reply["frameId"], reply["metadata"], digest
        return reply

    def frame_action(self, child, request, can_reply):
        # Serialized across all clients by serve(). Never reuse a frame after a write attempt.
        if not self.frame or self.frame[0] != request.get("frameId"):
            return {"ok": False, "error": "stale-frame"}
        _, meta, digest = self.frame
        self.frame = None
        w, h = meta["sourceWidth"], meta["sourceHeight"]
        if request["command"] == "resize":
            mode = request.get("mode")
            if request.keys() != {"command", "frameId", "mode"} or not isinstance(mode, str) or mode not in RESIZE_LINES:
                return {"ok": False, "error": "invalid-request"}
            line = RESIZE_LINES[mode]
        else:
            fields = {"command", "frameId", "x", "y"}
            action = request["command"] + ":"
            points = [("x", "y")]
            if request["command"] == "drag":
                points.append(("toX", "toY"))
                fields.update(points[1])
            if request["command"] == "scroll":
                fields.add("direction")
                direction = request.get("direction")
                if direction not in ("up", "down"):
                    return {"ok": False, "error": "invalid-request"}
                action = "scroll:1@" if direction == "up" else "scroll:-1@"
            targets = []
            for x, y in ((request.get(a), request.get(b)) for a, b in points):
                if (request.keys() != fields or type(x) is not int or type(y) is not int
                        or not 0 <= x < meta["width"] or not 0 <= y < meta["height"]):
                    return {"ok": False, "error": "invalid-request"}
                # Pixel centers on the probe's one absolute 15-bit tablet.
                px = (2 * (x + meta["cropX"]) + 1) * 16384 // w
                py = (2 * (y + meta["cropY"]) + 1) * 16384 // h
                targets.append(f"{px}x{py}")
            # One line, one write: the probe queues a whole gesture with its release, or none of it.
            line = f"POINTER {action}{':'.join(targets)}\n".encode("ascii")
        try:
            check_file(self.display)
            fd = self.display.fileno()
            sequence = os.pread(fd, 8, 24)
            if len(sequence) != 8 or sequence == bytes(8) or dimensions(self.display, timeout=0.2) != (w, h):
                return {"ok": False, "error": "stale-frame"}
            # Compare the entire returned image, not just the target pixel. Resize and
            # unchanged publications need only the stable geometry check.
            if request["command"] != "resize" and sequence != struct.pack("<Q", meta["sequence"]):
                area = (meta["cropX"], meta["cropY"], meta["width"], meta["height"])
                current = capture(self.display, timeout=0.2, crop=area, expected_size=(w, h),
                                  include_digest=True, digest_prefix=self.session.encode())[1]
                if (current["rgbDigest"] != digest or current["sequence"] <= meta["sequence"]
                        or struct.pack("<Q", current["sequence"]) != sequence):
                    return {"ok": False, "error": "stale-frame"}
            check_file(self.display)
            if os.pread(fd, 8, 24) != sequence:
                return {"ok": False, "error": "stale-frame"}
        except (ValueError, OSError):
            return {"ok": False, "error": "frame-unavailable"}
        return self._queue(child, line, can_reply)

    def handle(self, child, connection):
        if not same_user(connection):
            return
        request = read_request(connection)
        # On Darwin, reading EOF (or polling for input too) also flags clients
        # that shut down only their write side. Check only the reply direction.
        poller = select.poll()
        poller.register(connection, select.POLLOUT)

        def can_reply():
            events = poller.poll(0)
            return bool(events) and events[0][1] == select.POLLOUT

        # A complete line can outlive its client in the accept backlog.
        if not can_reply():
            return
        reply = self.exchange(child, request, can_reply=can_reply)
        if can_reply():
            connection.settimeout(5)
            connection.sendall((json.dumps(dict(reply, sessionId=self.session)) + "\n").encode())

    def serve(self, child):
        with self.listener:
            while child.poll() is None:
                try:
                    connection, _ = self.listener.accept()
                except (socket.timeout, ConnectionAbortedError):
                    continue
                except OSError:
                    time.sleep(0.1)  # A temporary accept error must not stop the probe.
                    continue
                with connection:
                    try:
                        self.handle(child, connection)
                    except OSError:
                        # The client may have closed its request. Never resend a press.
                        continue
        return child.wait()
