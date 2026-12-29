#!/usr/bin/env python3
"""Offline observer timer for five first-time participants. No network or free-text personal data."""
import argparse
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import statistics
import time

PEOPLE = tuple(f"P{i:02d}" for i in range(1, 6))
STAGES = ("install", "evidence", "manual", "assisted")
OUTCOMES = ("verified", "incorrect", "blocked", "withdrawn")
BLOCKS = ("none", "download", "setup", "login", "navigation", "permissions", "data",
          "target", "evidence", "interpretation", "model", "other")
VERSION = "duty-trial/v1"
INSTALL_SOURCES = ("download", "offline")


def require(cond, msg):
    if not cond:
        raise ValueError(msg)


def assignment(person, stage):
    """Counterbalance both order and which of two matched variants uses AI."""
    require(person in PEOPLE and stage in STAGES, "unknown participant or stage")
    if stage in ("install", "evidence"):
        return stage, None
    index = PEOPLE.index(person)
    first = ("manual", "assisted")[index % 2]
    variant = "AB"[(index // 2 + int(stage == "assisted")) % 2]
    return variant, 1 if stage == first else 2


def path_for(folder, who, phase, part):
    require(who in PEOPLE and phase in STAGES, "invalid trial")
    return folder / f"{who}-{phase}.{part}.json"


def write_new(path, data):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(data, stream, ensure_ascii=False, sort_keys=True, indent=2)
        stream.write("\n")


def read(path):
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


def clock():
    return time.time_ns(), time.monotonic_ns()


def begin(folder, who, stage, confirmed, install_source=None):
    require(confirmed is True, "observer must confirm a consenting first-time non-developer")
    variant, order = assignment(who, stage)
    require(install_source is None or (stage == "install" and install_source in INSTALL_SOURCES),
            "install source is only valid for installation")
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    for phase in STAGES:
        old = path_for(folder, who, phase, "start")
        done = path_for(folder, who, phase, "end")
        require(not old.exists() or done.exists(), "finish the active stage first")
        require(not done.exists() or phase != stage, "keep the original outcome")
    if order == 2:
        other = "manual" if stage == "assisted" else "assisted"
        require(path_for(folder, who, other, "end").exists(), "follow the assigned order")
    wall, tick = clock()
    record = dict(schema=VERSION, participant=who, stage=stage, human_confirmed=True,
                  variant=variant, order=order, wall_ns=wall, tick_ns=tick)
    if install_source is not None:
        record["install_source"] = install_source
    write_new(path_for(folder, who, stage, "start"), record)
    result = dict(participant=who, stage=stage, variant=variant, order=order,
                  started=datetime.fromtimestamp(wall / 1e9, timezone.utc).isoformat())
    if install_source is not None:
        result["install_source"] = install_source
    return result


def verify_start(record, who, stage):
    variant, order = assignment(who, stage)
    require(isinstance(record, dict) and record.get("schema") == VERSION
            and record.get("human_confirmed") is True and record.get("participant") == who
            and record.get("stage") == stage and record.get("variant") == variant
            and record.get("order") == order, "inconsistent observation identity")
    require("install_source" not in record or (stage == "install" and record["install_source"] in INSTALL_SOURCES),
            "invalid install source")
    for key in ("wall_ns", "tick_ns"):
        require(type(record.get(key)) is int and record[key] > 0, "invalid timestamp")


class ClockChanged(ValueError):
    """Both readings exist but they do not describe a reliable duration."""


def elapsed(start, end):
    for key in ("wall_ns", "tick_ns"):
        require(type(end.get(key)) is int and end[key] > 0, "invalid timestamp")
    span = end["tick_ns"] - start["tick_ns"]
    wall_span = end["wall_ns"] - start["wall_ns"]
    if span <= 0 or wall_span <= 0 or abs(wall_span - span) > 2_000_000_000:
        raise ClockChanged("clock changed or machine slept during trial")
    return span / 1e9


def finish(folder, who, stage, outcome, block):
    wall, tick = clock()
    start = read(path_for(folder, who, stage, "start"))
    verify_start(start, who, stage)
    require(outcome in OUTCOMES and block in BLOCKS, "invalid outcome")
    require(outcome not in ("incorrect", "blocked") or block != "none", "record the blocking step")
    end = dict(**{k: start[k] for k in ("schema", "participant", "stage", "variant", "order")},
               outcome=outcome, block=block, wall_ns=wall, tick_ns=tick)
    if "install_source" in start:
        end["install_source"] = start["install_source"]
    result = dict(participant=who, stage=stage, outcome=outcome)
    try:
        result["elapsed_sec"] = round(elapsed(start, end), 3)
    except ClockChanged:
        # Preserve the observer's judgment. Close the attempt exactly once so
        # subsequent stages can run, even if the timer host went to sleep.
        end.update(outcome="invalid_clock", observed_outcome=outcome)
        result.update(outcome="invalid_clock", observed_outcome=outcome, elapsed_sec=None)
    write_new(path_for(folder, who, stage, "end"), end)
    return result


def observation(start, end):
    require(isinstance(end, dict) and all(start[k] == end.get(k)
            for k in ("schema", "participant", "stage", "variant", "order")), "invalid trial result")
    require("install_source" in start or "install_source" not in end, "unexpected install source")
    require(start.get("install_source") == end.get("install_source"), "install source changed")
    invalid = end.get("outcome") == "invalid_clock"
    require(("observed_outcome" in end) == invalid, "invalid clock marker")
    outcome = end["observed_outcome"] if invalid else end.get("outcome")
    require(outcome in OUTCOMES and end.get("block") in BLOCKS, "invalid outcome")
    require(outcome not in ("incorrect", "blocked") or end["block"] != "none", "missing blocking step")
    try:
        seconds = elapsed(start, end)
    except ClockChanged:
        require(invalid, "unmarked clock error")
        return dict(observed_outcome=outcome, block=end["block"], seconds=None)
    require(not invalid, "valid time marked as invalid")
    return dict(outcome=outcome, block=end["block"], seconds=seconds)


def stats(observations):
    seconds = sorted(row["seconds"] for row in observations.values() if row["outcome"] == "verified")
    return dict(completed=len(observations), verified=len(seconds),
                median_verified_sec=statistics.median(seconds) if seconds else None,
                p90_verified_sec=seconds[math.ceil(.9 * len(seconds)) - 1] if seconds else None)


def report(folder):
    rows = {key: {} for key in STAGES}
    invalid = {key: {} for key in STAGES}
    pending = []
    for who in PEOPLE:
        previous = {}
        for stage in STAGES:
            a, b = [path_for(folder, who, stage, key) for key in ("start", "end")]
            if not a.exists():
                require(not b.exists(), "orphaned end record")
                continue
            start = read(a)
            verify_start(start, who, stage)
            if not b.exists():
                pending.append(f"{who}-{stage}")
                continue
            end = read(b)
            item = observation(start, end)
            if stage == "install":
                item["install_source"] = start.get("install_source", "unclassified")
            if item["seconds"] is None:
                invalid[stage][who] = item
            else:
                rows[stage][who] = item
            if start["order"]:
                previous[start["order"]] = (start["wall_ns"], end["wall_ns"])
        if 2 in previous:
            require(1 in previous, "missing first stage")
            if who not in invalid["manual"] and who not in invalid["assisted"]:
                require(previous[1][1] <= previous[2][0], "invalid paired order")
    summary = {}
    for stage, observations in rows.items():
        summary[stage] = dict(**stats(observations), outcomes=observations, invalid_timing=invalid[stage])
    # Keep pre-existing records readable. Never infer download time from the
    # duration, and never average an offline install into a download cohort.
    install = summary["install"]
    install["by_source"] = {
        source: stats({k: v for k, v in rows["install"].items() if v["install_source"] == source})
        for source in (*INSTALL_SOURCES, "unclassified")
    }
    if sum(group["completed"] > 0 for group in install["by_source"].values()) > 1:
        install.update(median_verified_sec=None, p90_verified_sec=None)
    timely = sum(r["outcome"] == "verified" and r["seconds"] <= 600 for r in rows["evidence"].values())
    enough = len(rows["evidence"]) == len(PEOPLE)
    summary["evidence"].update(verified_in_10_min=timely, four_of_five=timely >= 4 if enough else None)
    paired = {}
    for who in PEOPLE:
        manual = rows["manual"].get(who)
        assisted = rows["assisted"].get(who)
        if manual and assisted and manual["outcome"] == assisted["outcome"] == "verified":
            paired[who] = round(manual["seconds"] - assisted["seconds"], 6)
    return dict(schema=VERSION, source="observer_timer", expected=len(PEOPLE), pending=pending,
                stages=summary, paired_correct=len(paired), manual_minus_assisted_sec=paired,
                median_saved_sec=statistics.median(paired.values()) if paired else None)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, required=True, help="private folder for one build and cohort")
    cmds = parser.add_subparsers(dest="command", required=True)
    cmds.add_parser("report")
    start = cmds.add_parser("start")
    stop = cmds.add_parser("stop")
    for cmd in (start, stop):
        cmd.add_argument("participant", choices=PEOPLE)
        cmd.add_argument("stage", choices=STAGES)
    start.add_argument("--confirm-human", action="store_true")
    start.add_argument("--install-source", choices=INSTALL_SOURCES,
                       help="installation only, download included or pre-staged offline package")
    stop.add_argument("outcome", choices=OUTCOMES)
    stop.add_argument("--block", choices=BLOCKS, default="none")
    opts = parser.parse_args()
    try:
        if opts.command == "report":
            result = report(opts.dir)
        elif opts.command == "start":
            result = begin(opts.dir, opts.participant, opts.stage, opts.confirm_human, opts.install_source)
        else:
            result = finish(opts.dir, opts.participant, opts.stage, opts.outcome, opts.block)
    except (OSError, ValueError, TypeError, KeyError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
