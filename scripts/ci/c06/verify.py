"""Reconcile C06 review artifacts without deploying or enabling a sensor."""
import argparse
from collections import Counter
from datetime import datetime
import hashlib
import json
from pathlib import Path
import subprocess

HERE = Path(__file__).resolve().parent
PINS = {
    "manage-plugins": "b658f60d116a057f1a1c890b5c0919df815367d0",
    "manage-agent": "2f20a1d5f0c50f0c181cf167a7e024a999da3ca5",
    "manage-service": "c21315fd76807af4df52e2fb62aab287f4092354",
    "manage-frontend": "cdcb5bd3fdf4e171572b13e85a1dce48b98c6a59",
    "deploy": "e24f4a341b906a82491f5e984f1968c95b9b1002",
}
BUNDLE = "b32677ab576eef64aec79cc4867ed03dc6e16a34"
SAMPLES = "9f3aacd4c1a9cea33629156edeb08e8b138d5c9c24f339f40a75485a41a5a7ed"
FRAMES = "5d5dc78e580df56a0f812e0dfd7ee18c9c2137e802089f8578ab9364306bcd25"
VISIBLE = "46cabcf29cf3ae43dbb46d866c4ad66306bdcd81e0b1f2059043cd1fc7266568"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def capture(root):
    """Only fixed git objects, including the old release tag. No checkout, fetch or execution."""
    def blob(repo, name, ref=None):
        return subprocess.check_output(["git", "-C", root / repo, "show", (ref or PINS[repo]) + ":" + name])

    candidate = json.loads(blob("deploy", "releases/candidate.json"))
    bundle = candidate["components"]["manage-plugins"]
    require(bundle["commit"] == BUNDLE and bundle["ref"] == "v0.2.0", "different candidate")
    shipped = subprocess.check_output(["git", "-C", root / "manage-plugins", "ls-tree", "-r",
                                      "--name-only", BUNDLE, "--", "security-sensor"])
    require(not shipped and b"security-sensor" not in blob("manage-plugins", "Makefile", BUNDLE),
            "candidate packaging changed")
    manifest = blob("manage-plugins", "security-sensor/security_sensor.yml")
    standalone = blob("manage-plugins", "security-sensor/security_sensor.conf.yml")
    require(manifest == blob("manage-agent", "internal/testdata/c06/security_sensor.yml"), "manifest drift")
    require(b"\nenable: false\n" in manifest and b"\n  enabled: false\n" in manifest
            and b"\nenabled: false\n" in standalone, "default changed")
    require(b"security_sensor:" not in blob("deploy", "configs/manage-service.yaml"), "recheck service keys")
    samples = blob("manage-plugins", "security-sensor/testdata/c06/samples.json")
    frames = blob("manage-agent", "internal/testdata/c06/frames.json")
    require(samples == blob("manage-agent", "internal/testdata/c06/samples.json")
            == blob("manage-service", "internal/app/testdata/c06/samples.json"), "different sample")
    require(frames == blob("manage-service", "internal/app/testdata/c06/frames.json"), "different host frames")
    visible = blob("manage-service", "internal/app/testdata/c06/visible.json")
    js = blob("manage-frontend", "review/c06/fixture.js")
    require(js == b"const fixture = " + visible.rstrip() + b";\n", "wrong UI projection")
    browser = json.loads(blob("manage-frontend", "review/c06/report.json"))
    meter = json.loads(blob("manage-agent", "docs/reports/c06/idle.json"))
    require(meter["manifest"] == sha(manifest), "different measured manifest")
    return dict(pins=PINS, release=candidate["release"], candidate_plugin=bundle["commit"],
                packaged=False, manifest=sha(manifest), standalone=sha(standalone), binary=meter["sensor"],
                engine_pin=None, rule_pin=None, sample=sha(samples), frames=sha(frames), visible=sha(visible),
                idle=[{k: s[k] for k in ("mode", "release", "platform", "peak_rss_bytes", "exit",
                                           "max_5min_core_percent", "stdout_bytes", "diagnostic")}
                      for s in meter["states"]],
                deliveries=json.loads(samples)["deliveries"], nodes=json.loads(samples)["nodes"],
                projection=json.loads(visible), browser=browser)


def check(data):
    require(data["pins"] == PINS and data["release"] == "0.4.3-rc.1"
            and data["candidate_plugin"] == BUNDLE and data["packaged"] is False, "candidate boundary")
    require(data["engine_pin"] is None and data["rule_pin"] is None, "unreviewed engine or rules")
    require(data["sample"] == SAMPLES and data["frames"] == FRAMES and data["visible"] == VISIBLE, "input drift")
    require(data["binary"] == "62d5557efd1d9182088230e2574a0fd349c33b25ce4d438b8544f90b10bdc3a8"
            and data["manifest"] == "1864e5de6501fe03e3128861dc82ef7c89ad9fac5bd566f308ad9411b19a4670"
            and data["standalone"] == "50ded508fa96d3e56293741251f8b6ae4c260715cec851f23881ea10abeccc14",
            "unreviewed material")
    require(len(data["idle"]) == 2, "idle comparison incomplete")
    for state, marker in zip(data["idle"], ("enabled=false", "tier=none")):
        require(state["exit"] == 0 and state["stdout_bytes"] == 0 and marker in state["diagnostic"][0]
                and state["peak_rss_bytes"] > 0 and state["platform"] == "linux/arm64", "idle evidence")
    # The review envelope and all its identifiers are synthetic and external to the wire event.
    observed = {}
    results = Counter()
    for delivery in data["deliveries"]:
        event, node, key = delivery["event"], delivery["node"], delivery["event_id"]
        source = data["nodes"][node]
        try:
            valid_time = datetime.fromisoformat(event["observed_at"]) <= datetime.fromisoformat(delivery["received_at"])
        except ValueError:
            valid_time = False
        if (not valid_time or event["schema"] != "security-event/v1" or not event["kind"]
                or event["severity"] not in ("info", "low", "medium", "high", "critical")
                or event.get("resource_id", node) != node or source["tier"] == "C"
                or source["engine"] != event["engine"]):
            results["invalid"] += 1
        elif key in observed:
            same = observed[key]["event"] == event and observed[key]["node"] == node
            results["duplicate" if same else "invalid"] += 1
        else:
            observed[key] = delivery
            results["accepted"] += 1
    require(results == {"accepted": 5, "invalid": 5, "duplicate": 2}, "receipt counts")
    alerts = {key for key, row in observed.items() if row["event"]["severity"] in ("high", "critical")}
    require(alerts == {"S101", "S104", "S105"}, "alert threshold")
    rows = [x for x in observed.values() if data["nodes"][x["node"]]["project"] == "ops"]
    rows.sort(key=lambda x: x["event"]["observed_at"], reverse=True)
    projection = data["projection"]
    require(projection["degraded"] == {"node": "node-d", "tier": "C", "reason": "engine missing"},
            "missing degraded state")
    expected = []
    for row in rows:
        item = dict(row, tier=data["nodes"][row["node"]]["tier"])
        if row["event_id"] in alerts:
            severity = row["event"]["severity"]
            item.update(alert_ref="sample-" + row["event_id"],
                        external_severity="warning" if severity == "high" else severity)
        expected.append(item)
    require(projection["rows"] == expected, "wrong object, time, scope or alert")
    browser = data["browser"]
    require(browser["ids"] == [r["event_id"] for r in expected] == ["S103", "S102", "S101", "S104"]
            and browser["links"] == ["S101", "S104"] and browser["mobile"] is True
            and browser["lateDisclosure"] == browser["externalRequests"] == 0, "wrong browser trace")
    sample = dict(fixture="c06-samples/v1", data_type=46, source="security-sensor", version="v1.0.0",
                  nodes=data["nodes"], deliveries=data["deliveries"])
    for content, expected_hash in ((sample, SAMPLES), (projection, VISIBLE)):
        require(sha((json.dumps(content, indent=2) + "\n").encode()) == expected_hash, "changed raw bytes")
    return dict(results, alerts=len(alerts), visible=len(expected), round_trips=len(browser["links"]))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--workspace", type=Path, help="parent of the five repositories at pinned commits")
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    path = HERE / "evidence.json"
    if args.write and not args.workspace:
        parser.error("regeneration requires all five local histories")
    if args.workspace:
        snapshot = capture(args.workspace)
        check(snapshot)
        if args.write:
            path.write_text(json.dumps(snapshot, indent=2, ensure_ascii=False) + "\n")
        require(snapshot == json.loads(path.read_bytes()), "archive differs from source")
    data = json.loads(path.read_bytes())
    print(check(data))


if __name__ == "__main__":
    main()
