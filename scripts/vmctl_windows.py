"""Read-only Guest Tools window inventory, in front-to-back order (physical guest pixels)."""
import base64
import os
import re
import stat
import time
import uuid


class WindowError(ValueError):
    """Safe to report to the caller: never includes a guest title, raw log line or path."""


# Match HvfWindowInventoryRequest and HvfGuestResetRecord, including a reboot in the same process.
_MAX_BYTES = 4 * 1024 * 1024
_RESET = re.compile(rb"PSCI SYSTEM_RESET: reboot [0-9]+/[0-9]+|"
                    rb"stop: PSCI 0x84000009 (?:exiting for process recreation \(exit 42\)|max reboot count [0-9]+ reached)")


def guest_restarted(line: bytes) -> bool:
    """Check one run.log line with its CR/LF terminator removed."""
    return (line in (b"BVAGENT READY", b"BVAGENT re-READY")
            or line.startswith((b"BVAGENT READY ", b"BVAGENT re-READY ", b"BVAGENT SERVICE start"))
            or _RESET.fullmatch(line) is not None)


def _owner(value):
    digits = value.lstrip(b"0")
    if len(digits) <= 20 and digits.isdigit() and int(digits) < 2**64:
        return digits.decode("ascii")
    return None


def _row(payload):
    fields = payload.split(None, 8)
    if len(fields) < 8 or fields[0] != b"WIN" or not all(
        re.fullmatch(rb"-?[0-9]{1,20}", field) for field in fields[1:7]
    ):
        raise WindowError("Invalid WINLIST row. Check Guest Tools.")
    hwnd, pid, x, y, width, height = map(int, fields[1:7])
    if not (0 < hwnd < 2**64 and 0 < pid < 2**32 and -32768 <= x <= 32768 and -32768 <= y <= 32768
            and 1 <= width <= 32768 and 1 <= height <= 32768):
        raise WindowError("Invalid window handle, process ID or bounds in WINLIST.")
    try:
        raw = base64.b64decode(fields[7], validate=True)
        title = raw.decode("utf-8")  # U+FEFF is title text, not a byte-order marker to strip.
    except ValueError:
        raise WindowError("Invalid base64 or UTF-8 window title in WINLIST.") from None
    if not title or base64.b64encode(raw) != fields[7]:
        raise WindowError("Missing or malformed window title in WINLIST.")
    # Like GuestWindowRecord, ignore unknown tokens and keep the row if its optional owner is invalid.
    metadata = {}
    for token in fields[8].split() if len(fields) > 8 else ():
        key, _, value = token.partition(b"=")
        if value and key in (b"fg", b"min", b"pop", b"bar", b"own"):
            metadata[key] = value
    # Swift also canonicalizes HWND as a string; JSON numbers can lose 64-bit precision.
    return dict(hwnd=str(hwnd), pid=pid, x=x, y=y, width=width, height=height, title=title,
                foreground=metadata.get(b"fg") == b"1", minimized=metadata.get(b"min") == b"1",
                popup=metadata.get(b"pop") == b"1", taskbar=metadata.get(b"bar") == b"1",
                owner=_owner(metadata.get(b"own", b"")))


def _regular(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(fd)
        raise WindowError("Expected an account-owned regular BridgeVM control or log file.")
    return os.fdopen(fd, "rb" if flags == os.O_RDONLY else "ab", buffering=0)


def _check_log(log, path):
    current = path.lstat()
    if not os.path.samestat(os.fstat(log.fileno()), current) or current.st_size < log.tell():
        raise WindowError("Run log changed while waiting for the window list. Check VM status.")


def _lines(log, path, guest, deadline):
    if deadline is None:
        deadline = time.monotonic() + guest.options.timeout
    pending = b""
    while time.monotonic() < deadline:
        os.kill(guest.identity[2], 0)
        _check_log(log, path)
        chunk = log.read(65536)
        if not chunk:
            time.sleep(min(0.05, max(0, deadline - time.monotonic())))
            continue
        lines = (pending + chunk).split(b"\n")
        pending = lines.pop()
        if len(pending) > _MAX_BYTES:
            raise WindowError("Oversized log line while waiting for WINLIST.")
        lines = [line.removesuffix(b"\r") for line in lines]
        if any(guest_restarted(line) for line in lines):
            raise WindowError("Guest Tools or Windows restarted during WINLIST. Wait for Guest Tools.")
        yield from lines
    raise WindowError("Timed out waiting for a complete window list. Check Guest Tools and VM status.")


def window_target(target):
    if not re.fullmatch(r"[1-9][0-9]{0,18}:[1-9][0-9]{0,9}", target):
        raise WindowError("Use HWND:PID from windows --json.")
    hwnd, pid = target.split(":")
    if int(hwnd) >= 2**63 or int(pid) >= 2**32:
        raise WindowError("Use HWND:PID from windows --json.")
    return hwnd, int(pid)


def track_session(guest, log):
    # Keep the last partial line: a reboot or Tools restart can straddle lists.
    end = log.seek(0, os.SEEK_END)
    start = log.seek(max(0, end - 4096))
    guest.previous_reply = os.fstat(log.fileno()), start + log.read(end - start).rfind(b"\n") + 1


def _button_label(field):
    if field == "-":
        return ""
    raw = base64.b64decode(field, validate=True)
    if not 0 < len(raw) <= 512 or base64.b64encode(raw).decode("ascii") != field:
        raise ValueError
    return raw.decode("utf-8")


def parse_buttons(payload, request, bounds):
    """Accept only the entire reply to this request and this exact physical window frame."""
    try:
        if len(payload) > 24576 or not payload.isascii():
            raise ValueError
        header, *rows = payload.split("\n")
        left, top, width, height = bounds
        if len(rows) > 128 or header != f"{request} {left} {top} {width} {height} {len(rows)}":
            raise ValueError
        buttons = []
        for row in rows:
            verb, *coords, name, aid = row.split(" ")
            if verb != "BUTTON" or len(coords) != 4 or not all(re.fullmatch(r"0|[1-9][0-9]{0,4}", n) for n in coords):
                raise ValueError
            x, y, w, h = map(int, coords)
            if not (left <= x < x + w <= left + width and top <= y < y + h <= top + height):
                raise ValueError
            buttons.append(dict(x=x, y=y, width=w, height=h, name=_button_label(name), automationId=_button_label(aid)))
        return buttons
    except ValueError:
        raise WindowError("Invalid or incomplete button list. Check the window and update Guest Tools.") from None


def focus_window(guest, target):
    """Request at most one focus change. An OK only means the request was accepted."""
    hwnd, pid = window_target(target)
    path = guest.evidence / "run.log"
    with _regular(path, os.O_RDONLY) as log:
        track_session(guest, log)

        def observed(deadline, *, initial=False):
            rows = windows(guest, deadline=deadline)
            guest.check_continuation(log, path)
            guest.remaining()
            for row in rows:
                if row["hwnd"] == hwnd and row["pid"] == pid and not row["taskbar"] and not row["popup"]:
                    return row["foreground"] and not row["minimized"] and sum(w["foreground"] for w in rows) == 1
            if initial:
                raise WindowError("Check the app window and its process in windows --json.")
            return False

        if observed(guest.deadline, initial=True):
            return False
        # Old agents reject the nonnumeric WINRESTORE argument. Never downgrade to a bare handle.
        command = f"WINRESTORE focus:{target}:{uuid.uuid4()}".encode("ascii")
        with _regular(guest.bundle / "metadata/hvf.ctl", os.O_WRONLY | os.O_APPEND) as ctl:
            guest.check()
            guest.check_continuation(log, path)
            guest.remaining()
            written = ctl.write(command + b"\n")
            guest.command_written = bool(written)
            if written != len(command) + 1:
                raise WindowError("Incomplete focus request. Check Windows; the request was not retried.")
        for line in _lines(log, path, guest, guest.deadline):
            if line == b"BVAGENT " + command + b" -> OK WINRESTORE":
                break
            if line.startswith(b"BVAGENT " + command + b" -> ERR ") or line == b"BVAGENT CMD " + command + b" exit=255":
                return None  # A definite refusal, not an unconfirmed submission.
        # SW_RESTORE is asynchronous. Only repeat the read, never the focus request.
        deadline = min(guest.deadline, time.monotonic() + 3)
        while time.monotonic() < deadline:
            if observed(deadline):
                return True
            time.sleep(min(0.1, max(0, deadline - time.monotonic())))
        raise WindowError("The requested window did not come to the front.")


def windows(guest, *, deadline=None):
    """Return only a complete, UUID-matched inventory. Titles are untrusted guest text."""
    # window_protocol.rs labels the rows locally; the wire verb is just WINLIST.
    # Unlike Guest.run, this has no BVAGENT CMD/END envelope on success.
    command = b"WINLIST " + str(uuid.uuid4()).encode("ascii")
    prefix = b"BVAGENT " + command + b" "
    path = guest.evidence / "run.log"
    with _regular(path, os.O_RDONLY) as log:
        log.seek(0, os.SEEK_END)
        guest.check()
        _check_log(log, path)
        with _regular(guest.bundle / "metadata/hvf.ctl", os.O_WRONLY | os.O_APPEND) as ctl:
            if deadline is not None and time.monotonic() >= deadline:
                raise WindowError("Window check timed out before requesting WINLIST.")
            if ctl.write(command + b"\n") != len(command) + 1:
                raise WindowError("Incomplete WINLIST request. Check the Guest Tools connection.")
        rows = []
        handles = set()
        size = 0
        for line in _lines(log, path, guest, deadline):
            if line == b"BVAGENT CMD " + command + b" exit=255":
                raise WindowError("Guest Tools does not support WINLIST. Update Guest Tools.")
            if not line.startswith(prefix):
                continue
            payload = line[len(prefix):]
            if payload == b"WINEND":
                guest.check(after_reply=True)
                _check_log(log, path)
                return rows
            if payload == b"-> ERR WINLIST" or payload.startswith(b"-> ERR WINLIST "):
                raise WindowError("Guest Tools could not enumerate windows. Check the Windows session.")
            size += len(line)
            if len(rows) >= 4096 or size > _MAX_BYTES:
                raise WindowError("WINLIST exceeded the window count or size limit.")
            row = _row(payload)
            if row["hwnd"] in handles:
                raise WindowError("Guest Tools returned duplicate window handles.")
            handles.add(row["hwnd"])
            rows.append(row)
