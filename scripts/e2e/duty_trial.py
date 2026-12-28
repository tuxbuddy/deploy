#!/usr/bin/env python3
"""Offline observer timer for five first-time participants. No network or free-text personal data."""
import argparse
from datetime import datetime, timezone
import json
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


def begin(folder, who, stage, confirmed):
    require(confirmed, "observer must confirm a consenting first-time non-developer")
    variant, order = assignment(who, stage)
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
    write_new(path_for(folder, who, stage, "start"), record)
    return dict(participant=who, stage=stage, variant=variant, order=order,
                started=datetime.fromtimestamp(wall / 1e9, timezone.utc).isoformat())


def verify_start(record, who, stage):
    variant, order = assignment(who, stage)
    require(isinstance(record, dict) and record.get("schema") == VERSION
            and record.get("human_confirmed") is True and record.get("participant") == who
            and record.get("stage") == stage and record.get("variant") == variant
            and record.get("order") == order, "inconsistent observation identity")
    for key in ("wall_ns", "tick_ns"):
        require(type(record.get(key)) is int and record[key] > 0, "invalid timestamp")


def elapsed(start, end):
    for key in ("wall_ns", "tick_ns"):
        require(type(end.get(key)) is int and end[key] > start[key], "invalid clock order")
    span = end["tick_ns"] - start["tick_ns"]
    require(abs(end["wall_ns"] - start["wall_ns"] - span) <= 2_000_000_000,
            "clock changed or machine slept during trial")
    return span / 1e9


def finish(folder, who, stage, outcome, block):
    wall, tick = clock()
    start = read(path_for(folder, who, stage, "start"))
    verify_start(start, who, stage)
    require(outcome in OUTCOMES and block in BLOCKS, "invalid outcome")
    require(outcome not in ("incorrect", "blocked") or block != "none", "record the blocking step")
    end = dict(**{k: start[k] for k in ("schema", "participant", "stage", "variant", "order")},
               outcome=outcome, block=block, wall_ns=wall, tick_ns=tick)
    duration = elapsed(start, end)
    write_new(path_for(folder, who, stage, "end"), end)
    return dict(participant=who, stage=stage, outcome=outcome, elapsed_sec=round(duration, 3))


def report(folder):
    rows = {key: {} for key in STAGES}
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
            require(isinstance(end, dict) and all(start[k] == end.get(k)
                    for k in ("schema", "participant", "stage", "variant", "order"))
                    and end.get("outcome") in OUTCOMES and end.get("block") in BLOCKS,
                    "invalid trial result")
            require(end["outcome"] not in ("incorrect", "blocked") or end["block"] != "none",
                    "missing blocking step")
            duration = elapsed(start, end)
            if start["order"]:
                previous[start["order"]] = (start["wall_ns"], end["wall_ns"])
            rows[stage][who] = dict(outcome=end["outcome"], block=end["block"], seconds=duration)
        if 2 in previous:
            require(1 in previous and previous[1][1] <= previous[2][0], "invalid paired order")
    summary = {}
    for stage, observations in rows.items():
        valid = [v["seconds"] for v in observations.values() if v["outcome"] == "verified"]
        summary[stage] = dict(completed=len(observations), verified=len(valid),
                              median_verified_sec=statistics.median(valid) if valid else None,
                              outcomes=observations)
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
    stop.add_argument("outcome", choices=OUTCOMES)
    stop.add_argument("--block", choices=BLOCKS, default="none")
    opts = parser.parse_args()
    try:
        if opts.command == "report":
            result = report(opts.dir)
        elif opts.command == "start":
            result = begin(opts.dir, opts.participant, opts.stage, opts.confirm_human)
        else:
            result = finish(opts.dir, opts.participant, opts.stage, opts.outcome, opts.block)
    except (OSError, ValueError, TypeError, KeyError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
