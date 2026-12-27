"""Check the single-node upgrade fixture on two stopped, extracted copies.

Read only. Never print DB rows, task payloads, credentials or private paths.
See docs/panel-recovery.md for the exact input layout and test sequence.
"""
import argparse
import json
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

PLUGINS = ["os_monitor", "sysinfo_collector"]
FILES = ("manage-console.conf", "manage-service.yaml", "agent-lab/config.yaml",
         "agent-lab/data/http-agent-state.json")
NOTES = {
    "base": ("history",),
    "upgrade": ("history", "post"),
    "image": ("history", "post", "afterimage"),
    "restore": ("history", "recovered"),
}


class Mismatch(Exception):
    pass


def require(ok, reason):
    if not ok:
        raise Mismatch(reason)


def read_snapshot(root, stage, project_id, agent_id):
    path = (root / "db/app.db").resolve()
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "数据库完整性")
        project = db.execute(
            "SELECT id, name, en_name, owner_id FROM projects WHERE id=?", (project_id,)
        ).fetchone()
        require(project is not None, "项目缺失")
        agents = db.execute(
            "SELECT id, agent_uuid, hostname, mac, registered_at, auth_token_hash, "
            "julianday(last_seen_at) FROM agents WHERE project_id=?", (project_id,)
        ).fetchall()
        require(len(agents) == 1 and agents[0][0] == agent_id, "节点数或身份")
        agent = agents[0]
        require(all(agent), "节点身份或心跳不完整")
        rules = db.execute(
            "SELECT id, name, source, kind, comparator, threshold, duration_sec, severity, enabled, "
            "auto_diagnose FROM alert_rules "
            "WHERE project_id=? ORDER BY id", (project_id,)
        ).fetchall()
        require(len(rules) == 1 and rules[0][1:] == (
            "phase-a-cpu", "metric", "cpu_usage", "above", 90, 300, "critical", 1, 0
        ), "告警规则")
        inventory = db.execute(
            "SELECT name, enabled FROM instance_plugins WHERE agent_id=? ORDER BY name",
            (agent_id,)
        ).fetchall()
        require(inventory == [(name, 1) for name in PLUGINS], "采集器清单")
        latest = [db.execute(
            "SELECT max(julianday(ts)) FROM instance_plugin_data WHERE agent_id=? AND plugin=?",
            (agent_id, name)
        ).fetchone()[0] for name in PLUGINS]
        require(all(latest), "缺少采集样本")
        tasks = db.execute(
            "SELECT id, action, status, attempt_id, created_at, finished_at, payload_json "
            "FROM ops_tasks WHERE project_id=? ORDER BY id", (project_id,)
        ).fetchall()
        require(len(tasks) == len(NOTES[stage]), "任务数不符")
        checked = []
        for row, note in zip(tasks, NOTES[stage]):
            require(row[1:3] == ("plugin_action", "success") and row[4] and row[5], "任务未完成")
            payload = json.loads(row[-1])
            require(isinstance(payload, dict) and payload.get("action") == "status"
                    and payload.get("note") == "A10-" + note, "任务载荷或顺序")
            targets = db.execute(
                "SELECT id, agent_id, status, attempt_id, finished_at, result "
                "FROM ops_task_targets WHERE task_id=?", (row[0],)
            ).fetchall()
            require(len(targets) == 1, "任务目标数")
            target = targets[0]
            require(target[1:4] == (agent_id, "success", row[3]) and target[4], "任务目标或尝试编号")
            result = json.loads(target[-1])
            plugins = result.get("plugins") if isinstance(result, dict) else None
            require(isinstance(plugins, list) and len(plugins) == 2
                    and all(isinstance(item, dict) for item in plugins)
                    and sorted(item.get("name", "") for item in plugins) == PLUGINS, "插件返回")
            checked.append((row, target))

    files = [(root / rel).read_bytes() for rel in FILES]
    require(all(files), "空配置或状态")
    state = json.loads(files[-1])
    require(isinstance(state, dict) and state.get("agent_id") == agent_id
            and state.get("agent_token"), "节点注册状态")
    return (project, agent[:-1], rules, files), (agent[-1], *latest), checked


def check(before, after, stage, project_id=1, agent_id=1):
    # An image-only rollback keeps the upgraded database. Full recovery
    # starts from the pre-migration snapshot and may reuse numeric task IDs.
    source = "upgrade" if stage == "image" else "base"
    previous, times, tasks = read_snapshot(before, source, project_id, agent_id)
    current, latest, observed = read_snapshot(after, stage, project_id, agent_id)
    require(previous == current, "项目、身份、规则、配置或状态文件发生变化")
    require(tasks == observed[:len(tasks)], "历史任务或结果发生变化")
    require(all(new > old for old, new in zip(times, latest)), "缺少更新的心跳或采集样本")
    return {"stage": stage, "retained": len(tasks), "total": len(observed),
            "newer_plugin_streams": len(PLUGINS)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("upgrade", "image", "restore"))
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--project-id", type=int, default=1)
    parser.add_argument("--agent-id", type=int, default=1)
    args = parser.parse_args()
    try:
        report = check(args.before, args.after, args.stage, args.project_id, args.agent_id)
    except Mismatch as exc:
        print("FAIL", exc, file=sys.stderr)
        return 1
    except (OSError, sqlite3.Error, ValueError, TypeError) as exc:
        print("FAIL", type(exc).__name__, file=sys.stderr)
        return 1
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
