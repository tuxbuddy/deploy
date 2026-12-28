import unittest

from first_diagnosis_binding import alert_id, task_id


class AlertBindingTest(unittest.TestCase):
    def setUp(self):
        self.state = {
            "project_id": 81,
            "rule_id": 14,
            "agents": {"A": {"uuid": "node-A", "id": 9}},
            "replay": {"metric_throttle": "cpu.cgroup_throttled_ratio"},
        }
        node = {"project_id": 81, "agent_id": 9, "resource_id": "node-A"}
        self.alert = dict(node, id=23, rule_id=14, source="metric", kind="cpu.cgroup_throttled_ratio")
        self.task = dict(node, id=4, case_ref="alert:23",
                         selectors=[{"source": "metric", "name": self.alert["kind"], "agg": "avg"}],
                         thresholds=[{"selector": f"metric:{self.alert['kind']}:avg",
                                      "direction": "decrease", "min_pct": 20}])

    def resolve(self, rows):
        return task_id(self.state, "A", {"total": len(rows), "list": rows})

    def test_rejects_another_target(self):
        self.assertEqual(alert_id(self.state, "A", [self.alert]), 23)
        for k, v in (("resource_id", "node-B"), ("rule_id", 1), ("agent_id", 2), ("project_id", 2),
                     ("kind", "container_cpu_throttled"), ("source", "event"), ("target_value", "B")):
            with self.subTest(k=k), self.assertRaises(SystemExit):
                alert_id(self.state, "A", [{**self.alert, k: v}])

    def test_does_not_guess_which_occurrence_to_reuse(self):
        later = dict(self.alert, id=24)
        with self.assertRaises(SystemExit):
            alert_id(self.state, "A", [later, self.alert])
        self.state["alert_ids"] = {"A": 23}
        self.assertEqual(alert_id(self.state, "A", [later, self.alert]), 23)
        with self.assertRaises(SystemExit):
            alert_id(self.state, "A", [later])

    def test_repeat_must_match_original_task_and_metric(self):
        self.state["alert_ids"] = {"A": 23}
        self.assertIsNone(self.resolve([]))
        self.assertEqual(self.resolve([self.task]), 4)
        with self.assertRaises(SystemExit):
            self.resolve([self.task, dict(self.task, id=5)])
        self.state["verification_task_ids"] = {"A": 4}
        self.assertEqual(self.resolve([dict(self.task, id=5), self.task]), 4)
        for k, v in (("resource_id", "node-B"), ("project_id", 1), ("id", 5), ("agent_id", 1),
                     ("thresholds", [dict(self.task["thresholds"][0], direction="increase")]),
                     ("thresholds", [dict(self.task["thresholds"][0], min_pct=10)]),
                     ("selectors", [dict(self.task["selectors"][0], target_label="other")]),
                     ("selectors", []), ("case_ref", "alert:230"), ("diagnosis_task_id", 999)):
            with self.subTest(k=k), self.assertRaises(SystemExit):
                self.resolve([{**self.task, k: v}])

    def test_rejects_stale_unbound_tasks_without_creating_duplicates(self):
        self.state["alert_ids"] = {"A": 23}
        with self.assertRaises(SystemExit):
            self.resolve([dict(self.task, case_ref="first-diagnosis:A")])
        with self.assertRaises(SystemExit):
            self.resolve([dict(self.task, diagnosis_task_id=5)])
