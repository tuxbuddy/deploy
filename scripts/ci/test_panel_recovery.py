"""Exercise recovery comparison without Docker or real credentials."""
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_panel_recovery as recovery  # noqa: E402


def fixture(root, stage, minute):
    for name in recovery.FILES:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('{"agent_id":1,"agent_token":"dummy"}' if name.endswith(".json") else "fixture")
    (root / "db").mkdir()
    with sqlite3.connect(root / "db/app.db") as db:
        db.executescript("""
            CREATE TABLE projects(id, name, en_name, owner_id);
            CREATE TABLE agents(id, project_id, agent_uuid, hostname, mac, registered_at,
                                auth_token_hash, last_seen_at);
            CREATE TABLE alert_rules(id, project_id, name, source, kind, comparator, threshold,
                                     duration_sec, severity, enabled, auto_diagnose);
            CREATE TABLE instance_plugins(agent_id, name, enabled);
            CREATE TABLE instance_plugin_data(agent_id, plugin, ts);
            CREATE TABLE ops_tasks(id, project_id, action, status, attempt_id, created_at,
                                   finished_at, payload_json);
            CREATE TABLE ops_task_targets(id, task_id, agent_id, status, attempt_id, finished_at, result);
            INSERT INTO projects VALUES(1, 'demo', 'demo', 1);
            INSERT INTO alert_rules VALUES(1, 1, 'phase-a-cpu', 'metric', 'cpu_usage',
                                           'above', 90, 300, 'critical', 1, 0);
        """)
        time = f"2026-12-27 10:{minute:02d}:00+00:00"
        db.execute("INSERT INTO agents VALUES(1,1,'fixture','node','mac','time','hash',?)", (time,))
        names = ["os_monitor", "sysinfo_collector"]
        for plugin in names:
            db.execute("INSERT INTO instance_plugins VALUES(1,?,1)", (plugin,))
            db.execute("INSERT INTO instance_plugin_data VALUES(1,?,?)", (plugin, time))
        result = json.dumps({"plugins": [{"name": name} for name in names]})
        for i, note in enumerate(recovery.NOTES[stage], 1):
            payload = json.dumps({"action": "status", "note": "A10-" + note})
            db.execute("INSERT INTO ops_tasks VALUES(?,1,'plugin_action','success',1,'t','t',?)",
                       (i, payload))
            db.execute("INSERT INTO ops_task_targets VALUES(?,?,1,'success',1,'t',?)", (i, i, result))
    db.close()


class Recovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for i, stage in enumerate(("base", "upgrade", "image", "restore")):
            fixture(self.root / stage, stage, i)

    def compare(self, stage="upgrade", source="base"):
        return recovery.check(self.root / source, self.root / stage, stage)

    def damage(self, sql, stage="upgrade"):
        with sqlite3.connect(self.root / stage / "db/app.db") as db:
            db.execute(sql)
        db.close()

    def test_all_paths(self):
        self.assertEqual(self.compare()["total"], 2)
        self.assertEqual(self.compare("image", "upgrade")["retained"], 2)
        self.assertEqual(self.compare("restore")["retained"], 1)

    def test_reused_task_id(self):
        self.damage("UPDATE ops_tasks SET payload_json=replace(payload_json,'recovered','post')",
                    "restore")
        with self.assertRaisesRegex(recovery.Mismatch, "载荷"):
            self.compare("restore")

    def test_image_requires_post_upgrade_result(self):
        self.damage("UPDATE ops_task_targets SET result=json_set(result, '$.plugins[0].version', 'changed') "
                    "WHERE task_id=2", "image")
        with self.assertRaisesRegex(recovery.Mismatch, "历史"):
            self.compare("image", "upgrade")

    def test_wrong_node_or_missing_evidence(self):
        mutations = [
            "UPDATE agents SET agent_uuid='changed'",
            "UPDATE agents SET auth_token_hash='changed'",
            "INSERT INTO agents SELECT * FROM agents",
            "DELETE FROM alert_rules",
            "UPDATE alert_rules SET auto_diagnose=1",
            "INSERT INTO instance_plugins VALUES(1, 'stale', 0)",
            "UPDATE agents SET last_seen_at='2026-12-27 10:00:00+00:00'",
            "DELETE FROM instance_plugins WHERE name='os_monitor'",
            "UPDATE instance_plugin_data SET ts='2026-12-27 09:00:00' WHERE plugin='os_monitor'",
            "UPDATE ops_task_targets SET agent_id=2",
            "UPDATE ops_task_targets SET attempt_id=2",
            "UPDATE ops_task_targets SET result='{}'",
            "DELETE FROM ops_task_targets WHERE task_id=1",
            "UPDATE ops_tasks SET status='failed'",
            "UPDATE ops_tasks SET created_at='changed' WHERE id=1",
        ]
        for index, sql in enumerate(mutations):
            with self.subTest(sql=sql):
                stage = f"test-{index}"
                fixture(self.root / stage, "upgrade", 1)
                self.damage(sql, stage)
                with self.assertRaises(recovery.Mismatch):
                    recovery.check(self.root / "base", self.root / stage, "upgrade")

    def test_local_state_drift(self):
        for index, name in enumerate(recovery.FILES):
            with self.subTest(name=name):
                target = self.root / f"copy-{index}"
                fixture(target, "upgrade", 1)
                with (target / name).open("a") as f:
                    f.write(" ")
                with self.assertRaises(recovery.Mismatch):
                    recovery.check(self.root / "base", target, "upgrade")

    def test_missing_db_not_created(self):
        db = self.root / "upgrade/db/app.db"
        db.unlink()
        with self.assertRaises(sqlite3.Error):
            self.compare()
        self.assertFalse(db.exists())

    def test_cli_does_not_print_bad_record(self):
        self.damage("UPDATE ops_tasks SET payload_json='private-fixture-value'")
        result = subprocess.run(
            [sys.executable, "-B", recovery.__file__, "upgrade", self.root / "base", self.root / "upgrade"],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("private-fixture-value", result.stdout + result.stderr)
        self.assertNotIn(str(self.root), result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
