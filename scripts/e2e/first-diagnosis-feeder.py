#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""first-diagnosis 演示回放 feeder（deploy#33）。

扮演 4 个演示节点，把标明来源的脱敏回放数据经 agent 接入面 HTTP API 推给
控制面。节点身份（agent_id + X-Agent-Token）由 first-diagnosis.sh up 注册后
写入状态目录；本进程只消费，不注册。

角色与数据形态（cpu.cgroup_throttled_ratio，%）：
  A demo-throttle-a  限流 45 → flags/lifted 出现后 0（改善组）
  B demo-throttle-b  恒 45（对照组：一直限流）
  C demo-throttle-c  恒 45，检测到 C 的验证任务 running（基线已采）后停报
                     （缺测组 → 验证窗无新样本 → inconclusive）
  D demo-throttle-d  限流 45 → 回落 0（D_THROTTLE0_SEC 后持续 D_DIP_SEC）
                     → 回到 45（反例组：告警自行恢复但验证不成立）
三个指标（每 tick 每节点）：
  cpu.cgroup_throttled_ratio  按角色形态
  cpu.host_usage_percent      恒 8（主机整体空闲的反证）
  sched.runqlat_p99_ms        恒 0.8（排除主机 runq 饱和的反证）
所有样本 tags 带 source=first-diagnosis-replay（标明回放来源）。

旗标文件（状态目录下，均为纯文本，存在即生效）：
  flags/stop     退出（down 写）
  flags/lifted   A 切健康回放（lift 写）
  flags/c_stop   C 停报（本进程自写：轮询验证任务发现 C 已采基线）
  feeder-start.json  本进程首次启动时刻（epoch 秒，D 时间线锚点；重启续用）

依赖：python3 标准库（urllib）。退出码 0 = 正常停止，非 0 = 异常。
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

# 内建缺省仅作兜底：正常路径由 first-diagnosis.sh up 把回放参数写入
# state.json 的 replay 块（shell 常量单源下发），feeder 启动时读取。
DEF_TICK_SEC = 10
DEF_HEARTBEAT_EVERY = 3      # 每 3 个 tick 心跳一次（30s）
DEF_VERIFY_POLL_EVERY = 2    # 每 2 个 tick 轮询一次 C 的验证任务（20s）
DEF_D_THROTTLE0_SEC = 150    # D：开局限流时长
DEF_D_DIP_SEC = 240          # D：回落时长
DEF_THROTTLED = 45.0
DEF_HOST_CPU = 8.0
DEF_RUNQLAT_MS = 0.8

CFG = {}


def apply_replay_params(state):
    """把 state['replay']（shell 单源下发）合并进 CFG；缺块用内建缺省。"""
    r = state.get("replay") or {}
    CFG["tick_sec"] = int(r.get("tick_sec", DEF_TICK_SEC))
    CFG["heartbeat_every"] = int(r.get("heartbeat_every", DEF_HEARTBEAT_EVERY))
    CFG["verify_poll_every"] = int(r.get("verify_poll_every", DEF_VERIFY_POLL_EVERY))
    CFG["d_throttle0_sec"] = int(r.get("d_throttle0_sec", DEF_D_THROTTLE0_SEC))
    CFG["d_dip_sec"] = int(r.get("d_dip_sec", DEF_D_DIP_SEC))
    CFG["throttled"] = float(r.get("throttled", DEF_THROTTLED))
    CFG["host_cpu"] = float(r.get("host_cpu", DEF_HOST_CPU))
    CFG["runqlat_ms"] = float(r.get("runqlat_ms", DEF_RUNQLAT_MS))
    CFG["metric_throttle"] = r.get("metric_throttle", "cpu.cgroup_throttled_ratio")
    CFG["metric_host_cpu"] = r.get("metric_host_cpu", "cpu.host_usage_percent")
    CFG["metric_runqlat"] = r.get("metric_runqlat", "sched.runqlat_p99_ms")
    CFG["tags"] = dict(r.get("tags") or
                       {"source": "first-diagnosis-replay", "dataset": "cgroup-cpu-throttling"})


def log(msg):
    sys.stdout.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg))
    sys.stdout.flush()


def http_json(method, url, token, body=None, admin=False):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if token:
        if admin:
            # 控制台面（管理员 Bearer JWT）。
            req.add_header("Authorization", "Bearer " + token)
        else:
            # agent 接入面令牌。
            req.add_header("X-Agent-Token", token)
    with urllib.request.urlopen(req, timeout=15) as resp:
        raw = resp.read().decode()
    return json.loads(raw) if raw else {}


def flag_path(state_dir, name):
    return os.path.join(state_dir, "flags", name)


def flag_set(state_dir, name):
    return os.path.exists(flag_path(state_dir, name))


def feeder_start_epoch(state_dir, server):
    """记录本进程会话的起点与钉死的 server（归属判定由脚本读它，不读会被
    up 覆盖的 state.json——deploy#33 复测实证）。"""
    path = os.path.join(state_dir, "feeder-start.json")
    if os.path.exists(path):
        try:
            with open(path) as f:
                return int(json.load(f)["started_at"])
        except (ValueError, KeyError, OSError):
            pass
    started = int(time.time())
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"started_at": started, "server": server}, f)
    os.replace(tmp, path)
    return started


def load_state(state_dir):
    with open(os.path.join(state_dir, "state.json")) as f:
        return json.load(f)


def c_should_stop(state, state_dir, now):
    """C 的验证任务已采基线（running）→ 停报。只读控制面，幂等。"""
    server = state["server"].rstrip("/")
    url = "%s/api/v1/projects/%s/verification-tasks?page=1&page_size=100" % (
        server, state["project_id"])
    try:
        payload = http_json("GET", url, state["admin_token"], admin=True)
    except (urllib.error.URLError, OSError, ValueError) as exc:
        log("verify-poll error: %s" % exc)
        return False
    c_id = str(state["agents"]["C"]["id"])
    for task in (payload.get("data") or {}).get("list") or []:
        if str(task.get("agent_id")) == c_id and task.get("status") in ("running",):
            log("C verification running (baseline captured) -> stop C feed")
            return True
    return False


def push_samples(server, agent, throttle_value, ts):
    tags = dict(CFG["tags"], node=agent["role"])
    # 回放指标 = 演示三元组（节流/主机CPU/runqlat）+ 真实 agent 的标准主机
    # 指标子集（cpu_usage/load1/mem_usage/disk_usage）：标准集喂给控制台
    # 「整机监控」的概览卡与整机指标视图（缺它们整机监控页恒空态）。
    samples = [
        {"metric": CFG["metric_throttle"], "value": throttle_value, "tags": tags, "ts": ts},
        {"metric": CFG["metric_host_cpu"], "value": CFG["host_cpu"], "tags": tags, "ts": ts},
        {"metric": CFG["metric_runqlat"], "value": CFG["runqlat_ms"], "tags": tags, "ts": ts},
        {"metric": "cpu_usage", "value": CFG["host_cpu"], "tags": tags, "ts": ts},
        {"metric": "load1", "value": 0.8, "tags": tags, "ts": ts},
        {"metric": "mem_usage", "value": 42.0, "tags": tags, "ts": ts},
        {"metric": "disk_usage", "value": 37.0, "tags": tags, "ts": ts},
    ]
    url = "%s/api/v1/agents/%s/metrics" % (server, agent["id"])
    http_json("POST", url, agent["token"], {"samples": samples})


def push_heartbeat(server, agent):
    url = "%s/api/v1/agents/%s/heartbeat" % (server, agent["id"])
    http_json("POST", url, agent["token"],
              {"agent_id": str(agent["id"]), "agent_version": "replay-feeder"})


def pull_and_report_diagnosis(server, agent):
    """领取 A 的诊断任务并回报成功（回放证据；sched_offcpu 不产制品）。

    Pull 返回的 list 即本轮租约（leased）任务，逐条回报；回报体里
    unload_confirmed=true 模拟真实探针收尾。
    """
    url = "%s/api/v1/agents/%s/diagnosis-tasks?limit=5" % (server, agent["id"])
    payload = http_json("GET", url, agent["token"])
    tasks = (payload.get("data") or {}).get("list") or []
    for task in tasks:
        task_id = task.get("task_id") or task.get("id")
        evidence = {
            "source": "first-diagnosis-replay",
            "dataset": "cgroup-cpu-throttling",
            "note": "回放证据（未启用 AI、非现场实测）：容器 cpu.max 配额受限，"
                    "窗口内 nr_throttled 持续增长；主机 runqlat 低，排除主机级饱和",
            "samples": [
                {"kind": "cpu.cgroup_throttled", "value": 412, "window": "15m"},
                {"kind": "sched.runqlat_p99_ms", "value": 0.8, "scope": "host"},
            ],
        }
        report_url = "%s/api/v1/agents/%s/diagnosis-tasks/%s/result" % (
            server, agent["id"], task_id)
        http_json("POST", report_url, agent["token"], {
            "status": "succeeded",
            "message": "回放诊断完成（cgroup-cpu-throttling）：配额节流成立，主机空闲",
            "actual_runtime_ms": 10000,
            "unload_confirmed": True,
            "evidence": evidence,
        })
        log("diagnosis task %s reported succeeded" % task_id)


def main():
    if len(sys.argv) != 3 or sys.argv[1] != "--state":
        sys.stderr.write("usage: first-diagnosis-feeder.py --state STATE_DIR\n")
        return 2
    state_dir = sys.argv[2]
    state = load_state(state_dir)
    apply_replay_params(state)
    server = state["server"].rstrip("/")
    started = feeder_start_epoch(state_dir, server)
    log("feeder start: server=%s project=%s started_at=%d tick=%ss" % (
        server, state["project_id"], started, CFG["tick_sec"]))
    tick = 0
    c_stopped = flag_set(state_dir, "c_stop")
    while True:
        tick += 1
        if flag_set(state_dir, "stop"):
            log("stop flag -> exit")
            return 0
        ts = int(time.time())
        # 每 tick 重读 state：up 重跑可能轮换接入令牌（注册即作废旧令牌），
        # feeder 必须取到新令牌（首跑实证：旧令牌 401 导致数据断流）。
        # server 在启动时钉死：重载发现 server 变化 = 状态目录被另一轮演示
        # 复用/覆盖，立即报错退出，绝不把回放数据喂给别的服务端（可被劫持）。
        try:
            state = load_state(state_dir)
            reloaded = str(state.get("server", "")).rstrip("/")
            if reloaded and reloaded != server:
                log("FATAL: state server changed %s -> %s; state dir was "
                    "overwritten by another run, refusing to feed the wrong "
                    "server, exiting" % (server, reloaded))
                return 3
        except (OSError, ValueError) as exc:
            log("state reload error: %s" % exc)
        # C 停报检测（验证任务 running = 基线已采）
        if not c_stopped and tick % CFG["verify_poll_every"] == 0:
            if c_should_stop(state, state_dir, ts):
                c_stopped = True
                with open(flag_path(state_dir, "c_stop"), "w") as f:
                    f.write(str(ts))
        lifted = flag_set(state_dir, "lifted")
        elapsed = ts - started
        if elapsed < CFG["d_throttle0_sec"]:
            d_value = CFG["throttled"]
            d_phase = "throttled"
        elif elapsed < CFG["d_throttle0_sec"] + CFG["d_dip_sec"]:
            d_value = 0.0
            d_phase = "dip"
        else:
            d_value = CFG["throttled"]
            d_phase = "back"
            # 进入 phase3（回到限流）只写一次旗标：verify 以此为锚创建 D 的
            # 验证任务——否则窗口会落进回落期（基线限流/验证窗回落 →
            # succeeded 假象，2026-12-25 复跑实证）。
            if not flag_set(state_dir, "d_back"):
                with open(flag_path(state_dir, "d_back"), "w") as f:
                    f.write(str(ts))
                log("D entered phase-3 (throttled again) -> d_back flag set")
        plan = {
            "A": 0.0 if lifted else CFG["throttled"],
            "B": CFG["throttled"],
            "C": None if c_stopped else CFG["throttled"],
            "D": d_value,
        }
        for role, value in plan.items():
            agent = dict(state["agents"][role], role=role)
            if value is None:
                continue
            try:
                push_samples(server, agent, value, ts)
            except (urllib.error.URLError, OSError, ValueError) as exc:
                log("push %s error: %s" % (role, exc))
        if tick % CFG["heartbeat_every"] == 0:
            # 心跳覆盖全部演示节点（含已停报的 C）：缺测 = 数据缺失而节点存活，
            # 控制台观感是「在线但无新样本」，与「节点失联」区分开。
            for role in plan:
                agent = dict(state["agents"][role], role=role)
                try:
                    push_heartbeat(server, agent)
                except (urllib.error.URLError, OSError, ValueError) as exc:
                    log("heartbeat %s error: %s" % (role, exc))
        # 诊断任务领取/回报（A 节点，回放档由脚本扮演节点执行）
        if not flag_set(state_dir, "no_diag"):
            try:
                pull_and_report_diagnosis(server, state["agents"]["A"])
            except (urllib.error.URLError, OSError, ValueError) as exc:
                log("diagnosis pull/report error: %s" % exc)
        log("tick=%d A=%g B=%g C=%s D=%g(%s) lifted=%s" % (
            tick, plan["A"], plan["B"],
            "stop" if c_stopped else "%g" % plan["C"],
            plan["D"], d_phase, "yes" if lifted else "no"))
        time.sleep(CFG["tick_sec"])


if __name__ == "__main__":
    sys.exit(main())
