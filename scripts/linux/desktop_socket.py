"""One request per connection for clients that outlive or reconnect to the launcher."""

import ctypes
import json
import os
import secrets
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

    def exchange(self, child, request):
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
        if command in ("request-power-button", "key", "click", "resize", "scroll"):
            if request.pop("sessionId", None) != self.session:
                return {"ok": False, "error": "stale-session"}
            # A disabled action never reaches frame validation or the write queue.
            if command != "request-power-button" and not permissions["input" if command == "key" else command]:
                return {"ok": False, "error": "invalid-request"}
            if command in ("click", "resize", "scroll"):
                return self.frame_action(child, request)
        elif command not in ("status", "screenshot"):
            return {"ok": False, "error": "invalid-request"}
        if command != "status":
            self.frame = None
        pointer = self.allow_click or self.allow_scroll
        reply = self.answer(child, request, digest_prefix=self.session.encode() if pointer else b"")
        if (pointer or self.allow_resize) and command == "screenshot" and reply["ok"]:
            reply["frameId"] = secrets.token_hex(16)
            digest = reply["metadata"].pop("rgbDigest", None)
            self.frame = reply["frameId"], reply["metadata"], digest
        return reply

    def frame_action(self, child, request):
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
            action = "click:"
            if request["command"] == "scroll":
                fields.add("direction")
                direction = request.get("direction")
                if direction not in ("up", "down"):
                    return {"ok": False, "error": "invalid-request"}
                action = "scroll:1@" if direction == "up" else "scroll:-1@"
            x, y = request.get("x"), request.get("y")
            if (request.keys() != fields or type(x) is not int or type(y) is not int
                    or not 0 <= x < meta["width"] or not 0 <= y < meta["height"]):
                return {"ok": False, "error": "invalid-request"}
            # Pixel centers on the probe's one absolute 15-bit tablet.
            px = (2 * (x + meta["cropX"]) + 1) * 16384 // w
            py = (2 * (y + meta["cropY"]) + 1) * 16384 // h
            line = f"POINTER {action}{px}x{py}\n".encode("ascii")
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
        return self._queue(child, line)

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
                        if not same_user(connection):
                            continue
                        reply = self.exchange(child, read_request(connection))
                        connection.settimeout(5)
                        connection.sendall((json.dumps(dict(reply, sessionId=self.session)) + "\n").encode())
                    except OSError:
                        # The client may have closed its request. Never resend a press.
                        continue
                    finally:
                        reply = None  # Release any screenshot before waiting for the next connection.
        return child.wait()
