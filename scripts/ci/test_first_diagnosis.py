"""Offline tests for replay identity, task reuse and disposable A09 panels."""
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "e2e"))
from first_diagnosis_binding import alert_id, task_id  # noqa: E402
import first_diagnosis_assets as assets  # noqa: E402
import first_diagnosis_lab as lab  # noqa: E402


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
        for key in ("project_id", "rule_id", "agent_id", "resource_id", "kind", "source"):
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


class Trial(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.run = self.home / "session"
        self.run.mkdir()
        self.tag = "tb-a09-" + "a" * 16
        self.web = "http://127.0.0.1:50123"
        self.meta = dict(tag=self.tag, web=self.web, server=self.web, project=1,
                         targets={"B": 4}, admin="example")
        lab.write(self.run / "run.json", self.meta)
        (self.run / "state").mkdir()
        self.sample = {
            "project_id": 1, "agents": {r: {"id": i, "uuid": "example" if r == "B" else r}
                                         for i, r in enumerate("ABCD", 1)},
            "rule_id": 3, "replay": {"metric_throttle": "throttle"},
            "alert_ids": {"B": 4}, "verification_task_ids": {"B": 7},
        }
        lab.write(self.run / "state/state.json", self.sample)

    def test_only_local_engine_and_loopback(self):
        with patch.dict(os.environ, {"DOCKER_HOST": "ssh://remote", "DOCKER_CONTEXT": ""}), \
                patch.object(assets, "docker") as engine, self.assertRaises(RuntimeError):
            assets.local_engine()
        engine.assert_not_called()
        with patch.object(lab.HTTP, "open") as send:
            for origin in ("http://external", "http://127.0.0.1:80@other", "http://0.0.0.0:80"):
                with self.assertRaises(RuntimeError):
                    lab.api(origin, "/users")
            send.assert_not_called()
        with patch.object(lab, "docker", side_effect=[self.tag, "0.0.0.0:80"]), self.assertRaises(RuntimeError):
            lab.endpoint(self.tag, "-web", 80)
        with self.assertRaises(RuntimeError):
            lab.NoRedirect().redirect_request(None, None, 302, "", {}, "http://other/")

    def test_stale_or_modified_assets(self):
        path = self.home / "assets"
        path.mkdir()
        binary, panel = path / "manage-service", path / assets.PANEL
        binary.write_bytes(b"version one")
        panel.write_bytes(b"archive")
        lab.write(path / "build.json", {"server": assets.SERVER, "sha256": assets.sha(binary)})
        with patch.object(assets, "PANEL_SHA", assets.sha(panel)):
            assets.validate(path)
            panel.write_bytes(b"altered")
            with self.assertRaises(RuntimeError):
                assets.validate(path)
            panel.write_bytes(b"archive")
            binary.write_bytes(b"version two")
            with self.assertRaises(RuntimeError):
                assets.validate(path)

    def test_timeout_hides_command_arguments(self):
        with patch("subprocess.run", side_effect=subprocess.TimeoutExpired(["docker"], 60)) as run:
            with self.assertRaisesRegex(RuntimeError, "^docker run 超时，请检查本机运行环境$"):
                assets.docker("run", "private-value")
            self.assertEqual(run.call_args.kwargs["timeout"], 60)

    def test_new_member_and_bound_samples(self):
        self.run = self.home / "fresh"
        state = dict(self.sample, agents={r: {"id": i, "uuid": r} for i, r in enumerate("ABCD", 1)},
                     alert_ids={}, verification_task_ids={})
        alerts = [dict(id=10 + i, agent_id=i, resource_id=r, project_id=1, kind="throttle", rule_id=3, source="metric")
                  for i, r in enumerate("ABCD", 1)]

        def replay(run, *_):
            (run / "state").mkdir()
            lab.write(run / "state/state.json", state)

        with patch.object(lab, "containers", return_value=self.web), patch.object(lab, "ready"), \
                patch.object(lab, "replay", side_effect=replay), redirect_stdout(io.StringIO()), \
                patch.object(lab, "login", side_effect=["host-token", "participant-token"]), \
                patch.object(lab, "api", side_effect=[{"user": {"id": 2}}, {}, {"list": alerts[::-1]}]) as api:
            meta = lab.up(self.run, self.home)
            with self.assertRaises(RuntimeError):
                lab.up(self.run, self.home)
        create, grant, read = api.call_args_list
        self.assertIs(create.args[2]["is_super_admin"], False)
        self.assertEqual(grant.args[2], {"user_id": 2, "role": "member"})
        self.assertEqual(read.kwargs["token"], "participant-token")
        self.assertEqual(meta["row"], 4)
        self.assertEqual(lab.read(self.run / "state/state.json")["alert_ids"], meta["targets"])
        self.assertNotIn(meta["admin"], (self.run / "participant.txt").read_text())

    def test_cleanup_only_owned_resources(self):
        guard = patch.object(lab, "local_engine")
        guard.start()
        self.addCleanup(guard.stop)
        with patch.object(lab, "docker", return_value="different-run") as docker, self.assertRaises(RuntimeError):
            lab.down(self.run)
        self.assertEqual(docker.call_count, 1)
        self.assertTrue(self.run.exists())
        with patch.object(lab, "docker", return_value=self.tag) as docker, redirect_stdout(io.StringIO()):
            lab.down(self.run)
            lab.down(self.run)
        self.assertEqual([c.args[-1] for c in docker.call_args_list if c.args[1] == "rm"],
                         [self.tag + s for s in ("-web", "-api", "-edge", "")])
        self.assertFalse(self.run.exists())

    def test_no_cleanup_of_unidentified_session(self):
        lab.write(self.run / "run.json", {"tag": "foreign"})
        with patch.object(lab, "docker") as docker, self.assertRaises(RuntimeError):
            lab.down(self.run)
        docker.assert_not_called()
        self.assertTrue(self.run.exists())

    def test_changed_sample_blocks_verification(self):
        self.meta["targets"]["B"] = 88
        with patch.object(lab, "replay") as replay, self.assertRaises(RuntimeError):
            lab.verify(self.run, self.meta)
        replay.assert_not_called()

    @staticmethod
    def control_rows():
        node = dict(project_id=1, agent_id=2, resource_id="example")
        alert = dict(node, id=4, state="firing", kind="throttle", source="metric", rule_id=3, verification_task_id=7)
        task = dict(node, id=7, case_ref="alert:4", status="failed",
                    selectors=[dict(source="metric", name="throttle", agg="avg")],
                    thresholds=[dict(selector="metric:throttle:avg", direction="decrease", min_pct=20)])
        return alert, task

    def test_manual_control_once_only_after_verification(self):
        alert, task = self.control_rows()
        replies = [{"alert": alert}, {"task": task}, {}, {"alert": dict(alert, state="closed")}, {"task": task}]
        with patch.object(lab, "api", side_effect=replies) as api, \
                patch.object(lab, "login", return_value="host"), patch.object(lab, "replay") as replay, \
                redirect_stdout(io.StringIO()):
            with self.assertRaises(RuntimeError):
                lab.close_control(self.run, self.meta)
            api.assert_not_called()
            lab.verify(self.run, self.meta)
            self.assertEqual(lab.existing(self.run)["control_task_id"], 7)
            lab.verify(self.run, lab.existing(self.run))
            replay.assert_called_once()
            lab.close_control(self.run, self.meta)
            lab.close_control(self.run, lab.existing(self.run))
        self.assertEqual([c.args[1] for c in api.call_args_list],
                         ["/alerts/4", "/verification-tasks/7", "/alerts/4/resolve", "/alerts/4", "/verification-tasks/7"])
        self.assertEqual([c.args[1] for c in api.call_args_list if len(c.args) > 2], ["/alerts/4/resolve"])
        self.assertTrue(lab.existing(self.run)["closed"])

    def test_manual_control_validates_before_writing(self):
        self.meta.update(verify_s=200, control_task_id=7)
        for kind, changes in [
            ("alert", {"source": None}), ("alert", {"source": "external"}), ("alert", {"target_label": "pod"}),
            ("alert", {"project_id": 2}), ("alert", {"verification_task_id": 9}), ("alert", {"id": 6}),
            ("alert", {"state": "resolved"}), ("alert", {"resolved_at": "2026-12-27T00:00:00Z"}),
            ("task", {"id": 8}), ("task", {"case_ref": "alert:9"}), ("task", {"project_id": 2}),
            ("task", {"resource_id": "another"}), ("task", {"agent_id": 3}), ("task", {"status": "succeeded"}),
            ("task", {"status": "inconclusive"}), ("task", {"diagnosis_task_id": 2}), ("task", {"selectors": []}),
            ("task", {"thresholds": [dict(selector="metric:throttle:avg", direction="increase", min_pct=20)]}),
        ]:
            with self.subTest(kind=kind, fields=changes):
                alert, task = self.control_rows()
                (alert if kind == "alert" else task).update(changes)
                with patch.object(lab, "api", side_effect=[{"alert": alert}, {"task": task}]) as api, \
                        patch.object(lab, "login", return_value="host"), self.assertRaises(RuntimeError):
                    lab.close_control(self.run, self.meta)
                self.assertNotIn("closed", self.meta)
                self.assertFalse(any(len(c.args) > 2 for c in api.call_args_list))

    def test_drifted_control_task_in_state_blocks_network(self):
        for previous, modified in [(None, 7), (7, 9), (7, 0), (1, True)]:
            with self.subTest(previous=previous, modified=modified):
                meta = dict(self.meta, verify_s=1, control_task_id=previous)
                lab.write(self.run / "state/state.json", dict(self.sample, verification_task_ids={"B": modified}))
                with patch.object(lab, "login") as login, patch.object(lab, "api") as api, self.assertRaises(RuntimeError):
                    lab.close_control(self.run, meta)
                login.assert_not_called()
                api.assert_not_called()

    def test_drifted_control_after_close_is_not_recorded_or_retried(self):
        self.meta.update(verify_s=200, control_task_id=7)
        alert, task = self.control_rows()
        replies = [{"alert": alert}, {"task": task}, {}, {"alert": dict(alert, state="closed")},
                   {"task": dict(task, status="succeeded")}]
        with patch.object(lab, "api", side_effect=replies) as api, \
                patch.object(lab, "login", return_value="host"), self.assertRaises(RuntimeError):
            lab.close_control(self.run, self.meta)
        self.assertEqual([c.args[1] for c in api.call_args_list if len(c.args) > 2], ["/alerts/4/resolve"])
        self.assertNotIn("closed", lab.existing(self.run))

    def test_native_processes_stay_local(self):
        conf = lab.native.nginx_config(50100, 50200)
        self.assertIn("listen 127.0.0.1:50100 default_server;", conf)
        self.assertIn("server 127.0.0.1:50200;", conf)
        self.assertIn("master_process off;", conf)
        self.assertNotIn("/var/log/nginx", conf)
        self.assertNotIn("listen [::]", conf)
        with patch.object(lab.native, "active", return_value=iter(())), \
                patch.object(lab, "docker") as docker, redirect_stdout(io.StringIO()):
            lab.write(self.run / "run.json", dict(self.meta, native=True))
            lab.down(self.run)
            docker.assert_not_called()
        self.assertFalse(self.run.exists())

    def test_local_curl_retries_only_temporary_reads(self):
        gets, posts = [], []
        replies = iter([500, 200, 403])

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                code = 200
                if "/alerts?" in self.path:
                    code = next(replies, 403)
                    gets.append(code)
                self.send_response(code)
                self.end_headers()
                self.wfile.write(b'{"data":{"list":[]}}')

            def do_POST(self):
                posts.append(self.path)
                self.send_response(500)
                self.end_headers()

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            origin = f"http://127.0.0.1:{server.server_port}"
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                for _ in range(2):
                    lab.replay(self.run, "status", origin, "test")
                self.assertEqual(gets, [500, 200, 403])
                with self.assertRaises(RuntimeError):
                    lab.replay(self.run, "up", origin, "test")
                self.assertEqual(posts, ["/api/v1/projects"])
            finally:
                server.shutdown()
                worker.join()


if __name__ == "__main__":
    unittest.main()
