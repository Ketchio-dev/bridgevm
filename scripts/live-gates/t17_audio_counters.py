"""T17's host audio check: the CoreAudio counters of a clean playback and shutdown.

Shutdown statuses the host types as expected are counted rather than failed; anything
unexpected, dropped or unreconciled fails. The Swift twin is
apps/macos/Sources/BridgeVMProductE2E/T17AudioCounters.swift.
"""
from __future__ import annotations

import re

PREFIX = "hda CoreAudio stats:"
STAT_FIELDS = (
    "frames_rendered", "drops", "dropped_bytes", "format_drops", "ring_full_drops",
    "queue_stop_errors", "queue_dispose_errors",
    "callback_errors", "callback_active_errors", "callback_stopping_errors",
    "callback_expected_stopping_errors", "callback_unexpected_errors",
    "callback_stopping_invalid_run_state", "callback_stopping_queue_invalidated",
    "callback_stopping_enqueue_during_reset", "callback_stopping_disposal_pending",
    "callback_stopping_unclassified",
)


def parse_stats(line: str) -> dict[str, int]:
    if not line.startswith(PREFIX + " "):
        raise ValueError("CoreAudio stats prefix is missing")
    values: dict[str, int] = {}
    for token in line[len(PREFIX) + 1:].split(" "):
        fields = token.split("=", 1)
        if len(fields) != 2 or fields[0] in values or not re.fullmatch(r"[0-9]+", fields[1]):
            raise ValueError("CoreAudio stats contain a malformed or duplicate token")
        values[fields[0]] = int(fields[1])
    if tuple(values) != STAT_FIELDS:
        raise ValueError("CoreAudio stats do not have the exact ordered field set")
    if values["drops"] != values["format_drops"] + values["ring_full_drops"]:
        raise ValueError("drop counters do not reconcile")
    if values["callback_errors"] != values["callback_active_errors"] + values["callback_stopping_errors"]:
        raise ValueError("callback total does not reconcile with active and stopping")
    expected_typed = sum(values[key] for key in (
        "callback_stopping_invalid_run_state", "callback_stopping_enqueue_during_reset",
        "callback_stopping_disposal_pending",
    ))
    typed = expected_typed + values["callback_stopping_queue_invalidated"]
    if values["callback_expected_stopping_errors"] != expected_typed:
        raise ValueError("expected stopping total does not reconcile with typed reasons")
    if values["callback_stopping_errors"] != typed + values["callback_stopping_unclassified"]:
        raise ValueError("stopping total does not reconcile")
    if values["callback_unexpected_errors"] != (
        values["callback_active_errors"] + values["callback_stopping_queue_invalidated"]
        + values["callback_stopping_unclassified"]
    ):
        raise ValueError("unexpected total does not reconcile")
    return values


def passed(line: str) -> bool:
    try:
        values = parse_stats(line)
    except ValueError:
        return False
    return (values["frames_rendered"] > 0 and values["drops"] == 0 and values["queue_stop_errors"] == 0
            and values["queue_dispose_errors"] == 0 and values["callback_unexpected_errors"] == 0
            and values["callback_errors"] == values["callback_expected_stopping_errors"])
