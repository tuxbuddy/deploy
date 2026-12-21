#!/usr/bin/env python3
"""中继全链路演练（tuxbuddy/deploy#20）的 API/指标辅助脚本。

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
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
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
            "description": "中继全链路演练（deploy#20）",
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


def relay_payloads(project_id: int, agents: dict[str, Any], e2e: bool = False,
                   ha: bool = False, ha_proxy_addr: str = "",
                   flow_bandwidth_mbps: float = 0.0, flow_idle_ms: int = 0) -> dict[str, dict[str, Any]]:
    limits = {"max_streams": 2048, "hop_limit": 16, "open_timeout_ms": 5000}
    telemetry = {"enabled": True, "push_interval": "2s"}

    def e2e_cfg(name: str, enabled: bool) -> dict[str, Any]:
        if not enabled:
            return {"enabled": False, "tls": {"ca_file": "", "cert_file": "", "key_file": "", "server_name": ""}}
        return {
            "enabled": True,
            "tls": {
                "ca_file": "/etc/relay-tls/ca.crt",
                "cert_file": f"/etc/relay-tls/{name}.crt",
                "key_file": f"/etc/relay-tls/{name}.key",
                "server_name": "relay-d",
            },
        }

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

    payloads = {
        "a": {
            "agent_id": agents["a"]["agent_id"], "name": "relay-a-ingress", "node_id": "/chain/a",
            "enabled": True, "listen": "0.0.0.0:19443", "links": [], "expose": [],
            "ingress": [{"listen": "0.0.0.0:18090", "target": "/chain/a/b/c/d", "service": "http", **({"e2e": True} if e2e else {})}],
            "limits": dict(limits), "tls": tls("a"), "telemetry": telemetry, "e2e": e2e_cfg("a", e2e),
        },
        "b": {
            "agent_id": agents["b"]["agent_id"], "name": "relay-b", "node_id": "/chain/a/b",
            "enabled": True, "listen": "0.0.0.0:19443",
            "links": [{"peer_id": "/chain/a", "addr": "relay-a:19443", "dial": "self"}],
            "expose": [], "ingress": [], "limits": dict(limits), "tls": tls("b"), "telemetry": telemetry, "e2e": e2e_cfg("b", False),
        },
        "c": {
            "agent_id": agents["c"]["agent_id"], "name": "relay-c", "node_id": "/chain/a/b/c",
            "enabled": True, "listen": "0.0.0.0:19443",
            "links": [{"peer_id": "/chain/a/b", "addr": "relay-b:19443", "dial": "self"}],
            "expose": [], "ingress": [], "limits": dict(limits), "tls": tls("c"), "telemetry": telemetry, "e2e": e2e_cfg("c", False),
        },
        "d": {
            "agent_id": agents["d"]["agent_id"], "name": "relay-d-endpoint", "node_id": "/chain/a/b/c/d",
            "enabled": True, "listen": "",
            "links": [{"peer_id": "/chain/a/b/c", "addr": "relay-c:19443", "dial": "self"}],
            "expose": [{"name": "http", "addr": "relay-echo:8080", "allow_from": ["/chain/a"], **({"e2e": True} if e2e else {})}],
            "ingress": [], "limits": dict(limits), "tls": tls("d"), "telemetry": telemetry, "e2e": e2e_cfg("d", e2e),
        },
    }
    if flow_bandwidth_mbps > 0 or flow_idle_ms > 0:
        # 流控演练（manage-agent#105）：在入口 A 设置节点级带宽上限/流空闲超时。
        payloads["a"]["limits"]["bandwidth_mbps"] = flow_bandwidth_mbps
        payloads["a"]["limits"]["idle_timeout_ms"] = flow_idle_ms
    if ha:
        # 双上游主备（manage-agent#104）：C 拨号 B 的主链路经可杀 TCP 代理（priority 0），
        # 备链路直连 relay-b:19443（priority 1）；B 作为父节点也需开启 HA 以保留备 session。
        payloads["b"]["ha"] = {"enabled": True, "failback": False}
        payloads["c"]["ha"] = {"enabled": True, "failback": False}
        # 主链路经宿主机代理地址（host.docker.internal）拨号，外层 mTLS 按证书 SAN 校验。
        payloads["c"]["tls"]["server_name"] = "relay-b"
        payloads["c"]["links"] = [
            {"peer_id": "/chain/a/b", "addr": ha_proxy_addr, "dial": "self", "priority": 0},
            {"peer_id": "/chain/a/b", "addr": "relay-b:19443", "dial": "self", "priority": 1},
        ]
    return payloads


def cmd_create_apply(args: argparse.Namespace) -> int:
    setup = json.load(open(args.setup, encoding="utf-8"))
    agents = json.load(open(args.agents, encoding="utf-8"))["agents"]
    base, token, project_id = setup["base"], setup["token"], setup["project_id"]
    payloads = relay_payloads(project_id, agents, e2e=args.e2e, ha=args.ha, ha_proxy_addr=args.ha_proxy_addr,
                              flow_bandwidth_mbps=args.flow_bandwidth_mbps, flow_idle_ms=args.flow_idle_ms)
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


def node_payload(node: dict[str, Any]) -> dict[str, Any]:
    return {
        "agent_id": int(node["agent_id"]),
        "name": node.get("name", ""),
        "node_id": node.get("node_id", ""),
        "enabled": bool(node.get("enabled")),
        "listen": node.get("listen") or "",
        "links": node.get("links") or [],
        "expose": node.get("expose") or [],
        "ingress": node.get("ingress") or [],
        "limits": node.get("limits") or {},
        "tls": node.get("tls") or {},
        "telemetry": node.get("telemetry") or {},
        "e2e": node.get("e2e") or {},
        "ha": node.get("ha") or {},
    }


def get_node(base: str, token: str, node_id: int) -> dict[str, Any]:
    return api_data(base, "GET", f"/api/v1/relay/nodes/{node_id}", token=token, timeout=30)["node"]


def update_node(base: str, token: str, node: dict[str, Any], mutate) -> dict[str, Any]:
    payload = node_payload(node)
    mutate(payload)
    updated = api_data(base, "PUT", f"/api/v1/relay/nodes/{node['id']}", token=token, body=payload, timeout=30)
    return updated["node"]


def apply_and_wait(base: str, token: str, node_id: int, timeout: int = 120) -> int:
    applied = api_data(base, "POST", f"/api/v1/relay/nodes/{node_id}/apply", token=token, body={}, timeout=30)
    task_id = int(applied["task"]["id"])
    deadline = time.time() + timeout
    status = ""
    reason = ""
    while time.time() < deadline:
        detail = api_data(base, "GET", f"/api/v1/ops-tasks/{task_id}", token=token, timeout=30)["task"]
        status = detail.get("status", "")
        reason = detail.get("reason", "")
        if status in ("success", "partial_success", "failed", "canceled", "unknown"):
            break
        time.sleep(1)
    if status != "success":
        raise RuntimeError(f"apply node {node_id} task {task_id} failed: {status} {reason}")
    return task_id


def open_results(base: str, token: str, project: int, agent_id: int) -> dict[str, float]:
    to = int(time.time()) + 60
    data = api_data(base, "GET",
                    f"/api/v1/projects/{project}/metrics?agent_id={agent_id}&metric=relay.open_total&from=1&to={to}&limit=5000",
                    token=token, timeout=30)
    out: dict[str, float] = {}
    for row in data.get("list") or []:
        m = re.search(r"result=([a-z0-9_]+)", row.get("tags") or "")
        if not m:
            continue
        out[m.group(1)] = max(out.get(m.group(1), 0.0), float(row.get("value") or 0))
    return out


def wait_open_result(base: str, token: str, project: int, agent_id: int,
                     code: str, timeout: int = 30) -> dict[str, float]:
    deadline = time.time() + timeout
    seen: dict[str, float] = {}
    while time.time() < deadline:
        seen = open_results(base, token, project, agent_id)
        if seen.get(code, 0) > 0:
            return seen
        time.sleep(1)
    return seen


def probe_entry(url: str, timeout: int = 5) -> tuple[int, str, str]:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method="GET"), timeout=timeout) as resp:
            return resp.status, resp.read(200).decode(errors="replace"), ""
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read(200).decode(errors="replace"), str(exc)
    except Exception as exc:
        return 0, "", str(exc)


def wait_entry_ok(url: str, timeout: int = 45) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        status, body, _ = probe_entry(url, timeout=4)
        if status == 200 and "relay-echo-ok" in body:
            return True
        time.sleep(1)
    return False


def probe_until_code(entry_url: str, base: str, token: str, project: int, agent_id: int,
                     code: str, timeout: int = 45) -> tuple[bool, int, str, dict[str, float], str]:
    """反复探测入口直到遥测出现预期错误码；一旦出现 200 立即失败（禁止降级明文）。"""
    deadline = time.time() + timeout
    last_status, last_err = 0, ""
    seen: dict[str, float] = {}
    while time.time() < deadline:
        status, body, err = probe_entry(entry_url)
        last_status, last_err = status, err
        if status == 200 and "relay-echo-ok" in body:
            return False, status, err, open_results(base, token, project, agent_id), "unexpected plaintext success"
        seen = open_results(base, token, project, agent_id)
        if seen.get(code, 0) > 0:
            return True, status, err, seen, ""
        time.sleep(1)
    return False, last_status, last_err, seen, f"timeout waiting result={code}"


def cmd_flow_check(args: argparse.Namespace) -> int:
    base_url = args.url.rstrip("/")
    parsed = urllib.parse.urlparse(base_url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    result: dict[str, Any] = {
        "ok": False,
        "bandwidth_mbps": args.bandwidth_mbps,
        "idle_ms": args.idle_ms,
        "bandwidth": {},
        "idle": {},
        "active": {},
    }

    def download(path: str) -> dict[str, Any]:
        start = time.monotonic()
        req = urllib.request.Request(base_url + path, headers={"Connection": "close"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            body = resp.read()
            return {"status": resp.status, "bytes": len(body),
                    "elapsed_ms": round((time.monotonic() - start) * 1000.0, 2)}

    # 1) 大流限速 + 小流穿插：4Mbps 下 200KB 预期约 350ms；1KB 小流应快速完成。
    big: dict[str, Any] = {}
    big_err: list[str] = []

    def run_big() -> None:
        try:
            big.update(download("/bytes/204800"))
        except Exception as exc:
            big_err.append(str(exc))

    th = threading.Thread(target=run_big, daemon=True)
    th.start()
    time.sleep(0.08)
    small = download("/bytes/1024")
    th.join(timeout=20)
    rate_limit = args.bandwidth_mbps * 1e6 / 8.0
    big_elapsed_ms = float(big.get("elapsed_ms") or 0)
    big_rate = (big.get("bytes") or 0) / (big_elapsed_ms / 1000.0) if big_elapsed_ms > 0 else 0
    bandwidth_ok = (
        not big_err
        and big.get("status") == 200 and big.get("bytes") == 204800
        and small.get("status") == 200 and small.get("bytes") == 1024
        and big_elapsed_ms >= 150
        and big_rate <= rate_limit * 1.8
        and small["elapsed_ms"] <= 400
    )
    result["bandwidth"] = {
        "ok": bandwidth_ok,
        "big": big, "big_error": big_err, "big_rate_bps": round(big_rate, 2),
        "small": small, "limit_bps": rate_limit,
        "big_elapsed_ms": big_elapsed_ms, "small_elapsed_ms": small["elapsed_ms"],
    }

    # 2) 静默 stream 在 idle_ms 后被关闭（客户端收到 EOF/错误）。
    idle_elapsed_ms = 0.0
    idle_closed = False
    idle_err = ""
    try:
        sock = socket.create_connection((host, port), timeout=5)
        sock.settimeout(max(1.0, args.idle_ms / 1000.0 + 2.0))
        start = time.monotonic()
        try:
            while True:
                data = sock.recv(1024)
                if not data:
                    idle_closed = True
                    break
        except OSError as exc:
            idle_closed = True
            idle_err = str(exc)
        finally:
            idle_elapsed_ms = (time.monotonic() - start) * 1000.0
            sock.close()
    except Exception as exc:
        idle_err = str(exc)
    idle_ok = (idle_closed
               and idle_elapsed_ms >= args.idle_ms * 0.5
               and idle_elapsed_ms <= args.idle_ms + 2500)
    result["idle"] = {"ok": idle_ok, "closed": idle_closed, "error": idle_err,
                      "elapsed_ms": round(idle_elapsed_ms, 2)}

    # 3) 活跃 stream：跨多个 idle 周期的慢速分片请求（每片间隔 < idle_ms）不应被误杀。
    active_status = 0
    active_body_len = 0
    active_elapsed_ms = 0.0
    active_err = ""
    try:
        sock = socket.create_connection((host, port), timeout=5)
        sock.settimeout(6)
        lines = [b"GET /bytes/16 HTTP/1.1\r\n", b"Host: relay-echo\r\n", b"User-Agent: flow-check\r\n",
                 b"Accept: */*\r\n", b"Connection: close\r\n", b"\r\n"]
        step = max(0.02, args.idle_ms / 1000.0 / 4.0)
        start = time.monotonic()
        for line in lines:
            sock.sendall(line)
            time.sleep(step)
        raw = b""
        while True:
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                break
            if not chunk:
                break
            raw += chunk
        active_elapsed_ms = (time.monotonic() - start) * 1000.0
        if raw.startswith(b"HTTP/1.") and b" 200 " in raw.split(b"\r\n", 1)[0]:
            active_status = 200
        active_body_len = len(raw)
        sock.close()
    except Exception as exc:
        active_err = str(exc)
    active_ok = (active_status == 200 and active_err == ""
                 and active_elapsed_ms >= args.idle_ms
                 and active_body_len >= 16)
    result["active"] = {"ok": active_ok, "status": active_status,
                        "response_bytes": active_body_len, "error": active_err,
                        "elapsed_ms": round(active_elapsed_ms, 2)}

    result["ok"] = bandwidth_ok and idle_ok and active_ok
    write_json(args.out, result)
    print(json.dumps(result, ensure_ascii=False))
    if not result["ok"]:
        raise RuntimeError("flow-check assertions failed (see output json)")
    return 0


def cmd_flow_metrics_wait(args: argparse.Namespace) -> int:
    deadline = time.time() + args.timeout
    snapshot: dict[str, Any] = {}
    while time.time() < deadline:
        throttle = metric_max_value(metric_rows(args.base, args.token, args.project,
                                                 args.agent_a, "relay.throttle_events_total"))
        idle = metric_max_value(metric_rows(args.base, args.token, args.project,
                                             args.agent_a, "relay.idle_timeouts_total"))
        snapshot = {"throttle_events_total": throttle, "idle_timeouts_total": idle,
                    "timeout": args.timeout}
        if throttle >= 1 and idle >= 1:
            write_json(args.out, snapshot)
            print(json.dumps(snapshot, ensure_ascii=False))
            return 0
        time.sleep(1)
    write_json(args.out, snapshot)
    raise RuntimeError(f"flow-metrics-wait timeout: {snapshot}")


def cmd_e2e_negative(args: argparse.Namespace) -> int:
    setup = json.load(open(args.setup, encoding="utf-8"))
    nodes = json.load(open(args.nodes, encoding="utf-8"))["nodes"]
    base, token, project = setup["base"], setup["token"], setup["project_id"]
    entry_url = args.entry_url.rstrip("/") + "/"
    out: dict[str, Any] = {"scenarios": {}}
    all_ok = True

    # 场景 1：一端开一端关（A ingress.e2e=true，D expose.e2e=false）→ 明确 denied，不回落明文。
    d = get_node(base, token, int(nodes["d"]["id"]))

    def disable_d_expose_e2e(payload: dict[str, Any]) -> None:
        for item in payload["expose"]:
            if item.get("name") == "http":
                item["e2e"] = False

    update_node(base, token, d, disable_d_expose_e2e)
    apply_and_wait(base, token, int(nodes["d"]["id"]), args.timeout)
    mismatch_ok, status, err, codes, reason = probe_until_code(
        entry_url, base, token, project, int(nodes["a"]["agent_id"]), "denied", args.timeout)
    out["scenarios"]["mismatch"] = {
        "ok": mismatch_ok, "http_status": status, "error": err,
        "open_result_seen": codes, "expect_code": "denied", "reason": reason,
    }
    all_ok = all_ok and mismatch_ok

    # 恢复 D expose.e2e=true。
    d = get_node(base, token, int(nodes["d"]["id"]))

    def enable_d_expose_e2e(payload: dict[str, Any]) -> None:
        for item in payload["expose"]:
            if item.get("name") == "http":
                item["e2e"] = True

    update_node(base, token, d, enable_d_expose_e2e)
    apply_and_wait(base, token, int(nodes["d"]["id"]), args.timeout)
    restored_after_mismatch = wait_entry_ok(entry_url, args.timeout)

    # 场景 2：错误 CA（A 内层 CA 换成不受 D 证书信任的 bad-ca）→ e2e_failed，不降级明文。
    a = get_node(base, token, int(nodes["a"]["id"]))
    original_ca = (a.get("e2e") or {}).get("tls", {}).get("ca_file", "")

    def use_bad_ca(payload: dict[str, Any]) -> None:
        payload["e2e"]["tls"]["ca_file"] = "/etc/relay-tls/bad-ca.crt"

    update_node(base, token, a, use_bad_ca)
    apply_and_wait(base, token, int(nodes["a"]["id"]), args.timeout)
    wrong_ca_ok, status, err, codes, reason = probe_until_code(
        entry_url, base, token, project, int(nodes["a"]["agent_id"]), "e2e_failed", args.timeout)
    out["scenarios"]["wrong_ca"] = {
        "ok": wrong_ca_ok, "http_status": status, "error": err,
        "open_result_seen": codes, "expect_code": "e2e_failed", "reason": reason,
    }
    all_ok = all_ok and wrong_ca_ok

    # 恢复 A 原始 CA。
    a = get_node(base, token, int(nodes["a"]["id"]))

    def restore_ca(payload: dict[str, Any]) -> None:
        payload["e2e"]["tls"]["ca_file"] = original_ca

    update_node(base, token, a, restore_ca)
    apply_and_wait(base, token, int(nodes["a"]["id"]), args.timeout)
    restored_after_wrong_ca = wait_entry_ok(entry_url, args.timeout)
    out["restored"] = {
        "after_mismatch": restored_after_mismatch,
        "after_wrong_ca": restored_after_wrong_ca,
    }
    all_ok = all_ok and restored_after_mismatch and restored_after_wrong_ca
    out["ok"] = all_ok
    write_json(args.out, out)
    print(json.dumps(out, ensure_ascii=False))
    if not all_ok:
        raise RuntimeError("e2e negative scenarios failed (see output json)")
    return 0


def cmd_tcp_proxy(args: argparse.Namespace) -> int:
    listen_host, listen_port = args.listen.rsplit(":", 1)
    target_host, target_port = args.target.rsplit(":", 1)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((listen_host, int(listen_port)))
    srv.listen(64)
    print(f"tcp-proxy listening {args.listen} -> {args.target}", flush=True)

    def pump(src: socket.socket, dst: socket.socket) -> None:
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        finally:
            for sock in (src, dst):
                try:
                    sock.close()
                except OSError:
                    pass

    while True:
        client, _ = srv.accept()
        try:
            upstream = socket.create_connection((target_host, int(target_port)), timeout=2)
        except OSError:
            client.close()
            continue
        client.settimeout(None)
        upstream.settimeout(None)
        threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
        threading.Thread(target=pump, args=(upstream, client), daemon=True).start()


def cmd_probe_fast(args: argparse.Namespace) -> int:
    start = time.monotonic()
    deadline = start + args.timeout_ms / 1000.0
    last_status = 0
    last_err = ""
    while time.monotonic() < deadline:
        remaining = max(0.05, min(0.5, deadline - time.monotonic()))
        try:
            with urllib.request.urlopen(urllib.request.Request(args.url, method="GET"), timeout=remaining) as resp:
                body = resp.read(300).decode(errors="replace")
                last_status = resp.status
                if resp.status == 200 and args.want in body:
                    elapsed = (time.monotonic() - start) * 1000.0
                    payload = {"ok": True, "elapsed_ms": round(elapsed, 2), "http_status": resp.status}
                    write_json(args.out, payload)
                    print(f"probe-fast ok in {elapsed:.1f}ms (http=200)")
                    return 0
        except urllib.error.HTTPError as exc:
            last_status = exc.code
            last_err = str(exc)
        except Exception as exc:
            last_status = 0
            last_err = str(exc)
        time.sleep(0.01)
    elapsed = (time.monotonic() - start) * 1000.0
    write_json(args.out, {"ok": False, "elapsed_ms": round(elapsed, 2),
                          "http_status": last_status, "error": last_err})
    raise RuntimeError(f"probe-fast {args.url} not ok within {args.timeout_ms}ms "
                       f"(last status={last_status} err={last_err})")


def metric_rows(base: str, token: str, project: int, agent_id: int, metric: str) -> list[dict[str, Any]]:
    to = int(time.time()) + 60
    data = api_data(base, "GET",
                    f"/api/v1/projects/{project}/metrics?agent_id={agent_id}&metric={metric}&from=1&to={to}&limit=5000",
                    token=token, timeout=30)
    return data.get("list") or []


def metric_latest_value(rows: list[dict[str, Any]]) -> float | None:
    if not rows:
        return None
    best_ts = ""
    value = None
    for row in rows:
        ts = str(row.get("ts") or "")
        if value is None or ts >= best_ts:
            best_ts = ts
            value = float(row.get("value") or 0)
    return value


def metric_max_value(rows: list[dict[str, Any]]) -> float:
    return max([float(row.get("value") or 0) for row in rows] or [0.0])


def cmd_metrics_ha_wait(args: argparse.Namespace) -> int:
    deadline = time.time() + args.timeout
    snapshot: dict[str, Any] = {}
    while time.time() < deadline:
        c_pri = metric_latest_value(metric_rows(args.base, args.token, args.project,
                                                 args.agent_c, "relay.active_uplink_priority"))
        c_fail = metric_max_value(metric_rows(args.base, args.token, args.project,
                                               args.agent_c, "relay.failovers_total"))
        b_fail = metric_max_value(metric_rows(args.base, args.token, args.project,
                                               args.agent_b, "relay.failovers_total"))
        snapshot = {
            "c_active_priority": c_pri,
            "c_failovers_total": c_fail,
            "b_failovers_total": b_fail,
            "timeout": args.timeout,
        }
        pri_ok = args.expect_c_priority < 0 or (c_pri is not None and c_pri == float(args.expect_c_priority))
        if pri_ok and c_fail >= args.min_c_failovers and b_fail >= args.min_b_failovers:
            write_json(args.out, snapshot)
            print(json.dumps(snapshot, ensure_ascii=False))
            return 0
        time.sleep(1)
    write_json(args.out, snapshot)
    raise RuntimeError(f"metrics-ha-wait timeout: {snapshot}")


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
            m = re.search(r"result=([a-z0-9_]+)", tags)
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
            m = re.search(r"result=([a-z0-9_]+)", tags)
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
        "issue": "tuxbuddy/deploy#20",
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
        "e2e": {
            "enabled": args.e2e == "1",
            "negative": read_json(args.e2e_negative) if args.e2e_negative else None,
        },
        "ha": {
            "enabled": args.ha == "1",
            "failover": read_json(args.ha_failover) if args.ha_failover else None,
            "metrics": read_json(args.ha_metrics) if args.ha_metrics else None,
        },
        "flow": {
            "enabled": args.flow == "1",
            "check": read_json(args.flow_check) if args.flow_check else None,
            "metrics": read_json(args.flow_metrics) if args.flow_metrics else None,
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
    if args.e2e == "1":
        neg = summary.get("e2e", {}).get("negative") or {}
        lines.append(f"- e2e: enabled=true negative_ok={neg.get('ok', '-')} "
                     f"mismatch={((neg.get('scenarios') or {}).get('mismatch') or {}).get('ok', '-')} "
                     f"wrong_ca={((neg.get('scenarios') or {}).get('wrong_ca') or {}).get('ok', '-')} "
                     f"restored={neg.get('restored', '-')}")
    if args.failover_ran == "1":
        lines.append(f"- failover: http_failed={args.failover_failed == '1'} failure_code={args.failure_code or '-'} "
                     f"recovered={args.failover_recovered == '1'} recovery={args.recovery}s")
        if failover:
            lines.append(f"  - relay.open_total failure codes: {json.dumps((failover or {}).get('failure_codes'), ensure_ascii=False)}")
    if args.ha == "1":
        ha_fail = (summary.get("ha") or {}).get("failover") or {}
        ha_metrics = (summary.get("ha") or {}).get("metrics") or {}
        lines.append(f"- ha: enabled=true failover_ok={ha_fail.get('ok', '-')} "
                     f"failover_ms={ha_fail.get('elapsed_ms', '-')} "
                     f"c_active_priority={ha_metrics.get('c_active_priority', '-')} "
                     f"c_failovers={ha_metrics.get('c_failovers_total', '-')} "
                     f"b_failovers={ha_metrics.get('b_failovers_total', '-')}")
    if args.flow == "1":
        fc = (summary.get("flow") or {}).get("check") or {}
        fm = (summary.get("flow") or {}).get("metrics") or {}
        lines.append(f"- flow: enabled=true check_ok={fc.get('ok', '-')} "
                     f"big_ms={((fc.get('bandwidth') or {}).get('big_elapsed_ms', '-'))} "
                     f"small_ms={((fc.get('bandwidth') or {}).get('small_elapsed_ms', '-'))} "
                     f"idle_close_ms={((fc.get('idle') or {}).get('elapsed_ms', '-'))} "
                     f"throttle_events={fm.get('throttle_events_total', '-')} "
                     f"idle_timeouts={fm.get('idle_timeouts_total', '-')}")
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
    p.add_argument("--e2e", action="store_true", help="启用 A↔D 内层 TLS 加密（ingress/expose e2e=true）")
    p.add_argument("--ha", action="store_true", help="启用 C→B 双上游主备（links priority + ha.enabled）")
    p.add_argument("--ha-proxy-addr", default="", help="主链路代理地址（C 容器视角，如 host.docker.internal:19445）")
    p.add_argument("--flow-bandwidth-mbps", type=float, default=0.0, help="流控演练：入口 A 节点带宽上限 Mbps")
    p.add_argument("--flow-idle-ms", type=int, default=0, help="流控演练：入口 A 单 stream 空闲超时毫秒")
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_create_apply)

    p = sub.add_parser("tcp-proxy")
    p.add_argument("--listen", required=True)
    p.add_argument("--target", required=True)
    p.set_defaults(func=cmd_tcp_proxy)

    p = sub.add_parser("probe-fast")
    p.add_argument("--url", required=True)
    p.add_argument("--want", default="relay-echo-ok")
    p.add_argument("--timeout-ms", type=int, default=1000)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_probe_fast)

    p = sub.add_parser("metrics-ha-wait")
    p.add_argument("--base", required=True)
    p.add_argument("--token", required=True)
    p.add_argument("--project", type=int, required=True)
    p.add_argument("--agent-c", type=int, required=True)
    p.add_argument("--agent-b", type=int, required=True)
    p.add_argument("--expect-c-priority", type=int, default=-1)
    p.add_argument("--min-c-failovers", type=float, default=0)
    p.add_argument("--min-b-failovers", type=float, default=0)
    p.add_argument("--timeout", type=int, default=25)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_metrics_ha_wait)

    p = sub.add_parser("flow-check")
    p.add_argument("--url", required=True)
    p.add_argument("--bandwidth-mbps", type=float, required=True)
    p.add_argument("--idle-ms", type=int, required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_flow_check)

    p = sub.add_parser("flow-metrics-wait")
    p.add_argument("--base", required=True)
    p.add_argument("--token", required=True)
    p.add_argument("--project", type=int, required=True)
    p.add_argument("--agent-a", type=int, required=True)
    p.add_argument("--timeout", type=int, default=25)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_flow_metrics_wait)

    p = sub.add_parser("e2e-negative")
    p.add_argument("--setup", required=True)
    p.add_argument("--nodes", required=True)
    p.add_argument("--entry-url", required=True)
    p.add_argument("--timeout", type=int, default=30)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_e2e_negative)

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
    p.add_argument("--e2e", default="0")
    p.add_argument("--e2e-negative", default="")
    p.add_argument("--ha", default="0")
    p.add_argument("--ha-failover", default="")
    p.add_argument("--ha-metrics", default="")
    p.add_argument("--flow", default="0")
    p.add_argument("--flow-check", default="")
    p.add_argument("--flow-metrics", default="")
    p.set_defaults(func=cmd_summary)

    args = parser.parse_args()
    try:
        return args.func(args)
    except Exception as exc:
        print(f"relay-fullchain-api {args.cmd} failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
