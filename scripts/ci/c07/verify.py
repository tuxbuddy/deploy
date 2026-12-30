"""Match C07 browser observations to the frozen B08 cluster/node archive, offline."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import runpy
import subprocess

HERE = Path(__file__).resolve().parent
B08 = HERE.parent / "b08"
BASE_SHA = "0694c69a83ac4f808800117e246048a320480ad33a374c58fd6eea4db68f5646"
REPORT_SHA = "9a61ae971860f62c4abd60e3dbf2b78fdce0481ba5b38f2d9f330932090c05ff"
UI = "77c0803d58a379dd7a5ae1536199faa5d71b809a"
REFUSED = {
    "unbound", "ambiguous", "expired", "rebuilt", "revoked", "moved", "stopped",
    "replay", "unavailable", "unknown", "short-id", "history", "wrong-site",
}
CHANGED = {
    "source", "registration", "anchor", "revision", "namespace", "root_uid", "replica_set_uid",
    "pod_uid", "container", "from_ns", "at_ns", "until_ns", "duplicate",
}


def require(condition, label):
    if not condition:
        raise ValueError(label)


def digest(fields):
    return hashlib.sha256(json.dumps(fields, separators=(",", ":")).encode()).hexdigest()


def utc(ns):
    sec, rest = divmod(ns, 1_000_000_000)
    return datetime.fromtimestamp(sec, timezone.utc).strftime("%Y-%m-%d %H:%M:%S.") + f"{rest:09}"


def duration(ms):
    return type(ms) is int and ms >= 0


def compare(base, report):
    # Run the sampling checks first. A missing sample must not count as a UI refusal.
    score = runpy.run_path(str(B08 / "verify.py"))["evaluate"](base)
    require(score["hits"] == score["expected"] == 9 and score["contrast"]
            and score["unauthorized"] == 0 and not score["late_rebound"], "B08 incomplete")
    rows = report["paths"]
    require(len(rows) == 9 and len({p["case"] for p in rows}) == 9, "observation count")
    paths = {p["case"]: p for p in rows}
    sites = {}
    for i, row in enumerate(base["cases"], 1):
        key, site, obj = row["case"], row["site"], row["expected"]
        require(key in paths, key)
        p = paths[key]
        at = row["node"]["at_ns"]
        host = base["sites"][site]["hosts"][obj["node"]]["host_ref"]
        origin = digest([obj["root_uid"], obj["replica_set_uid"], obj["pod_uid"],
                         utc(row["start_ns"]), utc(at), utc(row["end_ns"])])
        delta = row["node"]["nr_throttled"] - row["before"]["nr_throttled"]
        target = digest([host, obj["container_id"], str(delta)])
        require(p["cluster"] == site and p["at_ns"] == str(at), "cluster or time " + key)
        require(p["evidence"] == f"E{i:02}" and p["result"] == target, "host or instance " + key)
        require(p["object"] == p["returned"] == origin, "return context " + key)
        require(duration(p["open_ms"]) and duration(p["back_ms"]), "duration " + key)
        sites.setdefault(site, []).append(key)
    refused = report["refused"]
    require(len(refused) == len(REFUSED) and {r["reason"] for r in refused} == REFUSED
            and all(duration(r["ms"]) for r in refused), "refusal coverage")
    require(len(report["altered"]) == len(CHANGED) and set(report["altered"]) == CHANGED, "mutations")
    for name, count in (("lateIgnored", 2), ("returnRefused", 2), ("wrong", 0),
                        ("disclosures", 0), ("externalRequests", 0)):
        require(type(report[name]) is int and report[name] == count, name)
    return dict(sampled=score["hits"], missed=score["missed"], paired=len(paths), sites=sites,
                refused=len(refused), wrong=report["wrong"], disclosed=report["disclosures"])


def verify(workspace=None):
    source = (B08 / "sample.json").read_bytes()
    report = (HERE / "report.json").read_bytes()
    require(hashlib.sha256(source).hexdigest() == BASE_SHA, "changed B08 input")
    require(hashlib.sha256(report).hexdigest() == REPORT_SHA, "changed C07 report")
    if workspace is not None:
        checkout = workspace / "kubuddy-frontend"
        if not checkout.is_dir():
            checkout = workspace / "ku-frontend"
        upstream = subprocess.check_output(
            ["git", "-C", str(checkout), "show", UI + ":tools/c07/report.json"])
        require(upstream == report, "browser archive differs")
    return compare(json.loads(source), json.loads(report))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--workspace", type=Path, help="also read the pinned kubuddy-frontend git object")
    print(json.dumps(verify(parser.parse_args().workspace), indent=2))
