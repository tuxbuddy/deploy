import json
from pathlib import Path
import unittest

import verify


class Walkthrough(unittest.TestCase):
    def setUp(self):
        here = Path(__file__).resolve().parent
        self.base = json.loads((here.parent / "b08/sample.json").read_text())
        self.report = json.loads((here / "report.json").read_text())
        self.paths = {p["case"]: p for p in self.report["paths"]}

    def reject(self):
        with self.assertRaises(ValueError):
            verify.compare(self.base, self.report)

    def test_whole_archive(self):
        result = verify.verify()
        self.assertEqual((result["paired"], result["refused"], result["missed"]), (9, 13, 0))
        self.assertEqual([len(result["sites"][k]) for k in "ab"], [4, 5])

    def test_sampling_loss(self):
        self.base["cases"][1]["node"]["container_id"] = "different"
        self.reject()

    def test_duplicate_window(self):
        self.report["paths"][-1] = self.paths["control"]
        self.reject()

    def test_other_cluster(self):
        self.paths["control"]["cluster"] = "a"
        self.reject()

    def test_late_rebound(self):
        self.paths["short"]["result"] = self.paths["new-root"]["result"]
        self.reject()

    def test_return_to_another_window_of_same_pod(self):
        self.paths["control"]["returned"] = self.paths["control-after"]["object"]
        self.reject()

    def test_lost_nanosecond(self):
        p = self.paths["pulse"]
        p["at_ns"] = str(int(p["at_ns"]) - 1)
        self.reject()

    def test_false_refusal_coverage(self):
        self.report["refused"][-1] = self.report["refused"][0]
        self.reject()

    def test_no_detail_or_network(self):
        for name in ("disclosures", "wrong", "externalRequests"):
            with self.subTest(name=name):
                self.report[name] = 1
                self.reject()
                self.report[name] = 0

    def test_missing_timing(self):
        self.paths["pulse"]["open_ms"] = None
        self.reject()
