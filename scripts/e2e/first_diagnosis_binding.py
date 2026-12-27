"""Match first-diagnosis resources without relying on labels or list order."""
import json
import sys


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def identity(state, role, row):
    node = state["agents"][role]
    return (row.get("project_id"), row.get("agent_id"), row.get("resource_id")) == (
        state["project_id"], node["id"], node["uuid"])


def alert_id(state, role, rows):
    pin = state.get("alert_ids", {}).get(role)
    hits = [a for a in rows if identity(state, role, a) and a.get("rule_id") == state["rule_id"]
            and a.get("kind") == state["replay"]["metric_throttle"] and (not pin or a["id"] == pin)]
    require(len(hits) == 1, f"{role} 缺少唯一的演练告警，请检查规则和已保存的编号")
    ident = hits[0]["id"]
    require(type(ident) is int and ident > 0, "invalid alert id")
    return ident


def task_id(state, role, data):
    pin = state["verification_task_ids"].get(role)
    ref = f'alert:{state["alert_ids"][role]}'
    rows = data["list"] or []
    require(data["total"] == len(rows), "演示项目任务列表不完整，停止以免重复创建")
    matches = [t for t in rows if t.get("case_ref") in (ref, f"first-diagnosis:{role}") or
               (pin and t["id"] == pin)]
    if not matches and not pin:
        return None
    require(len(matches) == 1, f"{role} 的验证编号缺失或不唯一，请核对后继续")
    t = matches[0]
    require(type(t["id"]) is int and t["id"] > 0 and (not pin or pin == t["id"]), "invalid task id")
    require(t.get("case_ref") == ref and identity(state, role, t) and not t.get("diagnosis_task_id"),
            f"{role} 旧任务未绑定当前告警或节点，保留旧记录，请在独立演练环境复跑")
    name = state["replay"]["metric_throttle"]
    sel = t.get("selectors") or []
    rules = t.get("thresholds") or []
    require(len(sel) == 1 and sel[0].get("name") == name and sel[0].get("source") == "metric"
            and sel[0].get("agg") == "avg" and not sel[0].get("target_label")
            and not sel[0].get("target_value"), "复测目标或聚合方式不符")
    require(len(rules) == 1 and rules[0].get("selector") == f"metric:{name}:avg"
            and rules[0].get("direction") == "decrease" and rules[0].get("min_pct") == 20,
            "复测阈值不符")
    return t["id"]


if __name__ == "__main__":
    command, path, group = sys.argv[1:]
    with open(path, encoding="utf-8") as f:
        saved = json.load(f)
    payload = json.load(sys.stdin)
    if command == "alert":
        print(alert_id(saved, group, payload))
    elif command == "task":
        print(task_id(saved, group, payload["data"]) or "")
    else:
        raise SystemExit("unknown command")
