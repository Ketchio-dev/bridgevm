"""One request per connection for clients that outlive or reconnect to the launcher."""

import ctypes
import json
import os
import secrets
import socket
import stat
import time

from desktop_stdio import Console, MAX_LINE, unique_object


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
    def __init__(self, files, display, control, *, allow_input=False):
        super().__init__(files, display, control, allow_input=allow_input)
        self.session = secrets.token_hex(16)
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
        if request.get("command") in ("request-power-button", "key"):
            if request.pop("sessionId", None) != self.session:
                return {"ok": False, "error": "stale-session"}
        elif request.get("command") not in ("status", "screenshot"):
            return {"ok": False, "error": "invalid-request"}
        return self.answer(child, request)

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
        return child.wait()
