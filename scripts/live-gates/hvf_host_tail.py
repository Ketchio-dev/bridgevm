"""The host records that may follow the final HVF report's footer.

After final_report.rs prints `--- end ---` only host teardown records follow: the
HDA and CoreAudio records, the ramfb display record and, with 3D, the render
server's disconnect line. At most MAX_TAIL_LINES records and MAX_TAIL_BYTES bytes,
so a guest cannot extend a forged footer.
t17_terminal_report_tail applies RECORDS and hvf_terminal_report HOST_TAIL;
scripts/hvf-terminal-report.sh and apps/macos/.../HvfHostTail.swift apply the same rule.
"""

from __future__ import annotations

import re

MAX_TAIL_BYTES = 4 * 1024
MAX_TAIL_LINES = 16
RECORDS = (
    re.compile(r"hda CoreAudio callback enqueue: state=stopping reason=[a-z-]+ osstatus=-?[0-9]+ expected=(true|false)"),
    re.compile(r"hda CoreAudio lifecycle: operation=(stop|dispose) osstatus=-?[0-9]+ success=(true|false)"),
    re.compile(r"(hda (poll|stream|repeat|CoreAudio (stats|continuity|timing))|ramfb display timing):"
               r"( [a-z][a-z0-9_]*=[0-9.]+)+"),
)
HOST_TAIL = (*RECORDS, re.compile(r"[A-Z][a-z]{2} [ 0-9][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2}  "
                                  r"virgl_render_server\[[0-9]+\] <Debug>: socket disconnected"))


def bounded_host_shutdown_tail(tail: str) -> bool:
    """A T17 terminal report's post-footer text: empty, or bounded host records."""
    if not tail:
        return True
    if len(tail.encode("utf-8")) > MAX_TAIL_BYTES or not tail.endswith("\n"):
        return False
    lines = tail[:-1].split("\n")
    return len(lines) <= MAX_TAIL_LINES and all(any(record.fullmatch(line) for record in RECORDS) for line in lines)
