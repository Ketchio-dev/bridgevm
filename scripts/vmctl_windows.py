"""Guest Tools windows, focus and buttons, in physical guest pixels."""
import base64
import re
import time
import uuid


class ControlError(Exception):
    """User-facing diagnostic. In JSON mode never include raw input, paths or subprocess output."""


# Match HvfWindowInventoryRequest and HvfGuestResetRecord, including a reboot in the same process.
_RESET = re.compile(rb"PSCI SYSTEM_RESET: reboot [0-9]+/[0-9]+|"
                    rb"stop: PSCI 0x84000009 (?:exiting for process recreation \(exit 42\)|max reboot count [0-9]+ reached)")


def guest_restarted(line: bytes) -> bool:
    """Check one run.log line with its CR/LF terminator removed."""
    return (line in (b"BVAGENT READY", b"BVAGENT re-READY")
            or line.startswith((b"BVAGENT READY ", b"BVAGENT re-READY ", b"BVAGENT SERVICE start"))
            or _RESET.fullmatch(line) is not None)


def _row(payload):
    _, hwnd, pid, x, y, width, height, title, *tokens = payload.split()
    tokens = dict(token.partition("=")[::2] for token in tokens)
    # HWND stays a string: JSON numbers can lose 64-bit precision.
    return dict(hwnd=hwnd, pid=int(pid), x=int(x), y=int(y), width=int(width), height=int(height),
                title=base64.b64decode(title).decode("utf-8", "replace"),
                foreground=tokens.get("fg") == "1", minimized=tokens.get("min") == "1",
                popup=tokens.get("pop") == "1", taskbar=tokens.get("bar") == "1", owner=tokens.get("own"))


def windows(guest):
    """The complete front-to-back window list. The probe checks each row (window_protocol.rs)."""
    command = f"WINLIST {uuid.uuid4()}"
    guest.send(command)
    prefix, rows = f"BVAGENT {command} ", []
    while True:
        line = guest.next_line().decode("utf-8", "replace").rstrip("\r")
        if line == f"BVAGENT CMD {command} exit=255":
            raise ControlError("Guest Tools does not support WINLIST. Update Guest Tools.")
        if line == prefix + "WINEND":
            return rows
        if line.startswith(prefix + "-> ERR"):
            raise ControlError("Guest Tools could not enumerate windows. Check the Windows session.")
        if line.startswith(prefix + "WIN "):
            if len(rows) == 4096:
                raise ControlError("Too many windows in WINLIST. Check Guest Tools.")
            rows.append(_row(line[len(prefix):]))


def window_bounds(guest, target):
    """Observe a foreground app window, not a guarantee that nothing covers it."""
    front = [w for w in windows(guest) if w["foreground"]]
    if len(front) == 1:
        w = front[0]
        if (f"{w['hwnd']}:{w['pid']}" == target and w["x"] >= 0 and w["y"] >= 0
                and not (w["minimized"] or w["popup"] or w["taskbar"])):
            return w["x"], w["y"], w["width"], w["height"]
    raise ControlError("Check the foreground window, its process and its position in Windows.")


def window_target(target):
    if not re.fullmatch(r"[0-9]+:[0-9]+", target, re.ASCII):  # Guest Tools checks that it's a listed window.
        raise ControlError("Use HWND:PID from windows --json.")
    return target


def focus_window(guest, target):
    """Request at most one focus change. Return whether one was sent, or None if Windows refused."""
    window_target(target)

    def in_front():
        front = [w for w in windows(guest) if w["foreground"]]
        return len(front) == 1 and f"{front[0]['hwnd']}:{front[0]['pid']}" == target and not front[0]["minimized"]

    if in_front():
        return False
    # Old agents reject the nonnumeric WINRESTORE argument. Never downgrade to a bare handle.
    command = f"WINRESTORE focus:{target}:{uuid.uuid4()}"
    guest.send(command, action=True)
    while (line := guest.next_line().decode("utf-8", "replace").rstrip("\r")) != f"BVAGENT {command} -> OK WINRESTORE":
        if line.startswith((f"BVAGENT {command} -> ERR", f"BVAGENT CMD {command} exit=")):
            return None
    # SW_RESTORE is asynchronous. Only repeat the read, never the focus request.
    guest.deadline = min(guest.deadline, time.monotonic() + 3)
    while not in_front():
        time.sleep(0.1)
    return True


def parse_buttons(payload, request):
    """The window and its buttons. Labels come from a desktop helper in the guest, not from Guest Tools."""
    def label(field):
        return "" if field == "-" else base64.b64decode(field, validate=True).decode("utf-8")

    try:
        header, *rows = payload.split("\n")
        verb, tag, hwnd, pid, x, y, width, height, count = header.split(" ")
        if f"{verb} {tag} {hwnd} {pid}" != request or int(count) != len(rows) or len(rows) > 128:
            raise ValueError
        window = dict(hwnd=hwnd, pid=int(pid), x=int(x), y=int(y), width=int(width), height=int(height))
        buttons = []
        for row in rows:
            verb, x, y, width, height, name, aid = row.split(" ")
            button = dict(x=int(x), y=int(y), width=int(width), height=int(height),
                          name=label(name), automationId=label(aid))
            if (verb != "BUTTON" or button["width"] <= 0 or button["height"] <= 0
                    or button["x"] < window["x"] or button["x"] + button["width"] > window["x"] + window["width"]
                    or button["y"] < window["y"] or button["y"] + button["height"] > window["y"] + window["height"]):
                raise ValueError
            buttons.append(button)
        return window, buttons
    except ValueError:
        raise ControlError("Invalid or incomplete button list. Check the window and update Guest Tools.") from None
