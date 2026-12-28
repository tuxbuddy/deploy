"""Tests for first-diagnosis.sh identity and task reuse, without a live service."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "e2e"))
from first_diagnosis_binding import alert_id, task_id  # noqa: E402


class Binding(unittest.TestCase):
    def setUp(self):
        self.state = {
            "agents": {"A": {"id": 2, "uuid": "origin"}}, "project_id": 1,
            "rule_id": 3, "replay": {"metric_throttle": "throttle"},
            "alert_ids": {"A": 4}, "verification_task_ids": {},
        }
        node = {"agent_id": 2, "resource_id": "origin", "project_id": 1}
        self.alert = dict(node, rule_id=3, id=4, kind="throttle", source="metric")
        self.task = dict(node, id=7, case_ref="alert:4",
                         selectors=[{"source": "metric", "name": "throttle", "agg": "avg"}],
                         thresholds=[{"selector": "metric:throttle:avg",
                                      "direction": "decrease", "min_pct": 20}])

    def match(self, *rows):
        return task_id(self.state, "A", {"total": len(rows), "list": list(rows)})

    def test_recover_or_create(self):
        self.assertIsNone(self.match())
        self.assertEqual(self.match(self.task), 7)
        self.state["verification_task_ids"]["A"] = 7
        self.assertEqual(self.match(self.task), 7)
        with self.assertRaises(SystemExit):
            self.match()

    def test_wrong_alert(self):
        for key in ("project_id", "rule_id", "agent_id", "resource_id", "kind"):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                alert_id(self.state, "A", [dict(self.alert, **{key: "other"})])

    def test_repeated_alert_needs_original_id(self):
        rows = [dict(self.alert, id=8), self.alert]
        self.assertEqual(alert_id(self.state, "A", rows), 4)
        self.state["alert_ids"].clear()
        with self.assertRaises(SystemExit):
            alert_id(self.state, "A", rows)

    def test_stale_or_inconsistent_task(self):
        for key, value in (("diagnosis_task_id", 10), ("agent_id", 5), ("project_id", 2),
                           ("resource_id", "replacement"), ("case_ref", "first-diagnosis:A"),
                           ("selectors", []), ("thresholds", [])):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                self.match(dict(self.task, **{key: value}))

    def test_never_guess_from_partial_or_duplicate_list(self):
        with self.assertRaises(SystemExit):
            task_id(self.state, "A", {"total": 101, "list": [self.task]})
        with self.assertRaises(SystemExit):
            self.match(self.task, dict(self.task, id=10))


if __name__ == "__main__":
    unittest.main()
