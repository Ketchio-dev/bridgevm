#!/usr/bin/env python3
"""Summarise the app's pacing records: what the live display window assigned to its layer and how ordered input kept up. Read-only.

    app_pacing_diagnostics.py [--json] FILE

FILE is an app-pacing.log the app wrote as a runtime session ended (logs/hvf in the VM bundle). The file is read once through a no-follow descriptor (a missing, linked, irregular or oversized file reads
as empty). It refuses records whose counters do not reconcile and prints the records with a summary, or with --json
their fields by prefix.

Exit 0 with reconciled records. Exit 1, with the reason on stderr, when the file holds no app pacing records (a run
from before them, a session that recorded nothing) or a record does not reconcile; 2 on usage. It reports only: no
gate requires the records or reads their values.
"""

from __future__ import annotations

import json
from pathlib import Path
import sys

import hvf_app_pacing as APP
from hvf_app_pacing import DISPLAY_PREFIX, INPUT_PREFIX, PacingError
from hvf_run_log import read_run_log

LIMIT = 1 << 20


def records(raw: bytes) -> dict[str, dict]:
    if not raw:
        raise PacingError("no app pacing records (missing, linked, irregular or oversized file)")
    return APP.read_file(raw)


def share(part: int, whole: int) -> str:
    return f"{100 * part / whole:.1f}%" if whole else "-"


def spread(names: tuple, counts: list[int]) -> str:
    total = sum(counts)
    return " ".join(f"{name}:{share(count, total)}" for name, count in zip(names, counts)) + f" of {total}"


def summary(found: dict[str, dict]) -> list[str]:
    d, i = found[DISPLAY_PREFIX], found[INPUT_PREFIX]
    period = (f"frame period {d['period_min_us'] / 1000:.3f}-{d['period_max_us'] / 1000:.3f} ms "
              f"({1e6 / d['period_max_us']:.1f}-{1e6 / d['period_min_us']:.1f} Hz)" if d["period_min_us"] else
              "no frame period")
    holds = [d[f"hold_{n}"] for n in range(1, 7)] + [d["hold_gt_6"]]
    ages = [d[field] for field in APP.DISPLAY_FIELDS[18:24]]
    depths = [i[field] for field in APP.INPUT_FIELDS[7:12]]
    rtts = [i[field] for field in APP.INPUT_FIELDS[13:19]]
    assignments = (f"layer assignments: {d['presented'] + d['between_ticks']} ({d['presented']} on ticks, "
                   f"{d['between_ticks']} between ticks)" if "between_ticks" in d else
                   f"layer assignments: {d['presented']} on ticks, between ticks not recorded")
    lines = [
        f"display: {d['ticks']} ticks, {period}; {d['missed_vsyncs']} vsyncs missed, longest tick gap "
        f"{d['max_tick_gap_ms']} ms",
        assignments,
        f"display ticks: new {d['presented']} ({share(d['presented'], d['ticks'])} of ticks), repeated {d['repeated']}, "
        f"busy {d['busy']}, unmapped {d['unmapped']}; first {d['first_frames']}, "
        f"never assigned {d['skipped']}",
        "display holds in vsyncs: " + spread(("1", "2", "3", "4", "5", "6", ">6"), holds),
        "display content age at its target vsync: " + spread(("<=8ms", "<=17ms", "<=33ms", "<=50ms", "<=100ms", ">100ms"), ages)
        + f", unknown {d['age_unknown']}, oldest {d['max_age_us'] / 1000:.3f} ms",
        f"main thread: {d['stalls_gt_50ms']} stalls over 50 ms, longest stretch {d['max_stall_ms']} ms; "
        f"longest display tick {d['max_work_us'] / 1000:.3f} ms",
        f"ordered input: {i['queued']} queued ({i['coalesced']} coalesced), {i['legacy']} legacy, {i['refused']} refused; "
        f"{i['sent']} sent, {i['inserted']} inserted, {i['discarded']} discarded",
        "ordered input depth: " + spread(("1", "2", "<=4", "<=16", ">16"), depths) + f", deepest {i['max_depth']}",
        "ordered input round trip: " + spread(("<=10ms", "<=20ms", "<=50ms", "<=100ms", "<=250ms", ">250ms"), rtts)
        + f", longest {i['max_rtt_ms']} ms",
    ]
    return lines


def main(argv: list[str]) -> int:
    as_json = argv[:1] == ["--json"]
    if len(argv) != 1 + as_json or argv[-1].startswith("-"):
        print("usage: app_pacing_diagnostics.py [--json] FILE", file=sys.stderr)
        return 2
    try:
        found = records(read_run_log(Path(argv[-1]), LIMIT))
    except PacingError as error:
        print(f"app pacing diagnostics: {error}", file=sys.stderr)
        return 1
    if as_json:
        print(json.dumps(found))
    else:
        printed = [APP.record(prefix, values) for prefix, values in found.items() if prefix in APP.RECORDS]
        print("\n".join(printed + summary(found)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
