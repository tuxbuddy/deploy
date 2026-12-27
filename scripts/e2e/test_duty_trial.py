"""All fixtures live in a temporary directory. These tests are never participant observations."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import duty_trial as timer


class TrialTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)
        self.tick = 1000000000000

    def record(self, who, stage, seconds, outcome="verified"):
        with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
            timer.begin(self.folder, who, stage, True)
        self.tick += int(seconds * 1e9)
        with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
            timer.finish(self.folder, who, stage, outcome, "target" if outcome != "verified" else "none")

    def test_empty_incomplete_and_four_of_five(self):
        empty = timer.report(self.folder)
        self.assertIsNone(empty["median_saved_sec"])
        self.assertIsNone(empty["stages"]["evidence"]["four_of_five"])
        for who in timer.PEOPLE[:4]:
            self.record(who, "evidence", 600)
        self.assertIsNone(timer.report(self.folder)["stages"]["evidence"]["four_of_five"])
        self.record("P05", "evidence", 600.001)
        self.record("P01", "install", 1300)
        result = timer.report(self.folder)
        self.assertTrue(result["stages"]["evidence"]["four_of_five"])
        self.assertEqual(result["stages"]["evidence"]["verified_in_10_min"], 4)
        self.assertEqual(result["stages"]["install"]["median_verified_sec"], 1300)

    def test_excludes_failures_and_retains_slowdowns(self):
        self.record("P01", "manual", 10)
        self.record("P01", "assisted", 30)
        self.record("P02", "assisted", 1, "incorrect")
        self.record("P02", "manual", 30)
        result = timer.report(self.folder)
        self.assertEqual(result["paired_correct"], 1)
        self.assertEqual(result["median_saved_sec"], -20)
        self.assertEqual(result["stages"]["assisted"]["outcomes"]["P02"]["block"], "target")

    def test_no_replay_or_interleaving(self):
        for who, stage, human in [("P01", "assisted", True), ("P02", "manual", True),
                                  ("P01", "install", False), ("user-name", "install", True)]:
            with self.assertRaises(ValueError):
                timer.begin(self.folder, who, stage, human)
        self.record("P01", "manual", 500)
        with self.assertRaises(ValueError):
            timer.begin(self.folder, "P01", "manual", True)
        timer.begin(self.folder, "P02", "install", True)
        with self.assertRaises(ValueError):
            timer.begin(self.folder, "P02", "evidence", True)
        self.assertEqual(timer.report(self.folder)["pending"], ["P02-install"])

    def test_sleep_and_corruption_rejected(self):
        with self.assertRaises(ValueError):
            timer.elapsed({"tick_ns": 10, "wall_ns": 10}, {"tick_ns": 20, "wall_ns": int(8e9)})
        self.record("P01", "evidence", 90)
        file = timer.path_for(self.folder, "P01", "evidence", "start")
        file.write_text(file.read_text().replace("P01", "P02"))
        with self.assertRaises(ValueError):
            timer.report(self.folder)


if __name__ == "__main__":
    unittest.main()
