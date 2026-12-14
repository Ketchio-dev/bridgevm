"""Let a live-gate tool's finally blocks run when SIGTERM, SIGINT or SIGHUP stops it.

Python's default SIGTERM and SIGHUP actions end the process at once, so cleanup
in a finally block never runs, and a queue cancel sends SIGTERM. While a tool
runs through stoppable(), each of the three signals instead raises SystemExit
with 128 plus its number, as a shell reports a signal. The first one also sets
all three to be ignored, so a repeat cannot interrupt the cleanup it started.
SIGKILL cannot be caught.
"""
from __future__ import annotations

from contextlib import contextmanager
import signal
from typing import Callable, Iterator

STOP_SIGNALS = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)


def stop(signum: int, _frame: object) -> None:
    for each in STOP_SIGNALS:
        signal.signal(each, signal.SIG_IGN)
    raise SystemExit(128 + signum)


@contextmanager
def defer_stop() -> Iterator[None]:
    """Delay a stop until the caller can clean up its newly spawned child.

    Do not block signals at the OS level: the app would inherit the mask.
    """
    pending = None

    def remember(signum: int, _frame: object) -> None:
        nonlocal pending
        if pending is None:
            pending = signum

    saved = {sig: signal.getsignal(sig) for sig in STOP_SIGNALS}
    try:
        for sig in STOP_SIGNALS:
            signal.signal(sig, remember)
        yield
    finally:
        for sig, handler in saved.items():
            signal.signal(sig, handler)
        if pending is not None:
            stop(pending, None)


def stoppable(function: Callable[[], int]) -> int:
    """Install the stop handlers, then return FUNCTION's exit status."""
    for signum in STOP_SIGNALS:
        signal.signal(signum, stop)
    return function()
