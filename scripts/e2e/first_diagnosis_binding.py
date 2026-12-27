"""Choose the original replay alert and verify the immutable task binding."""
import json
import sys


def same_resource(row, state, role):
    node = state["agents"][role]
    return (
        row.get("project_id") == state["project_id"]
        and row.get("agent_id") == node["id"]
        and row.get("resource_id") == node["uuid"]
    )


def alert_id(rows, state, role):
    saved = state.get("alert_ids", {}).get(role)
    matches = [
        row["id"] for row in rows
        if same_resource(row, state, role)
        and row.get("rule_id") == state["rule_id"]
        and row.get("kind") == state["replay"]["metric_throttle"]
        and row.get("source") == "metric"
        and not row.get("target_label")
        and not row.get("target_value")
        and isinstance(row.get("id"), int) and row["id"] > 0
        and (not saved or row["id"] == saved)
    ]
    if len(matches) != 1:
        raise ValueError(f"{role} 组没有唯一匹配的演示告警，请核对项目、规则、节点和原始告警 ID")
    return matches[0]


def same_metric(row, state):
    selectors = row.get("selectors") or []
    if len(selectors) != 1 or not isinstance(selectors[0], dict):
        return False
    sel = selectors[0]
    return (
        sel.get("source") == "metric"
        and sel.get("name") == state["replay"]["metric_throttle"]
        and sel.get("agg") == "avg"
        and not sel.get("target_label")
        and not sel.get("target_value")
    )


def task_id(rows, state, role):
    ref = "alert:" + str(state["alert_ids"][role])
    matches = [
        row["id"] for row in rows
        if row.get("case_ref") == ref and same_resource(row, state, role)
        and same_metric(row, state)
        and not row.get("diagnosis_task_id")
        and isinstance(row.get("id"), int) and row["id"] > 0
    ]
    saved = state.get("verification_task_ids", {}).get(role)
    if saved:
        if saved not in matches:
            raise ValueError(f"{role} 组的已登记任务与当前告警不一致，请先查看旧记录。新版演示请使用空白演示项目")
        return saved
    if not matches and any(same_resource(row, state, role) and row.get("case_ref") in (ref, "first-diagnosis:" + role)
                           for row in rows):
        raise ValueError(f"{role} 组已有不同判据或旧版验证，请核对原任务，避免重复创建")
    if len(matches) > 1:
        raise ValueError(f"{role} 组存在多条可用复测，请核对任务 ID")
    return matches[0] if matches else ""


def main():
    _, mode, path, role = sys.argv
    with open(path, encoding="utf-8") as f:
        state = json.load(f)
    data = json.load(sys.stdin)
    if mode == "alert":
        print(alert_id(data, state, role))
        return
    payload = data["data"]
    if mode == "task":
        print(task_id([payload["task"]], state, role))
    elif mode == "find":
        print(task_id(payload.get("list") or [], state, role))
    else:
        raise ValueError("未知的核对类型")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, TypeError) as exc:
        sys.exit(f"演示关联核对失败，{exc}")
