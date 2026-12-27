"""Negative paths for the isolated Linux exercise. These checks need no Docker daemon."""
import copy
import os
from pathlib import Path
import subprocess
import time
import unittest
from unittest import mock

import first_diagnosis_live as live

CID = "c" * 64
OTHER = "d" * 64


class LiveTest(unittest.TestCase):
    def test_replay_options_never_enter_live_mode(self):
        script = Path(__file__).with_name("first-diagnosis.sh")
        for flags, extra in [(["verify", "--server", "https://invalid.example"], {}),
                             (["verify"], {"FIRST_DIAG_SERVER": "https://invalid.example"}),
                             (["up"], {}), (["verify", "--no-lift"], {}), (["verify", "--no-create"], {})]:
            with self.subTest(flags=flags):
                env = {"PATH": os.environ["PATH"], **extra}
                p = subprocess.run(["bash", script, *flags, "--live"], env=env, text=True,
                                   capture_output=True, timeout=10)
                self.assertNotEqual(0, p.returncode)
                self.assertIn("实跑档", p.stderr)

    def test_remote_daemon_is_rejected_before_work(self):
        with mock.patch.dict(os.environ, {"DOCKER_HOST": "tcp://example.invalid", "DOCKER_CONTEXT": ""}):
            with mock.patch.object(live, "docker") as docker, self.assertRaises(RuntimeError):
                live.image_info()
            docker.assert_not_called()
        with mock.patch.dict(os.environ, {"DOCKER_HOST": "unix:///local", "DOCKER_CONTEXT": "remote"}):
            with mock.patch.object(live, "docker", return_value="ssh://example.invalid") as docker:
                with self.assertRaises(RuntimeError):
                    live.image_info()
                self.assertEqual("context", docker.call_args[0][0])

    def test_require_own_disposable_container(self):
        info = {"Id": CID, "Config": {"Labels": {live.LABEL: "ours"}}}
        live.require_owner(info, CID, "ours")
        for cid, marker in ((OTHER, "ours"), (CID[:12], "ours"), (CID, "foreign"), (CID, "")):
            with self.subTest(cid=cid, marker=marker), self.assertRaises(RuntimeError):
                live.require_owner(info, cid, marker)

    def test_samples_preserve_the_two_scopes_and_check_kernel_math(self):
        row = dict(ts=int(time.time()), delta_periods=10, delta_throttled=5,
                   container_cpu_throttled=50, container_cpu_usage=24, cpu_usage=9)
        batch = live.samples(row, CID)
        self.assertEqual([{"container_id": CID}, {"container_id": CID}, {"cpu_id": "all"}],
                         [item["tags"] for item in batch])
        for field, value in [("ts", row["ts"] - 100), ("delta_periods", 0), ("delta_throttled", -1),
                             (live.METRIC, 10), ("cpu_usage", float("nan")), ("container_cpu_usage", -4)]:
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                live.samples({**row, field: value}, CID)

    def test_refuse_wrong_dimensions_and_empty_evidence(self):
        alert = dict(project_id=1, agent_id=2, rule_id=3, kind=live.METRIC, incident_id=4,
                     target_label="container_id", target_value=CID)
        live.check_target(alert, 1, 2, 3, CID)
        for key, value in (("agent_id", 4), ("project_id", 3), ("rule_id", 1), ("kind", "cpu_usage"),
                           ("target_value", OTHER), ("target_label", "cpu_id"), ("incident_id", 0)):
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                live.check_target({**alert, key: value}, 1, 2, 3, CID)
        series = [dict(status="ok", metric=key, points=[None, {"value": 0}],
                       label="cpu_id" if i == 2 else "container_id", target="all" if i == 2 else CID)
                  for i, key in enumerate(live.SERIES)]
        live.check_signals(series, CID)
        for key, val in (("target", OTHER), ("points", [None]), ("label", "wrong"), ("status", "no_data")):
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                live.check_signals([{**series[0], key: val}] + series[1:], CID)

    def test_require_same_target_improvement_and_observed_recovery(self):
        rows = [{"quota": "10000 100000", live.METRIC: 70}] * 3 + [{"quota": "80000 100000", live.METRIC: 7}] * 3
        detail = dict(state="resolved", resolution_reason="observed", target_value=CID)
        metric = dict(target_label="container_id", target_value=CID, delta_pct=90, direction="decrease",
                      verdict="pass", selector=f"metric:{live.METRIC}:container_id={CID}:avg",
                      before=dict(count=3, avg=70, last_unix=200), after=dict(count=3, avg=7, first_unix=202))
        task = dict(status="succeeded", evidence_id=1, evidence={"metrics": [metric]})
        self.assertAlmostEqual(90, live.check_result(rows, detail, task))
        for r, d, t in ((rows[1:], detail, task), (rows[:-1], detail, task),
                        (rows, dict(detail, resolution_reason="manual"), task),
                        (rows, detail, dict(task, status="inconclusive")),
                        (rows, detail, dict(task, evidence_id=0))):
            with self.assertRaises(RuntimeError):
                live.check_result(r, d, t)
        for key, val in (("delta_pct", 95), ("target_value", OTHER), ("verdict", "fail"),
                         ("direction", "increase"), ("after", dict(count=4, avg=7, first_unix=200))):
            changed = copy.deepcopy(task)
            changed["evidence"]["metrics"][0][key] = val
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                live.check_result(rows, detail, changed)


if __name__ == "__main__":
    unittest.main()
