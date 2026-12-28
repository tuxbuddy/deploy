"""Recompute C02 from the isolated trials, including failed reads and lost writes."""
import argparse
from collections import Counter
from itertools import groupby
import json
from pathlib import Path
import re

from api import ART, NOTE, PACKAGE, FILENAME
from cluster import CONFIG, KINDEST, ROOT, SERVICE, SOURCES, require, sha
import retest

ARCHIVE = ROOT / "docs/reports/c02"
PHYSICAL = ("artifact", "attachment", "repomd", "primary", "payload")
LAYOUTS = ("local", "shared")
RETEST_SHA = "6b4df7ba28edc9742101f6b0e19ea74a4fddce06ac7e1b880c827b445e3bf8c2"


def digest(value):
    return bool(re.fullmatch(r"[0-9a-f]{64}", value))


def verify_placement(result):
    local = result["layout"] == "local"
    rows = result["placements"]
    peer = "data-repaired" if local else "shared"
    order = [("db-first", 3, "db-first"), ("cache-first", 3, None),
             ("writer", 1, "data-a" if local else "shared"), ("peer", 2, "data-b" if local else "shared")]
    if local:
        order.extend([("recover", 2, peer), ("peer", 2, peer)])
    order.extend([("db-new", 4, "db-new"), ("cache-new", 4, None), ("peer", 2, peer)])
    require([(r["pod"], r["worker"], r["claim"]) for r in rows] == order, "wrong pod, volume or worker")
    ids = {}
    for row in rows:
        claim, pod = row["claim"], row["pod"]
        expected = "ReadWriteMany" if claim == "shared" else "ReadWriteOnce" if claim else "emptyDir"
        require(row["mode"] == expected and row["pinned"] is (expected == "ReadWriteOnce"), "wrong affinity")
        group = "app" if pod in ("writer", "peer") else pod.split("-")[0]
        value = row["image_id"]
        require(re.fullmatch(r"sha256:[0-9a-f]{64}", value) and ids.setdefault(group, value) == value,
                "unexpected image substitution")


def files(result):
    refs, checks = result["objects"], result["file_checks"]
    steps = {"writer", "peer", "after_cut", "after_file_recovery", "after_database"}
    require(set(checks) == steps and set(refs) == set(PHYSICAL) | {"advertised"}, "incomplete object matrix")
    require(digest(result["revision"]) and all(digest(x["sha256"]) for x in refs.values()), "missing checksums")
    for name, content in (("artifact", ART), ("attachment", NOTE), ("payload", PACKAGE), ("advertised", PACKAGE)):
        require(refs[name]["sha256"] == sha(content), "wrong fixture")
    location = f"uploads/{sha(PACKAGE)[:12]}-{FILENAME}"
    prefix = "/repo/1/current/"
    href = ("packages/" if "source_test" in result else "") + location
    require(refs["advertised"]["path"] == prefix + href
            and refs["payload"]["path"] == prefix + "packages/" + location
            and refs["repomd"]["path"] == prefix + "repodata/repomd.xml"
            and refs["primary"]["path"] == prefix + "repodata/primary.xml.gz"
            and refs["artifact"]["path"] == "/api/v1/artifacts/1/download"
            and refs["attachment"]["path"] == "/api/v1/ai/attachments/1/download", "wrong probe path")
    counts = {}
    for stage, observations in checks.items():
        require(set(observations) == set(refs), "missing read")
        for name, row in observations.items():
            ok = row["http"] == 200 and row["sha256"] == refs[name]["sha256"]
            require(row["matches"] is ok and (ok or (row["http"] == 404 and row["sha256"] is None)),
                    "failed or mislabelled byte verification")
        count = counts[stage] = sum(observations[k]["matches"] for k in PHYSICAL)
        if stage in ("writer", "after_file_recovery", "after_database"):
            require(count == len(PHYSICAL), "incomplete baseline or restoration")
    return dict(storage_matches=counts, advertised_http={k: row["advertised"]["http"] for k, row in checks.items()},
                advertised_matches=sum(row["advertised"]["matches"] for row in checks.values()))


def verify_tasks(result):
    db = result["database"]
    def key(item, description):
        require(item["label"] == description and item["attempt"] == 1 and item["agent"] == result["history"]["agent"],
                "wrong task identity")
        return [str(item[k]) for k in ("id", "attempt", "agent", "target")] + ["success", "success", description]

    base = key(result["history"], "base")
    late = key(db["late"], "after-backup")
    new = key(db["new"], "fresh")
    before = db["before"]
    require(len(before) == 3 and before[0] == base and before[2] == late
            and before[1][1:3] == base[1:3] and before[1][4:] == ["success", "success", "between"],
            "missing pre-fault success")
    require(db["restored"] == before[:2] and db["late_http"] == 404 and db["final"] == before[:2] + [new],
            "historical rows or new write not reconciled")
    for stage in ("before", "restored", "final"):
        rows = db[stage]
        require(all(len(row) == 7 and min(map(int, row[:4])) > 0 for row in rows)
                and all(len({r[col] for r in rows}) == len(rows) for col in (0, 3)), "duplicate task or target")
    return dict(pre_fault=len(before), restored=len(db["restored"]), lost_labels=[late[-1]],
                fresh_writes=1, reused_task_id=late[0] == new[0], reused_target_id=late[3] == new[3])


def ordered(record, fields):
    seq = [record[k] for k in fields.split()]
    require(seq == sorted(seq) and min(seq) > 0, "invalid time ordering")
    return seq


def traffic(rows, start, end):
    subset = [r for r in rows if start <= r[0] < end]
    counts = Counter(r[2] for r in subset)
    # Start-to-end bracket between the good response before the first bad
    # sample and the next good response after the last bad one. Not downtime.
    failures = [i for i, r in enumerate(rows) if start <= r[0] < end and r[2] != 200]
    bracket = None
    stable_after = None
    if failures:
        first, last = failures[0], failures[-1]
        require(first and last + 1 < len(rows) and rows[first-1][2] == rows[last+1][2] == 200, "open failure window")
        bracket = rows[last+1][1] - rows[first-1][0]
        stable_after = rows[last+1][1] - start
    streak = max((sum(1 for _ in batch) for bad, batch in groupby(subset, lambda r: r[2] != 200) if bad),
                 default=0)
    return dict(probes=len(subset), http_ok=counts[200], timeout=counts[-1], transport=counts[0],
                server_error=counts[500], failure_bracket_ms=bracket, first_ok_after_last_failure_ms=stable_after,
                max_consecutive_failures=streak)


def timing(record, fields):
    values = ordered(record, fields)
    return {k + "_ms": value - values[0] for k, value in zip(fields.split()[1:], values[1:])}


def summarize(result):
    if "source_test" in result:
        require(result["source_test"] == retest.inputs() and result["candidate"] is None
                and digest(result["binary"]) and result["binary"] != SERVICE, "mixed source control and release")
    else:
        require(result["candidate"] == "0.4.3-rc.1" and result["binary"] == SERVICE, "wrong release")
    require(result["layout"] in LAYOUTS and result["template"] == CONFIG
            and result["images"] == SOURCES and result["kind_image"] == KINDEST
            and result["nodes"] == ["v1.31.0"] * 4 and result["kind_version"].endswith("linux/arm64")
            and result["versions"] == {"postgres": "16.16", "redis": "7.4.12"}, "mixed candidate or platform")
    verify_placement(result)
    objects = files(result)
    tasks = verify_tasks(result)
    a, d = result["application"], result["database"]
    require(a["worker"] == 1 and d["worker"] == 3 and result["clock"] == "monotonic_ms"
            and d["failed_workers_stayed_off"] is True and result["cleaned"] is True, "missing fault or cleanup")
    extra = " file_restore_begin file_restore_end" if result["layout"] == "local" else ""
    require(bool(extra) == ("file_restore_begin" in a or "file_restore_end" in a), "unknown file recovery")
    t_app = timing(a, "start stopped withdrawn history_stable" + extra + " files_verified traffic_verified")
    t_db = timing(d, "start stopped new_state_ready cold_cache cache_rw restore_begin restore_end sql_verified "
                     "rerouted app_login history_stable business_verified final_traffic")
    first, second = d["snapshots"]
    for snapshot in (result["file_backup"], first, second):
        require(snapshot["start"] < snapshot["end"] and digest(snapshot["sha256"]) and snapshot["size"] > 256,
                "unverified copy")
    require(d["cycle_ms"] == 60_000 and 60_000 <= second["start"] - first["start"] < 61_000
            and a["traffic_verified"] <= first["start"] < first["end"] < second["start"]
            and first["sha256"] != second["sha256"] and second["end"] < d["last_write"] < d["start"]
            and result["file_backup"]["end"] <= a["start"], "backup cycle or recovery point unclear")
    rows = result["traffic"]
    require(all(s <= e and status in (200, 0, -1, 500) for s, e, status in rows)
            and all(480 <= y[0]-x[1] <= 1000 for x, y in zip(rows, rows[1:])), "missing traffic samples")
    require(sum(e < a["start"] and r == 200 for _, e, r in rows) >= 4, "no traffic baseline")
    for left, right in [(a["withdrawn"], a["history_stable"]), (a["files_verified"], a["traffic_verified"]),
                        (d["app_login"], d["history_stable"]), (d["business_verified"], d["final_traffic"])]:
        verified = [status for s, e, status in rows if left <= s <= e <= right]
        require(verified[-6:] == [200] * 6, "unstable recovery")
    return dict(layout=result["layout"], files=objects, tasks=tasks, application=t_app, database=t_db,
                restore_command_ms=d["restore_end"] - d["restore_begin"],
                snapshot_to_stop_ms=[d["start"] - second["end"], d["stopped"] - second["start"]],
                lost_write_age_ms=d["start"] - d["last_write"],
                until_withdrawal=traffic(rows, a["start"], a["withdrawn"]),
                traffic_app=traffic(rows, a["start"], a["traffic_verified"]),
                traffic_db=traffic(rows, d["start"], d["final_traffic"]),
                all_traffic=traffic(rows, rows[0][0], rows[-1][1]+1))


def archive(*, source=False):
    root = ARCHIVE / "retest" if source else ARCHIVE
    index = json.loads((root / "index.json").read_text())
    require(set(index) == set(LAYOUTS), "both layouts required")
    summaries = {}
    builds = set()
    for key in LAYOUTS:
        info = index[key]
        data = (root / (key + ".json")).read_bytes()
        row = json.loads(data)
        require(sha(data) == info["record_sha256"] and info["head"] == row["source"]
                and info["name"] == "c02-" + key and key == row["layout"], "mismatched archive")
        require(("source_test" in row) == source and (not source or row["binary"] == RETEST_SHA),
                "mislabelled source retest")
        builds.add((row["binary"], row["source"], info["run"]))
        summaries[key] = summarize(row)
    require(len(builds) == 1, "different builds or runs for local and shared")
    return summaries


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trial", nargs="?", type=Path, help="a fresh trial JSON, otherwise check the archive")
    opts = parser.parse_args()
    report = (summarize(json.loads(opts.trial.read_text())) if opts.trial
              else {"release": archive(), "source_retest": archive(source=True)})
    print(json.dumps(report, indent=2))
