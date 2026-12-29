import json
import unittest

from verify import HERE, check


class ReviewTest(unittest.TestCase):
    def setUp(self):
        self.data = json.loads((HERE / "evidence.json").read_text())

    def test_counts(self):
        self.assertEqual(check(self.data), dict(accepted=5, duplicate=2, invalid=5,
                                                alerts=3, visible=4, round_trips=2))

    def test_dont_claim_shipped(self):
        self.data["packaged"] = True
        with self.assertRaisesRegex(ValueError, "candidate"):
            check(self.data)

    def test_changed_retry(self):
        self.data["deliveries"][3]["event"]["severity"] = "critical"
        with self.assertRaisesRegex(ValueError, "receipt"):
            check(self.data)

    def test_cross_project(self):
        self.data["nodes"]["node-c"]["project"] = "ops"
        with self.assertRaisesRegex(ValueError, "scope"):
            check(self.data)

    def test_late_event_order(self):
        self.data["projection"]["rows"].reverse()
        with self.assertRaisesRegex(ValueError, "time"):
            check(self.data)

    def test_nonzero_output(self):
        self.data["idle"][1]["stdout_bytes"] = 1
        with self.assertRaisesRegex(ValueError, "idle"):
            check(self.data)

    def test_wrong_return(self):
        self.data["browser"]["links"][1] = "S105"
        with self.assertRaisesRegex(ValueError, "browser"):
            check(self.data)
