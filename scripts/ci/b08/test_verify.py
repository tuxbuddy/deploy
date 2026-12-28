"""Negative controls on the archived synthetic trial. No containers or network."""
import hashlib
import json
from pathlib import Path
import unittest

from verify import evaluate


def snapshot():
    path = Path(__file__).with_name("sample.json")
    return json.loads(path.read_bytes())


class Evidence(unittest.TestCase):
    def test_original(self):
        raw = Path(__file__).with_name("sample.json").read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),
                         "0694c69a83ac4f808800117e246048a320480ad33a374c58fd6eea4db68f5646")
        score = evaluate(snapshot())
        self.assertEqual([score[k] for k in ("expected", "hits", "missed", "wrong", "refusals", "unauthorized")],
                         [9, 9, 0, 0, 2, 0])
        self.assertFalse(score["late_rebound"])
        self.assertTrue(score["contrast"])

    def test_missing_or_stale_never_falls_back_to_the_name(self):
        for k, v in (("pod_uid", ""), ("node", None), ("synced_at", 1), ("health", "stale"),
                     ("observed_at", 1), ("checked_at", 2**34)):
            with self.subTest(field=k):
                report = snapshot()
                report["cases"][1]["sdk"][k] = v
                score = evaluate(report)
                self.assertEqual((score["hits"], score["missed"]), (8, 1))
        for k in ("sdk", "before", "node"):
            report = snapshot()
            report["cases"][1][k] = None
            self.assertEqual(evaluate(report)["missed"], 1)

    def test_mixups_count_as_wrong(self):
        for part, field in (("sdk", "registration"), ("sdk", "root_uid"), ("sdk", "replica_set_uid"),
                            ("sdk", "node"), ("sdk", "pod_uid"), ("node", "container_id"),
                            ("before", "pod_uid"), ("before", "container_name")):
            with self.subTest(part=part, field=field):
                report = snapshot()
                report["cases"][3][part][field] = "wrong"
                result = evaluate(report)
                self.assertEqual((result["hits"], result["wrong"]), (8, 1))
        report = snapshot()
        report["cases"][6]["sdk"] = report["cases"][5]["sdk"]
        self.assertEqual(evaluate(report)["wrong"], 1)

    def test_missing_controls_and_unauthorized_results_invalidate_the_trial(self):
        for key, value in (("revoked", {"code": 50001}), ("revoked", {"code": 40101, "pod": "leak"}),
                           ("cross_registration", {"rejected": True}), ("cleaned", False), ("source", "")):
            with self.subTest(field=key):
                report = snapshot()
                report[key] = value
                with self.assertRaises(ValueError):
                    evaluate(report)
        for change in (
            lambda r: r["cases"].pop(),
            lambda r: r["cases"].append(r["cases"][0]),
            lambda r: r["audit"]["a"].update(patch=1),
            lambda r: r["sites"]["b"].update(anchor=r["sites"]["a"]["anchor"]),
            lambda r: r["cases"][1]["node"].update(disabled_resolved=True),
            lambda r: r["cases"][3]["node"].update(usage_usec=-1),
            lambda r: r["late"].update(old=r["cases"][6]["node"]),
            lambda r: r["late"].update(received_ns=r["short_deleted_ns"]),
            lambda r: r["late"].update(current=r["cases"][5]["expected"]),
        ):
            report = snapshot()
            change(report)
            with self.assertRaises(ValueError):
                evaluate(report)

    def test_equal_activity_not_a_contrast(self):
        report = snapshot()
        pulse = report["cases"][1]
        pulse["node"]["nr_throttled"] = pulse["before"]["nr_throttled"]
        self.assertFalse(evaluate(report)["contrast"])
