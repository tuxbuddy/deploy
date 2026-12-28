import json
import unittest

from verify import ARCHIVE, archive, summarize


class WorkerLoss(unittest.TestCase):
    def setUp(self):
        self.d = json.loads((ARCHIVE / "local.json").read_text())

    def test_measured_results_include_negative_outcomes(self):
        trials = archive()
        self.assertEqual(trials["local"]["files"]["storage_matches"]["peer"], 0)
        self.assertEqual(trials["shared"]["files"]["storage_matches"]["peer"], 5)
        for row in trials.values():
            self.assertEqual(row["tasks"]["lost_labels"], ["after-backup"])
            self.assertTrue(row["tasks"]["reused_task_id"] and row["tasks"]["reused_target_id"])
            self.assertEqual(set(row["files"]["advertised_http"].values()), {404})
            self.assertGreater(row["traffic_db"]["timeout"], 0)
            self.assertLess(row["traffic_app"]["http_ok"], row["traffic_app"]["probes"])

    def test_mixed_candidate(self):
        self.d["binary"] = "0" * 64
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_missing_sample_and_false_stability(self):
        self.d["traffic"][-2][-1] = 0
        with self.assertRaises(ValueError):
            summarize(self.d)
        self.d["traffic"][-2][-1] = 200
        del self.d["traffic"][15:18]
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_restored_id_alone_is_insufficient(self):
        self.d["database"]["final"][-1] = self.d["database"]["late"].copy()
        with self.assertRaises(ValueError):
            summarize(self.d)
        self.d["database"]["final"][-1] = self.d["database"]["before"][-1]
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_missing_between_write(self):
        del self.d["database"]["restored"][1]
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_wrong_digest_marked_as_match(self):
        self.d["file_checks"]["after_database"]["artifact"]["sha256"] = "f" * 64
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_wrong_link_cannot_be_replaced_by_direct_read(self):
        self.d["objects"]["advertised"] = self.d["objects"]["payload"]
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_old_worker_returned(self):
        self.d["database"]["failed_workers_stayed_off"] = False
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_restoring_to_original_volume(self):
        self.d["placements"][4]["claim"] = "data-b"
        with self.assertRaises(ValueError):
            summarize(self.d)

    def test_invalid_clock(self):
        self.d["database"]["last_write"] = self.d["database"]["snapshots"][-1]["start"] - 1
        with self.assertRaises(ValueError):
            summarize(self.d)


if __name__ == "__main__":
    unittest.main()
