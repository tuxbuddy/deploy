"""All fixtures live in a temporary directory. These tests are never participant observations."""
from contextlib import redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
import sys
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

    def interrupted(self, who, stage, outcome="verified"):
        with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
            timer.begin(self.folder, who, stage, True)
        self.tick += 600 * 10**9
        end = (self.tick, self.tick - 580 * 10**9)
        with patch.object(timer, "clock", return_value=end):
            return timer.finish(self.folder, who, stage, outcome, "none")

    def test_clock_gap_closes_attempt_and_preserves_original_outcome(self):
        closed = self.interrupted("P01", "install", "withdrawn")
        self.assertIsNone(closed["elapsed_sec"])
        self.assertEqual(closed["outcome"], "invalid_clock")
        self.assertEqual(closed["observed_outcome"], "withdrawn")
        self.record("P01", "evidence", 93)
        report = timer.report(self.folder)
        self.assertEqual(report["pending"], [])
        self.assertEqual(report["stages"]["install"]["invalid_timing"]["P01"]["observed_outcome"], "withdrawn")
        self.assertEqual(report["stages"]["install"]["completed"], 0)
        self.assertEqual(report["stages"]["evidence"]["median_verified_sec"], 93)
        with self.assertRaises(ValueError):
            timer.begin(self.folder, "P01", "install", True)

    def test_invalid_clock_does_not_complete_four_out_of_five(self):
        for who in timer.PEOPLE[:4]:
            self.record(who, "evidence", 90)
        self.interrupted("P05", "evidence")
        summary = timer.report(self.folder)["stages"]["evidence"]
        self.assertEqual(summary["completed"], 4)
        self.assertEqual(summary["verified_in_10_min"], 4)
        self.assertIsNone(summary["four_of_five"])
        self.assertNotIn("P05", summary["outcomes"])
        self.assertEqual(summary["invalid_timing"]["P05"]["observed_outcome"], "verified")

    def test_invalid_pair_preserves_order_and_excludes_timing(self):
        self.interrupted("P01", "manual")
        self.record("P01", "assisted", 90)
        self.record("P02", "assisted", 50)
        self.interrupted("P02", "manual")
        summary = timer.report(self.folder)
        self.assertEqual(summary["pending"], [])
        self.assertEqual(summary["paired_correct"], 0)
        self.assertIsNone(summary["median_saved_sec"])
        self.assertEqual(summary["stages"]["manual"]["verified"], 0)
        self.assertEqual(summary["stages"]["assisted"]["verified"], 2)

    def test_modified_clock_marker_is_rejected_in_either_direction(self):
        for who, invalid in (("P01", True), ("P03", False)):
            file = timer.path_for(self.folder, who, "manual", "end")
            if invalid:
                self.interrupted(who, "manual")
                bad = timer.read(file)
                bad["outcome"] = bad.pop("observed_outcome")
            else:
                self.record(who, "manual", 60)
                bad = timer.read(file)
                bad["observed_outcome"] = bad["outcome"]
                bad["outcome"] = "invalid_clock"
            original = file.read_bytes()
            file.write_text(json.dumps(bad), encoding="utf-8")
            with self.assertRaises(ValueError):
                timer.report(self.folder)
            file.write_bytes(original)

    def test_install_sources_and_legacy_unclassified_are_never_pooled(self):
        first = self.tick
        for who, seconds, source in (("P01", 60, "offline"), ("P02", 120, "offline"),
                                     ("P03", 800, "download"), ("P04", 400, None)):
            with patch.object(timer, "clock", return_value=(first, first)):
                timer.begin(self.folder, who, "install", True, source)
            last = first + seconds * 10**9
            with patch.object(timer, "clock", return_value=(last, last)):
                timer.finish(self.folder, who, "install", "verified", "none")
        summary = timer.report(self.folder)["stages"]["install"]
        self.assertEqual(summary["completed"], 4)
        self.assertIsNone(summary["median_verified_sec"])
        self.assertIsNone(summary["p90_verified_sec"])
        by_source = summary["by_source"]
        self.assertEqual(by_source["offline"]["median_verified_sec"], 90)
        self.assertEqual(by_source["offline"]["p90_verified_sec"], 120)
        self.assertEqual(by_source["download"]["median_verified_sec"], 800)
        self.assertEqual(by_source["unclassified"]["median_verified_sec"], 400)
        self.assertNotIn("install_source", timer.read(timer.path_for(self.folder, "P04", "install", "start")))
        path = timer.path_for(self.folder, "P03", "install", "end")
        bad = timer.read(path)
        bad["install_source"] = "offline"
        path.write_text(json.dumps(bad), encoding="utf-8")
        with self.assertRaises(ValueError):
            timer.report(self.folder)

    def test_install_source_rejected_on_other_stages(self):
        for stage, source in (("evidence", "offline"), ("install", "other"), ("manual", "download")):
            with self.assertRaises(ValueError):
                timer.begin(self.folder, "P01", stage, True, source)
        self.assertEqual(list(self.folder.iterdir()), [])

    def test_nearest_rank_and_missing_values(self):
        self.assertIsNone(timer.report(self.folder)["stages"]["evidence"]["p90_verified_sec"])
        for who, seconds in zip(timer.PEOPLE, [1, 600, 70, 900, 1800]):
            self.record(who, "evidence", seconds, "blocked" if seconds == 1800 else "verified")
        summary = timer.report(self.folder)["stages"]["evidence"]
        self.assertEqual(summary["median_verified_sec"], 335)
        self.assertEqual(summary["p90_verified_sec"], 900)
        self.assertFalse(summary["four_of_five"])

    def test_clock_tolerance_and_reboot(self):
        start = {"wall_ns": 10**10, "tick_ns": 10**10}
        self.assertEqual(timer.elapsed(start, {"wall_ns": 13*10**9, "tick_ns": 11*10**9}), 1)
        with self.assertRaises(ValueError):
            timer.elapsed(start, {"wall_ns": 13*10**9 + 1, "tick_ns": 11*10**9})
        with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
            timer.begin(self.folder, "P03", "evidence", True)
        with patch.object(timer, "clock", return_value=(self.tick + 10**10, 800)):
            result = timer.finish(self.folder, "P03", "evidence", "blocked", "setup")
        self.assertEqual(result["outcome"], "invalid_clock")
        self.assertEqual(timer.report(self.folder)["stages"]["evidence"]["invalid_timing"]["P03"]["block"], "setup")

    def test_cli_keeps_install_source_and_does_not_offer_invalid_as_an_outcome(self):
        # Drive the parser and JSON serializer on disposable fixtures only.
        def cli(*args):
            out = io.StringIO()
            with patch.object(sys, "argv", ["duty_trial", "--dir", str(self.folder), *args]):
                with redirect_stdout(out):
                    timer.main()
            return json.loads(out.getvalue())

        previous = os.umask(0o077)
        try:
            with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
                started = cli("start", "P03", "install", "--install-source", "offline", "--confirm-human")
            self.assertEqual(started["install_source"], "offline")
            with patch.object(timer, "clock", return_value=(self.tick + 6 * 10**9, self.tick + 10**9)):
                ended = cli("stop", "P03", "install", "blocked", "--block", "setup")
            self.assertEqual(ended["outcome"], "invalid_clock")
            self.assertEqual(ended["observed_outcome"], "blocked")
            summary = cli("report")
            item = summary["stages"]["install"]["invalid_timing"]["P03"]
            self.assertEqual(item["install_source"], "offline")
            self.assertEqual(item["block"], "setup")
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                cli("stop", "P03", "install", "invalid_clock")
        finally:
            os.umask(previous)

    def test_corrupt_timestamp_is_not_a_clock_discontinuity(self):
        self.record("P01", "install", 60)
        path = timer.path_for(self.folder, "P01", "install", "end")
        for malformed in (True, None, -1, 0, "17"):
            bad = timer.read(path)
            bad.update(observed_outcome="verified", outcome="invalid_clock", tick_ns=malformed)
            path.write_text(json.dumps(bad), encoding="utf-8")
            with self.assertRaises(ValueError):
                timer.report(self.folder)

    def test_both_install_paths_retain_blocked_counts(self):
        for who, source, result in (("P01", "download", "verified"), ("P02", "offline", "blocked")):
            with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
                timer.begin(self.folder, who, "install", True, source)
            self.tick += 30 * 10**9
            with patch.object(timer, "clock", return_value=(self.tick, self.tick)):
                timer.finish(self.folder, who, "install", result, "none" if result == "verified" else "setup")
        summary = timer.report(self.folder)["stages"]["install"]
        self.assertEqual(summary["by_source"]["offline"]["completed"], 1)
        self.assertEqual(summary["by_source"]["offline"]["verified"], 0)
        self.assertIsNone(summary["by_source"]["offline"]["p90_verified_sec"])
        self.assertEqual(summary["by_source"]["download"]["median_verified_sec"], 30)


if __name__ == "__main__":
    unittest.main()
