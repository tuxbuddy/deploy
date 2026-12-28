"""Recompute the trial counts without access to the clusters or credentials."""
from datetime import datetime
import json
from pathlib import Path
import re
import sys

PLAN = (("control", "b"), ("pulse", "a"), ("control-after", "b"),
        ("rebuilt", "a"), ("rescheduled", "a"), ("short", "b"),
        ("new-root", "b"), ("still-authorized", "b"), ("re-enabled", "a"))
CHAIN = ("registration", "namespace", "root_uid", "replica_set_uid", "pod", "pod_uid", "node")
S = 10**9


def check(ok, label):
    if not ok:
        raise ValueError(label)


def present(s):
    return isinstance(s, str) and bool(s.strip())


def positive(t):
    return type(t) is int and t > 0


def distinct(values, label):
    values = list(values)
    check(all(map(present, values)) and len(set(values)) == len(values), label)


def node_matches(sample, truth):
    return all(present(truth[k]) and sample.get(field) == truth[k] for k, field in (
        ("pod_uid", "pod_uid"), ("container_id", "container_id"),
        ("pod", "pod_name"), ("namespace", "namespace"))) and sample.get("container_name") == "app"


def classify(row):
    """A timeout or refusal on an authorized case remains a miss."""
    ref, sdk = row["expected"], row["sdk"]
    start, end = row["start_ns"], row["end_ns"]
    before, after = row["before"], row["node"]
    if not sdk or not before or not after:
        return "miss"
    if (any(not present(sdk.get(k)) for k in CHAIN) or
            any(not present(x.get(k)) for x in (before, after) for k in (
                "pod_uid", "pod_name", "container_id", "namespace", "container_name"))):
        return "miss"
    if (any(ref[k] != sdk[k] for k in CHAIN) or
            not all(node_matches(sample, ref) for sample in (before, after))):
        return "wrong"
    ts = [sdk.get(k) for k in ("synced_at", "observed_at", "checked_at")]
    if not all(map(positive, ts)):
        return "miss"
    sync, observed, checked = ts
    if (sdk.get("health") not in ("matched", "unknown", "pending", "drift") or
            not present(sdk.get("reason")) or not -3 <= checked - sync <= 90 or
            not -3 <= checked - observed <= 15 or
            not start // S <= observed <= checked + 3 or
            not start // S <= checked <= end // S or observed > end // S or
            not start <= before["at_ns"] < after["at_ns"] <= end):
        return "miss"
    return "hit"


def evaluate(report):
    check(report["schema"] == "b08/v1" and report["cleaned"] is True, "schema/cleanup")
    sites = report["sites"]
    check(set(sites) == set(report["audit"]) == {"a", "b"}, "sites")
    for field in ("anchor", "registration"):
        distinct((x[field] for x in sites.values()), field)
    check(present(report["source"]) and present(report["versions"]["kind"]), "source/runner")
    hosts = [x for s in sites.values() for x in s["hosts"].values()]
    check(len(sites["a"]["hosts"]) == 2 and len(sites["b"]["hosts"]) == 1, "host count")
    for field in ("node_uid", "host_ref"):
        distinct((x[field] for x in hosts), field)
    distinct((name for site in sites.values() for name in site["hosts"]), "node names")
    check(all(present(x["kernel"]) and present(x["runtime"]) for x in hosts), "host metadata")
    for counts in report["audit"].values():
        check("list" in counts and all(positive(v) and k in {"get", "list", "watch"}
                                       for k, v in counts.items()), "non-read request or missing audit")
    for k in ("sdk", "plugin", "deploy"):
        check(re.fullmatch(r"[a-f0-9]{40}", report["versions"][k]), "unversioned checkout")
    for k in ("nodes", "service", "postgres"):
        check(re.fullmatch(r"[^ ]+@sha256:[a-f0-9]{64}", report["versions"][k]), "mutable image")
    check(set(report["warmup"]) == {"a", "b", "new-root"} and
          all(map(positive, report["warmup"].values())), "warmup")
    rows = report["cases"]
    check([(r["case"], r["site"]) for r in rows] == list(PLAN), "incomplete or duplicate plan")
    previous = 0
    table = {}
    truth = {}
    for row in rows:
        name, site, ref = row["case"], sites[row["site"]], row["expected"]
        check(ref["registration"] == site["registration"] and ref["node"] in site["hosts"] and
              ref["namespace"] == "phase-b" and ref["pod"] == "panel-0" and
              re.fullmatch(r"[a-f0-9]{64}", ref["container_id"]) and
              all(present(ref[k]) for k in CHAIN), name + " reference")
        birth = datetime.fromisoformat(row["created_at"].replace("Z", "+00:00"))
        check(positive(row["start_ns"]) and positive(row["end_ns"]) and
              birth.tzinfo and birth.timestamp() * S <= row["start_ns"] and
              previous < row["start_ns"] < row["end_ns"], name + " bounds")
        previous = row["end_ns"]
        truth[name] = ref
        result = classify(row)
        delta = None
        if row["before"] and row["node"]:
            for stage in ("before", "node"):
                node = row[stage]
                check(node["disabled_resolved"] is False, "disabled CRI must return no identity")
                for k in ("nr_throttled", "throttled_usec", "usage_usec"):
                    check(type(node[k]) is int and node[k] >= 0 and row["before"][k] <= row["node"][k],
                          name + " counter reset")
            delta = row["node"]["nr_throttled"] - row["before"]["nr_throttled"]
        table[name] = {"result": result, "delta_throttled": delta}
    check(truth["control"] == truth["control-after"] and truth["new-root"] == truth["still-authorized"]
          and truth["rescheduled"] == truth["re-enabled"], "unstable control")
    for k in ("pod_uid", "replica_set_uid", "container_id"):
        distinct((truth[n][k] for n in ("control", "pulse", "rebuilt", "rescheduled", "short", "new-root")), k)
    check(truth["control"]["root_uid"] == truth["short"]["root_uid"] and
          truth["pulse"]["root_uid"] == truth["rebuilt"]["root_uid"] == truth["rescheduled"]["root_uid"],
          "unexpected root change")
    distinct((truth[n]["root_uid"] for n in ("control", "pulse", "new-root")), "root reuse")
    check(truth["pulse"]["node"] == truth["rebuilt"]["node"] != truth["rescheduled"]["node"],
          "placement unchanged")
    short, new = rows[5:7]
    born = datetime.fromisoformat(short["created_at"].replace("Z", "+00:00")).timestamp()
    lifetime = (report["short_deleted_ns"] / S) - born
    late = report["late"]
    check(0 < lifetime <= 60 and short["end_ns"] < report["short_deleted_ns"] < new["start_ns"] and
          new["end_ns"] <= late["received_ns"], "short lifetime or late window")
    check(late["old"] == short["node"] and late["current"] == truth["new-root"] and
          node_matches(late["old"], truth["short"]) and not node_matches(late["old"], late["current"]),
          "late event cannot be attributed to the new Pod")
    # A negative must be explicit. An unrelated transport failure is not proof of revocation.
    denials = {"revoked": {"code": 40101}, "cross_registration": {"rejected": True, "reason": "credential"}}
    refused = sum(report[k] == proof for k, proof in denials.items())
    check(refused == len(denials) and report["cross_registration"]["rejected"] is True,
          "no proof of refusal")
    outcomes = [x["result"] for x in table.values()]
    pulse = table["pulse"]["delta_throttled"]
    controls = [table[n]["delta_throttled"] for n in ("control", "control-after")]
    contrast = (pulse is not None and None not in controls and pulse > max(controls))
    return dict(expected=len(PLAN), hits=outcomes.count("hit"), missed=outcomes.count("miss"),
                wrong=outcomes.count("wrong"), refusals=refused, unauthorized=len(denials) - refused,
                late_rebound=node_matches(late["old"], late["current"]),
                short_lifetime_upper_s=round(lifetime, 3), contrast=contrast, cases=table)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 verify.py RESULT.json")
    try:
        score = evaluate(json.loads(Path(sys.argv[1]).read_text()))
    except (KeyError, TypeError, AttributeError, ValueError, OSError, OverflowError) as exc:
        sys.exit("invalid B08 record: " + str(exc))
    print(json.dumps(score, indent=2))
    if score["hits"] != score["expected"] or not score["contrast"]:
        sys.exit("insufficient B08 evidence")
