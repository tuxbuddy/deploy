"""Resolve a replay alert and a specific attempt from their original identities."""
import json
import sys


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def valid_id(value):
    return type(value) is int and value > 0


def identity(state, role, row):
    node = state["agents"][role]
    return (
        valid_id(row.get("project_id")) and row["project_id"] == state["project_id"]
        and valid_id(row.get("agent_id")) and row["agent_id"] == node["id"]
        and bool(node["uuid"]) and row.get("resource_id") == node["uuid"]
    )


def alert_id(state, role, rows):
    pin = state.get("alert_ids", {}).get(role)
    require(pin is None or valid_id(pin), "已登记的告警编号无效")
    hits = [
        row for row in rows
        if identity(state, role, row)
        and valid_id(row.get("rule_id")) and row["rule_id"] == state["rule_id"]
        and row.get("kind") == state["replay"]["metric_throttle"]
        and row.get("source") == "metric"
        and not row.get("target_label") and not row.get("target_value")
        and (pin is None or row.get("id") == pin)
    ]
    require(len(hits) == 1 and valid_id(hits[0].get("id")), f"{role} 组没有唯一匹配的演示告警，请核对原告警编号和资源")
    return hits[0]["id"]


def task_id(state, role, data):
    """Verify the whole list before creating a task. Never substitute a later attempt."""
    pin = state.get("verification_task_ids", {}).get(role)
    if type(pin) is int and pin == 0:
        pin = None
    require(pin is None or valid_id(pin), "已登记的复测编号无效")
    alert = state["alert_ids"][role]
    require(valid_id(alert), "原始告警编号无效")
    ref = f"alert:{alert}"
    rows = data["list"] if data["list"] is not None else []
    require(isinstance(rows, list) and type(data["total"]) is int and data["total"] == len(rows),
            "演示项目任务列表不完整，停止以免重复创建")
    if pin is not None:
        matches = [t for t in rows if t.get("id") == pin]
    else:
        matches = [t for t in rows if t.get("case_ref") in (ref, f"first-diagnosis:{role}")]
        if not matches:
            return None
    require(len(matches) == 1, f"{role} 组验证编号缺失或不唯一，请检查原任务")
    task = matches[0]
    require(valid_id(task.get("id")), "复测编号无效")
    require(task.get("case_ref") == ref and identity(state, role, task) and not task.get("diagnosis_task_id"),
            f"{role} 组旧任务未绑定当前告警或节点，请保留原记录，在独立演练项目复跑")
    name = state["replay"]["metric_throttle"]
    selectors = task.get("selectors") or []
    rules = task.get("thresholds") or []
    require(isinstance(selectors, list) and len(selectors) == 1 and isinstance(selectors[0], dict),
            "缺少唯一复测指标")
    sel = selectors[0]
    require(sel.get("name") == name and sel.get("source") == "metric" and sel.get("agg") == "avg"
            and not sel.get("target_label") and not sel.get("target_value"), "复测目标或聚合方式不符")
    require(isinstance(rules, list) and len(rules) == 1 and isinstance(rules[0], dict)
            and rules[0].get("selector") == f"metric:{name}:avg"
            and rules[0].get("direction") == "decrease" and rules[0].get("min_pct") == 20,
            "复测阈值不符")
    return task["id"]


def main():
    command, path, group = sys.argv[1:]
    with open(path, encoding="utf-8") as file:
        state = json.load(file)
    payload = json.load(sys.stdin)
    if command == "alert":
        print(alert_id(state, group, payload))
    elif command == "task":
        print(task_id(state, group, payload["data"]) or "")
    elif command == "detail":
        print(task_id(state, group, {"list": [payload["data"]["task"]], "total": 1}) or "")
    else:
        raise SystemExit("未知的核对类型")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, TypeError, AttributeError) as exc:
        sys.exit(f"演示关联核对失败，{exc}")
