#!/usr/bin/env python3
"""中继全链路演练（tuxbuddy/manage#20）的 API/指标辅助脚本。

由 scripts/e2e/relay-fullchain.sh 调用；标准库实现（urllib/json），负责：
  setup               登录、建演练项目、导入 4 台固定 MAC 资产、铸 4 枚一次性令牌
  wait-agents         轮询资产被真实 agent 按 MAC 认领，拿到 agent_id
  create-apply        通过控制台 API 创建 4 个 relay 节点并 apply，等待下发任务成功
  metrics-wait-failure 查询插件遥测 relay.open_total，确认出现 no_route/unreachable
  metrics-streams     查询 relay.streams_active / streams_total，记录峰值并发
  memory-max          解析 docker stats 采样日志，输出各容器峰值内存
  summary             汇总结果写 summary.json / summary.md
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from typing import Any


def api(base: str, method: str, path: str, token: str = "", body: Any = None, timeout: int = 30) -> Any:
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(base.rstrip("/") + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as exc:
        raw = exc.read()
        try:
            parsed = json.loads(raw)
            msg = parsed.get("message") or raw.decode(errors="replace")[:300]
        except Exception:
            msg = raw.decode(errors="replace")[:300]
        raise RuntimeError(f"{method} {path} HTTP {exc.code}: {msg}") from None
    try:
        return json.loads(raw)
    except Exception as exc:
        raise RuntimeError(f"{method} {path} invalid JSON: {exc}") from None


def api_data(base: str, method: str, path: str, token: str = "", body: Any = None, timeout: int = 30) -> Any:
    env = api(base, method, path, token, body, timeout)
    if not isinstance(env, dict) or env.get("code") != 0:
        msg = env.get("message") if isinstance(env, dict) else env
        raise RuntimeError(f"{method} {path} code != 0: {msg}")
    return env.get("data")


def write_json(path: str, payload: Any) -> None:
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
        fh.write("\n")


def cmd_setup(args: argparse.Namespace) -> int:
    names = ["a", "b", "c", "d"]
    macs = [m.strip().lower() for m in args.macs.split(",")]
    if len(macs) != 4:
        raise RuntimeError("--macs must contain 4 comma-separated MACs")
    login = api_data(args.base, "POST", "/api/v1/auth/login", body={"username": args.user, "password": args.password})
    token = login["token"]

    projects = api_data(args.base, "GET", "/api/v1/projects?page=1&page_size=200", token=token, timeout=30)
    project_id = 0
    for item in projects.get("list") or []:
        if item.get("name") == args.project_name:
            project_id = int(item["id"])
            break
    if not project_id:
        created = api_data(args.base, "POST", "/api/v1/projects", token=token, body={
            "name": args.project_name,
            "en_name": args.project_name,
            "organization": "e2e",
            "description": "中继全链路演练（manage#20）",
        })
        project_id = int(created["project"]["id"])

    agents = []
    for idx, name in enumerate(names):
        agents.append({
            "hostname": f"relay-{name}",
            "ip": f"10.66.0.{11 + idx}",
            "mac": macs[idx],
            "os_name": "linux",
            "os_family": "linux",
            "arch": "amd64",
            "server_sub_type": "physical",
            "maintainer": "e2e",
        })
    api_data(args.base, "POST", f"/api/v1/projects/{project_id}/agents/import", token=token, body={"agents": agents})

    tokens = {}
    for name in names:
        minted = api_data(args.base, "POST", "/api/v1/agent-register-tokens", token=token, body={
            "description": f"relay-fullchain-{name}", "ttl_hours": 2,
        })
        tokens[name] = minted["token_value"]

    write_json(args.out, {
        "base": args.base,
        "token": token,
        "project_id": project_id,
        "project_name": args.project_name,
        "macs": dict(zip(names, macs)),
        "register_tokens": tokens,
    })
    print(f"project_id={project_id} assets=4 tokens=4")
    return 0


def cmd_wait_agents(args: argparse.Namespace) -> int:
    setup = json.load(open(args.setup, encoding="utf-8"))
    base, token, project_id = setup["base"], setup["token"], setup["project_id"]
    mac_to_name = {v.lower(): k for k, v in setup["macs"].items()}
    deadline = time.time() + args.timeout
    found: dict[str, Any] = {}
    while time.time() < deadline:
        data = api_data(base, "GET", f"/api/v1/projects/{project_id}/instances?page=1&page_size=200", token=token, timeout=30)
        found = {}
        for item in data.get("list") or []:
            mac = (item.get("mac") or "").lower()
            if mac in mac_to_name and item.get("agent_installed"):
                found[mac_to_name[mac]] = {
                    "agent_id": int(item["id"]),
                    "hostname": item.get("hostname", ""),
                    "mac": mac,
                }
        if len(found) == 4:
            break
        time.sleep(2)
    if len(found) != 4:
        missing = sorted(set(mac_to_name.values()) - set(found))
        raise RuntimeError(f"agents not claimed within {args.timeout}s; missing={missing}")
    write_json(args.out, {"agents": found})
    print("agents claimed: " + ", ".join(f"{k}={v['agent_id']}" for k, v in sorted(found.items())))
    return 0


def relay_payloads(project_id: int, agents: dict[str, Any]) -> dict[str, dict[str, Any]]:
    limits = {"max_streams": 2048, "hop_limit": 16, "open_timeout_ms": 5000}
    telemetry = {"enabled": True, "push_interval": "2s"}

    def tls(name: str) -> dict[str, Any]:
        return {
            "cert_source": "manual",
            "ca_file": "/etc/relay-tls/ca.crt",
            "cert_file": f"/etc/relay-tls/{name}.crt",
            "key_file": f"/etc/relay-tls/{name}.key",
            "server_name": "",
            "verify_identity": True,
            "crl_file": "",
        }

    return {
        "a": {
            "agent_id": agents["a"]["agent_id"], "name": "relay-a-ingress", "node_id": "/chain/a",
            "enabled": True, "listen": "0.0.0.0:19443", "links": [], "expose": [],
            "ingress": [{"listen": "0.0.0.0:18090", "target": "/chain/a/b/c/d", "service": "http"}],
            "limits": limits, "tls": tls("a"), "telemetry": telemetry,
        },
        "b": {
            "agent_id": agents["b"]["agent_id"], "name": "relay-b", "node_id": "/chain/a/b",
            "enabled": True, "listen": "0.0.0.0:19443",
            "links": [{"peer_id": "/chain/a", "addr": "relay-a:19443", "dial": "self"}],
            "expose": [], "ingress": [], "limits": limits, "tls": tls("b"), "telemetry": telemetry,
        },
        "c": {
            "agent_id": agents["c"]["agent_id"], "name": "relay-c", "node_id": "/chain/a/b/c",
            "enabled": True, "listen": "0.0.0.0:19443",
            "links": [{"peer_id": "/chain/a/b", "addr": "relay-b:19443", "dial": "self"}],
            "expose": [], "ingress": [], "limits": limits, "tls": tls("c"), "telemetry": telemetry,
        },
        "d": {
            "agent_id": agents["d"]["agent_id"], "name": "relay-d-endpoint", "node_id": "/chain/a/b/c/d",
            "enabled": True, "listen": "",
            "links": [{"peer_id": "/chain/a/b/c", "addr": "relay-c:19443", "dial": "self"}],
            "expose": [{"name": "http", "addr": "relay-echo:8080", "allow_from": ["/chain/a"]}],
            "ingress": [], "limits": limits, "tls": tls("d"), "telemetry": telemetry,
        },
    }


def cmd_create_apply(args: argparse.Namespace) -> int:
    setup = json.load(open(args.setup, encoding="utf-8"))
    agents = json.load(open(args.agents, encoding="utf-8"))["agents"]
    base, token, project_id = setup["base"], setup["token"], setup["project_id"]
    payloads = relay_payloads(project_id, agents)
    nodes: dict[str, Any] = {}
    tasks: dict[str, Any] = {}
    for name in ["a", "b", "c", "d"]:
        created = api_data(base, "POST", f"/api/v1/projects/{project_id}/relay/nodes", token=token, body=payloads[name])
        node = created["node"]
        nodes[name] = {"id": int(node["id"]), "agent_id": payloads[name]["agent_id"],
                       "node_id": payloads[name]["node_id"], "name": payloads[name]["name"]}
        applied = api_data(base, "POST", f"/api/v1/relay/nodes/{node['id']}/apply", token=token, body={})
        tasks[name] = {"task_id": int(applied["task"]["id"]), "status": applied["task"].get("status", "")}
    deadline = time.time() + args.timeout
    pending = set(tasks.keys())
    while pending and time.time() < deadline:
        for name in sorted(list(pending)):
            task_id = tasks[name]["task_id"]
            detail = api_data(base, "GET", f"/api/v1/ops-tasks/{task_id}", token=token)["task"]
            status = detail.get("status", "")
            tasks[name]["status"] = status
            tasks[name]["reason"] = detail.get("reason", "")
            tasks[name]["targets"] = detail.get("targets")
            if status in ("success", "partial_success", "failed", "canceled", "unknown"):
                pending.discard(name)
        if pending:
            time.sleep(1)
    write_json(args.out, {"nodes": nodes, "tasks": tasks})
    for name in sorted(tasks):
        t = tasks[name]
        print(f"apply {name}: task={t['task_id']} status={t['status']} reason={t.get('reason', '')}")
        if t["status"] != "success":
            raise RuntimeError(f"relay {name} configure task {t['task_id']} failed: {t['status']} {t.get('reason', '')}")
    return 0


def cmd_metrics_wait_failure(args: argparse.Namespace) -> int:
    deadline = time.time() + args.timeout
    codes: dict[str, float] = {}
    rows_last = 0
    while time.time() < deadline:
        to = int(time.time()) + 60
        data = api_data(args.base, "GET",
                        f"/api/v1/projects/{args.project}/metrics?agent_id={args.agent_id}&metric=relay.open_total&from=1&to={to}&limit=5000",
                        token=args.token, timeout=30)
        rows_last = len(data.get("list") or [])
        codes = {}
        for row in data.get("list") or []:
            tags = row.get("tags") or ""
            val = float(row.get("value") or 0)
            m = re.search(r"result=([a-z_]+)", tags)
            if not m:
                continue
            code = m.group(1)
            codes[code] = max(codes.get(code, 0.0), val)
        if codes.get("no_route", 0) > 0 or codes.get("unreachable", 0) > 0:
            break
        time.sleep(1)
    failure_codes = {k: v for k, v in codes.items() if k in ("no_route", "unreachable") and v > 0}
    write_json(args.out, {"rows": rows_last, "open_total_max": codes, "failure_codes": failure_codes})
    if not failure_codes:
        raise RuntimeError(f"no no_route/unreachable metric observed within {args.timeout}s (open_total={codes}, rows={rows_last})")
    print("failure codes: " + json.dumps(failure_codes, ensure_ascii=False))
    return 0


def cmd_metrics_streams(args: argparse.Namespace) -> int:
    deadline = time.time() + args.timeout
    active_max = 0.0
    total_max = 0.0
    open_ok_max = 0.0
    tuple_answer = None
    while time.time() < deadline:
        to = int(time.time()) + 60
        vals_by_metric = {}
        # 入口节点 A 只负责发起 OPEN（open_total 在 A）；活跃/累计 stream 计数在
        # 接收并转发 stream 的中间节点 B（streams_active / streams_total）。
        for metric, agent_id in (("relay.streams_active", args.agent_relay),
                                 ("relay.streams_total", args.agent_relay),
                                 ("relay.open_total", args.agent_id)):
            data = api_data(args.base, "GET",
                            f"/api/v1/projects/{args.project}/metrics?agent_id={agent_id}&metric={metric}&from=1&to={to}&limit=5000",
                            token=args.token, timeout=30)
            vals = []
            for row in data.get("list") or []:
                tags = row.get("tags") or ""
                if metric == "relay.open_total" and "result=ok" not in tags:
                    continue
                vals.append(float(row.get("value") or 0))
            vals_by_metric[metric] = vals
        active_vals = vals_by_metric.get("relay.streams_active") or []
        total_vals = vals_by_metric.get("relay.streams_total") or []
        ok_vals = vals_by_metric.get("relay.open_total") or []
        active_max = max([active_max] + active_vals)
        total_max = max([total_max] + total_vals)
        open_ok_max = max([open_ok_max] + ok_vals)
        tuple_answer = {
            "streams_active_rows": len(active_vals),
            "streams_active_values": sorted(set(active_vals))[-5:],
            "streams_total_rows": len(total_vals),
            "streams_total_values": sorted(set(total_vals))[-5:],
            "open_ok_rows": len(ok_vals),
        }
        if active_max >= args.expect_min and total_max > 0 and open_ok_max > 0:
            break
        time.sleep(1)
    # 附带各节点 relay.open_total 全结果分布（诊断/留档）：用于区分入口/中继哪一跳失败。
    open_results = {}
    agent_ids = [args.agent_id, args.agent_relay]
    for item in (args.agent_extra or "").split(","):
        item = item.strip()
        if item.isdigit():
            agent_ids.append(int(item))
    to = int(time.time()) + 60
    for aid in sorted(set(agent_ids)):
        data = api_data(args.base, "GET",
                        f"/api/v1/projects/{args.project}/metrics?agent_id={aid}&metric=relay.open_total&from=1&to={to}&limit=5000",
                        token=args.token, timeout=30)
        maxes = {}
        for row in data.get("list") or []:
            tags = row.get("tags") or ""
            m = re.search(r"result=([a-z_]+)", tags)
            if not m:
                continue
            code = m.group(1)
            maxes[code] = max(maxes.get(code, 0.0), float(row.get("value") or 0))
        open_results[str(aid)] = maxes
    write_json(args.out, {
        "agent_entry": args.agent_id,
        "agent_relay": args.agent_relay,
        "streams_active_max": active_max,
        "streams_total_max": total_max,
        "open_ok_max": open_ok_max,
        "expect_min": args.expect_min,
        "open_results_by_agent": open_results,
        "debug": tuple_answer,
    })
    print(f"streams_active_max={active_max} streams_total_max={total_max} open_ok_max={open_ok_max}")
    if active_max < args.expect_min:
        raise RuntimeError(f"relay.streams_active peak {active_max} < expected {args.expect_min}")
    return 0


def parse_mem_mib(raw: str) -> float:
    m = re.match(r"^([0-9.]+)\s*([A-Za-z]+)", raw.strip())
    if not m:
        return 0.0
    val = float(m.group(1))
    unit = m.group(2).lower()
    if unit in ("b",):
        return val / (1024.0 * 1024.0)
    if unit in ("kib", "kb"):
        return val / 1024.0 if unit == "kib" else val * 1000.0 / (1024.0 * 1024.0)
    if unit in ("mib", "mb"):
        return val if unit == "mib" else val * 1e6 / (1024.0 * 1024.0)
    if unit in ("gib", "gb"):
        return val * 1024.0 if unit == "gib" else val * 1e9 / (1024.0 * 1024.0)
    return val


def cmd_memory_max(args: argparse.Namespace) -> int:
    peaks: dict[str, float] = {}
    samples = 0
    timestamp = 0
    with open(args.log, encoding="utf-8", errors="ignore") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            if line.startswith("T "):
                timestamp += 1
                continue
            parts = line.split(None, 1)
            if len(parts) != 2:
                continue
            name, usage = parts
            used = usage.split("/")[0].strip()
            mib = parse_mem_mib(used)
            samples += 1
            peaks[name] = max(peaks.get(name, 0.0), round(mib, 2))
    name_map = {}
    for item in (args.names or "").split(","):
        if "=" in item:
            k, v = item.split("=", 1)
            name_map[k] = v
    out = {}
    for name, peak in peaks.items():
        label = name_map.get(name, name)
        out[label] = {"container": name, "peak_mib": peak}
    write_json(args.out, {"samples": samples, "timestamps": timestamp, "peaks": out})
    print(json.dumps(out, ensure_ascii=False))
    return 0


def read_json(path: str) -> Any:
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return None


def cmd_summary(args: argparse.Namespace) -> int:
    perf = read_json(os.path.join(args.out_dir, "perf-loadtest.json"))
    failover = read_json(os.path.join(args.out_dir, "failover-metrics.json"))
    streams = read_json(os.path.join(args.out_dir, "streams-metrics.json"))
    memory = read_json(os.path.join(args.out_dir, "perf-memory-max.json"))
    agents = read_json(args.agents) if args.agents else None
    nodes = read_json(args.nodes) if args.nodes else None
    summary = {
        "issue": "tuxbuddy/manage#20",
        "mode": args.mode,
        "verdict": "PASS" if args.failures == 0 else "FAIL",
        "failures": args.failures,
        "timings": {
            "chain_up_sec": args.chain_up,
            "failover_recovery_sec": args.recovery,
        },
        "smoke_ok": args.smoke_ok == "1",
        "failover": {
            "ran": args.failover_ran == "1",
            "http_failed": args.failover_failed == "1",
            "failure_code": args.failure_code,
            "recovered": args.failover_recovered == "1",
            "metrics": failover,
        },
        "perf": {
            "ran": args.perf_ran == "1",
            "ok": args.perf_ok == "1",
            "streams": args.streams,
            "duration": args.duration,
            "loadtest": perf,
            "relay_metrics": streams,
            "memory": memory,
        },
        "topology": {
            "agents": agents.get("agents") if isinstance(agents, dict) else None,
            "nodes": nodes.get("nodes") if isinstance(nodes, dict) else None,
            "tasks": nodes.get("tasks") if isinstance(nodes, dict) else None,
        },
        "artifacts_dir": args.out_dir,
    }
    write_json(os.path.join(args.out_dir, "summary.json"), summary)

    lines = [
        f"## relay fullchain — {args.mode}",
        "",
        f"- verdict: **{summary['verdict']}** (failures={args.failures})",
        f"- smoke: {'PASS' if summary['smoke_ok'] else 'FAIL'} (chain_up={args.chain_up}s)",
    ]
    if args.failover_ran == "1":
        lines.append(f"- failover: http_failed={args.failover_failed == '1'} failure_code={args.failure_code or '-'} "
                     f"recovered={args.failover_recovered == '1'} recovery={args.recovery}s")
        if failover:
            lines.append(f"  - relay.open_total failure codes: {json.dumps((failover or {}).get('failure_codes'), ensure_ascii=False)}")
    if args.perf_ran == "1" and perf:
        lat = perf.get("latency_ms") or {}
        lines += [
            f"- perf: streams={perf.get('streams')} peak_concurrent={perf.get('peak_concurrent')} "
            f"requests={perf.get('requests_total')} errors={perf.get('errors_total')}",
            f"  - qps={perf.get('qps')} throughput={perf.get('throughput_mbps')} Mbps "
            f"p50={lat.get('p50')}ms p95={lat.get('p95')}ms p99={lat.get('p99')}ms",
        ]
        if streams:
            lines.append(f"  - telemetry: streams_active_max={streams.get('streams_active_max')} "
                         f"streams_total_max={streams.get('streams_total_max')} open_ok_max={streams.get('open_ok_max')}")
        if memory and memory.get("peaks"):
            mem = ", ".join(f"{k}={v.get('peak_mib')}MiB" for k, v in sorted(memory["peaks"].items()))
            lines.append(f"  - container peak memory: {mem}")
    if args.failures > 0:
        lines.append(f"- see logs/artifacts: {args.out_dir}")
    md = "\n".join(lines) + "\n"
    with open(os.path.join(args.out_dir, "summary.md"), "w", encoding="utf-8") as fh:
        fh.write(md)
    print(md)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("setup")
    p.add_argument("--base", required=True)
    p.add_argument("--user", default="admin")
    p.add_argument("--password", required=True)
    p.add_argument("--project-name", default="relay-fullchain")
    p.add_argument("--macs", required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_setup)

    p = sub.add_parser("wait-agents")
    p.add_argument("--setup", required=True)
    p.add_argument("--timeout", type=int, default=180)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_wait_agents)

    p = sub.add_parser("create-apply")
    p.add_argument("--setup", required=True)
    p.add_argument("--agents", required=True)
    p.add_argument("--timeout", type=int, default=120)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_create_apply)

    p = sub.add_parser("metrics-wait-failure")
    p.add_argument("--base", required=True)
    p.add_argument("--token", required=True)
    p.add_argument("--project", type=int, required=True)
    p.add_argument("--agent-id", type=int, required=True)
    p.add_argument("--timeout", type=int, default=30)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_metrics_wait_failure)

    p = sub.add_parser("metrics-streams")
    p.add_argument("--base", required=True)
    p.add_argument("--token", required=True)
    p.add_argument("--project", type=int, required=True)
    p.add_argument("--agent-id", type=int, required=True, help="entry node agent id (open_total)")
    p.add_argument("--agent-relay", type=int, required=True, help="relay node agent id (streams_active/streams_total)")
    p.add_argument("--agent-extra", default="", help="comma-separated extra agent ids for relay.open_total diagnostics")
    p.add_argument("--expect-min", type=float, default=0)
    p.add_argument("--timeout", type=int, default=20)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_metrics_streams)

    p = sub.add_parser("memory-max")
    p.add_argument("--log", required=True)
    p.add_argument("--names", default="")
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_memory_max)

    p = sub.add_parser("summary")
    p.add_argument("--out-dir", required=True)
    p.add_argument("--mode", required=True)
    p.add_argument("--streams", default="0")
    p.add_argument("--duration", default="0s")
    p.add_argument("--failures", type=int, required=True)
    p.add_argument("--chain-up", default="0")
    p.add_argument("--smoke-ok", default="0")
    p.add_argument("--failover-ran", default="0")
    p.add_argument("--failover-failed", default="0")
    p.add_argument("--failure-code", default="")
    p.add_argument("--failover-recovered", default="0")
    p.add_argument("--recovery", default="0")
    p.add_argument("--perf-ran", default="0")
    p.add_argument("--perf-ok", default="0")
    p.add_argument("--agents", default="")
    p.add_argument("--nodes", default="")
    p.set_defaults(func=cmd_summary)

    args = parser.parse_args()
    try:
        return args.func(args)
    except Exception as exc:
        print(f"relay-fullchain-api {args.cmd} failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
