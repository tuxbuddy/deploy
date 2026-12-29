import json
import unittest

from verify import ARCHIVE, SERVICE, archive, summarize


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

    def test_source_retest_does_not_fix_volume_replication(self):
        before, after = archive(), archive(source=True)
        for key in ("shared", "local"):
            self.assertEqual(before[key]["files"]["advertised_matches"], 0)
            self.assertEqual(before[key]["files"]["storage_matches"], after[key]["files"]["storage_matches"])
            self.assertEqual(after[key]["tasks"]["lost_labels"], ["after-backup"])
            self.assertTrue(after[key]["tasks"]["reused_task_id"] and after[key]["tasks"]["reused_target_id"])
        self.assertEqual(after["shared"]["files"]["advertised_matches"], 5)
        self.assertEqual(after["local"]["files"]["advertised_matches"], 3)
        self.assertEqual(after["local"]["files"]["advertised_http"], {
            "writer": 200, "peer": 404, "after_cut": 404, "after_file_recovery": 200, "after_database": 200})

    def test_release_cannot_borrow_source_retest(self):
        for field, value in (("candidate", self.d["candidate"]), ("binary", SERVICE)):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "mixed source"):
                row = json.loads((ARCHIVE / "retest/shared.json").read_text())
                row[field] = value
                summarize(row)

    def test_retest_must_use_only_pinned_changes(self):
        row = json.loads((ARCHIVE / "retest/local.json").read_text())
        row["source_test"]["files"].popitem()
        with self.assertRaisesRegex(ValueError, "mixed source"):
            summarize(row)

    def test_retest_reads_what_was_advertised(self):
        row = json.loads((ARCHIVE / "retest/local.json").read_text())
        row["objects"]["advertised"] = self.d["objects"]["advertised"]
        with self.assertRaisesRegex(ValueError, "wrong probe"):
            summarize(row)

    def test_retest_checks_bytes_not_only_http_status(self):
        row = json.loads((ARCHIVE / "retest/shared.json").read_text())
        row["file_checks"]["after_cut"]["advertised"]["sha256"] = "f" * 64
        with self.assertRaisesRegex(ValueError, "byte verification"):
            summarize(row)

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
