"""One-shot, loopback-only CPU quota test. Never attaches to an existing service or container."""
import contextlib
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
AGENT_REV = "04c5d7417d66405c2c00a3f22e127b0b1fd0c981"  # v0.6.0
LABEL = "org.tuxbuddy.first-diagnosis"
METRIC = "container_cpu_throttled"
SERIES = (METRIC, "container_cpu_usage", "cpu_usage")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def sha(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for data in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(data)
        return digest.hexdigest()


def docker(*args):
    return subprocess.run(["docker", *args], check=True, stdout=subprocess.PIPE,
                          text=True, timeout=90).stdout.strip()


def image_info():
    endpoint = None if os.environ.get("DOCKER_CONTEXT") else os.environ.get("DOCKER_HOST")
    endpoint = endpoint or docker(
        "context", "inspect", "--format", "{{.Endpoints.docker.Host}}")
    require(endpoint.startswith("unix://"), "真实演练只支持本地 Docker Unix 套接字")
    # Pin the verified endpoint even if the default context changes during this run.
    os.environ.pop("DOCKER_CONTEXT", None)
    os.environ["DOCKER_HOST"] = endpoint
    require(docker("info", "--format", "{{.CgroupVersion}}") == "2", "Docker 需要使用 cgroup v2")
    ref = os.environ.get("FIRST_DIAG_LIVE_IMAGE", "alpine:3.25.1")
    require(ref and not ref.startswith("-"), "需要本地 Linux 镜像")
    image = json.loads(docker("image", "inspect", ref))[0]
    require(image["Os"] == "linux" and image["Architecture"] in ("amd64", "arm64"), "镜像架构不受支持")
    require(re.fullmatch("sha256:[a-f0-9]{64}", image["Id"]), "无法锁定镜像")
    return image["Id"], image["Architecture"]


def prepare(root, arch):
    """Build the collector at one specific published commit without modifying its checkout."""
    go = dict(os.environ, GOWORK="off", CGO_ENABLED="0", GOMAXPROCS="2")
    parent = HERE.parents[2]
    binary = os.environ.get("FIRST_DIAG_SERVICE_BIN")
    if binary:
        server = Path(binary).resolve(strict=True)
    else:
        server = root / "server"
        subprocess.run(["go", "build", "-mod=readonly", "-trimpath", "-o", server, "./cmd/server"],
                       cwd=parent / "manage-service", env=go, check=True, timeout=1200)
    repo = Path(os.environ.get("FIRST_DIAG_AGENT_SRC", parent / "manage-agent"))
    rev = subprocess.check_output(["git", "rev-parse", "v0.6.0^{commit}"], cwd=repo, text=True).strip()
    require(rev == AGENT_REV, "请核对 manage-agent v0.6.0 的提交")
    archive = root / "agent.tar"
    subprocess.run(["git", "archive", "--format=tar", "-o", archive, AGENT_REV,
                    "go.mod", "go.sum", "plugins/os-monitor", "plugins/sdk", "plugins/protocol"],
                   cwd=repo, check=True, timeout=90)
    subprocess.run(["tar", "-xf", archive], cwd=root, check=True, timeout=60)
    src = root / "plugins/os-monitor"
    shutil.copyfile(HERE / "testdata/live_cgroup_test.go", src / "collector/container/live_cgroup_test.go")
    probe = root / "probe"
    subprocess.run(["go", "test", "-c", "-mod=readonly", "-trimpath", "-ldflags=-s -w",
                    "-o", probe, "./collector/container"], cwd=src,
                   env=dict(go, GOOS="linux", GOARCH=arch), check=True, timeout=1200)
    probe.chmod(0o755)
    return server, probe


def request(port, path, data=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
    try:
        body = json.dumps(data).encode() if data is not None else None
        hdr = {"Content-Type": "application/json", **(headers or {})}
        conn.request("GET" if body is None else "POST", "/api/v1/" + path, body=body, headers=hdr)
        resp = conn.getresponse()
        require(resp.status == 200, f"{path} 返回 HTTP {resp.status}")
        result = json.loads(resp.read())
        require(result.get("code") == 0, f"{path} 未成功")
        return result["data"]
    finally:
        conn.close()


@contextlib.contextmanager
def service(root, binary):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    password = secrets.token_hex(24) + "#TUx1"
    env = dict(HOME=str(root), PATH="/usr/bin:/bin", SERVER_HOST="127.0.0.1", SERVER_PORT=str(port),
               DB_DRIVER="sqlite", DB_NAME=str(root / "demo.db"), MIGRATION_MODE="auto",
               ADMIN_INITIAL_PASSWORD=password, AGENT_REGISTER_TOKEN=secrets.token_hex(24),
               AUTH_JWT_SECRET=secrets.token_hex(48), GOMAXPROCS="2", ALERT_EVAL_INTERVAL_SEC="10",
               ALERT_AUTODIAG_ENABLED="false", ALERT_AUTO_RESOLVE="true",
               VERIFY_WORKER_INTERVAL_SEC="5", OTEL_EXPORT_ENABLED="false", LOG_LEVEL="warn")
    with (root / "service.log").open("wb") as log:
        child = subprocess.Popen([binary], env=env, cwd=root, stdout=log, stderr=subprocess.STDOUT)
    try:
        deadline = time.monotonic() + 150
        while True:
            require(child.poll() is None and time.monotonic() < deadline, "隔离控制面启动失败")
            try:
                token = request(port, "auth/login", {"username": "admin", "password": password})["token"]
                break
            except (OSError, http.client.HTTPException):
                time.sleep(.5)

        def api(path, data=None, headers=None):
            return request(port, path, data, headers or {"Authorization": "Bearer " + token})

        yield api
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=20)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=10)


def require_owner(info, cid, marker):
    require(re.fullmatch("[a-f0-9]{64}", cid) and info["Id"] == cid and marker
            and info["Config"]["Labels"].get(LABEL) == marker, "容器身份不一致，已停止操作")


@contextlib.contextmanager
def workload(root, probe, image):
    lab = root / "samples"
    lab.mkdir()
    lab.chmod(0o777)  # Writable only inside a private 0700 parent, by the unprivileged container.
    marker = secrets.token_hex(16)
    cid = docker("create", "--pull=never", "--label", LABEL + "=" + marker,
                 "--network=none", "--cap-drop=ALL", "--security-opt=no-new-privileges",
                 "--memory=128m", "--cpus=0.10", "--pids-limit=48", "--user=65534:65534",
                 "--read-only", "--tmpfs=/tmp:rw,size=12m", "--env=GOMAXPROCS=2",
                 "--volume", f"{probe}:/opt/probe:ro", "--volume", f"{lab}:/lab:rw",
                 "--entrypoint", "/opt/probe", image,
                 "-test.run", "^TestDutyLiveQuota$", "-test.timeout", "11m")
    require(re.fullmatch("[a-f0-9]{64}", cid), "Docker 没有返回完整的容器编号")

    def inspect():
        obj = json.loads(docker("container", "inspect", cid))[0]
        require_owner(obj, cid, marker)
        return obj

    def lift():
        require(inspect()["State"]["Running"], "演示容器已经停止")
        docker("update", "--cpus=0.80", cid)

    try:
        inspect()
        (lab / "id").write_text(cid)
        (lab / "id").chmod(0o644)
        docker("start", cid)
        yield cid, lab / "observed.jsonl", lift
    finally:
        inspect()
        docker("rm", "-f", "-v", cid)


def register(api, arch):
    pid = api("projects", {"name": "CPU 配额隔离演练"})["project"]["id"]
    machine = {"mac": "02:66:bb:48:45:0a", "hostname": "quota-exercise", "ip": "192.0.2.5"}
    api(f"projects/{pid}/agents/import", {
        "agents": [dict(machine, server_sub_type="physical", maintainer="first-diagnosis")]})
    token = api("agent-register-tokens", {"description": "quota exercise", "ttl_hours": 1})
    identity = api("agents/register", dict(machine, agent_uuid="trial-" + secrets.token_hex(12),
                   os_name="Linux", os_family="linux", arch=arch, agent_version="collector-test-adapter"),
                   {"X-Register-Token": token["token_value"]})
    aid = identity["agent"]["id"]
    headers = {"X-Agent-Token": identity["agent_token"]}
    rule = api(f"projects/{pid}/alert-rules", dict(name="容器 CPU 节流", source="metric", kind=METRIC,
               comparator="above", threshold=20, duration_sec=60, severity="warning",
               cooldown_sec=600, auto_diagnose=False, enabled=True))["rule"]
    return pid, aid, headers, rule["id"]


def samples(row, cid):
    value = row[METRIC]
    require(all(math.isfinite(row[key]) and row[key] >= 0 for key in SERIES)
            and row["cpu_usage"] <= 100 and value <= 100, "指标值不在有效范围")
    require(abs(row["ts"] - time.time()) < 90, "主机与容器时钟不一致或样本已过期")
    require(type(row["delta_periods"]) is int and type(row["delta_throttled"]) is int and
            row["delta_periods"] > 0 and row["delta_throttled"] >= 0, "无有效配额周期")
    expected = min(100, 100 * row["delta_throttled"] / row["delta_periods"])
    require(abs(value - expected) < .01, "采集器结果与 cgroup 计数器不符")
    return [dict(ts=row["ts"], metric=key, value=row[key],
                 tags={"cpu_id": "all"} if key == "cpu_usage" else {"container_id": cid})
            for key in SERIES]


def begin_verification(api, pid, aid, alert, cid):
    name = f"metric:{METRIC}:container_id={cid}:avg"
    data = dict(agent_id=aid, case_ref="alert:" + str(alert["id"]),
                action="保持同一负载，提高当前容器的 CPU 限额",
                baseline_window_sec=60, verify_after_sec=2, verify_window_sec=60,
                selectors=[dict(source="metric", name=METRIC, agg="avg",
                                target_label="container_id", target_value=cid)],
                thresholds=[dict(selector=name, direction="decrease", min_pct=20)])
    return api(f"projects/{pid}/verification-tasks", data)["task"]["id"]


def check_target(alert, pid, aid, rule_id, cid):
    require(alert["project_id"] == pid and alert["agent_id"] == aid
            and alert["rule_id"] == rule_id and alert["kind"] == METRIC
            and alert["target_label"] == "container_id" and alert["target_value"] == cid
            and alert.get("incident_id"), "演练对象或归属错误")


def check_signals(series, cid):
    require(len(series) == len(SERIES), "需要三条证据曲线")
    for item, key in zip(series, SERIES):
        label, value = ("cpu_id", "all") if key == "cpu_usage" else ("container_id", cid)
        require(item["status"] == "ok" and item["metric"] == key and item["label"] == label
                and item["target"] == value and any(item["points"]), "证据曲线的对象、指标或样本缺失")


def check_result(rows, detail, task):
    require(sum(row[METRIC] > 20 and row["quota"] == "10000 100000" for row in rows) >= 3,
            "没有观测到足够的真实节流样本")
    require(sum(row[METRIC] < 10 and row["quota"] == "80000 100000" for row in rows) >= 3,
            "调整后没有足够的低节流样本")
    require(detail["state"] == "resolved" and detail.get("resolution_reason") == "observed",
            "没有观测到自动恢复")
    require(task["status"] == "succeeded" and task.get("evidence_id")
            and len(task["evidence"]["metrics"]) == 1, "复测没有改善或未保留证据")
    metric = task["evidence"]["metrics"][0]
    target = detail["target_value"]
    require(metric["target_label"] == "container_id" and metric["target_value"] == target
            and metric["selector"] == f"metric:{METRIC}:container_id={target}:avg"
            and metric["verdict"] == "pass" and metric["direction"] == "decrease",
            "复测的容器、指标或方向不符")
    before, after = metric["before"], metric["after"]
    require(before["count"] >= 3 and after["count"] >= 3 and before["avg"] > 0
            and before["last_unix"] < after["first_unix"], "复测样本不足或时间窗重叠")
    delta = 100 * (before["avg"] - after["avg"]) / before["avg"]
    require(delta >= 20 and abs(metric["delta_pct"] - delta) < .001, "复测比例和两窗均值不符")
    return metric["delta_pct"]


def exercise(api, root, probe, image, arch):
    pid, aid, headers, rule_id = register(api, arch)
    rows = []
    report = dict(project_id=pid, agent_id=aid, rule_id=rule_id, samples=rows)
    alerts = f"projects/{pid}/alerts?page_size=100"
    agent = f"agents/{aid}/"
    alert = task_id = None
    lifted = False
    start = time.monotonic()
    last_beat = 0

    def elapsed():
        return round(time.monotonic() - start, 2)

    with workload(root, probe, image) as (cid, path, lift):
        while elapsed() < 540:
            if time.monotonic() - last_beat >= 15:
                api(agent + "heartbeat", dict(agent_id=str(aid), agent_version="collector-test-adapter"), headers)
                last_beat = time.monotonic()
            # Ignore the last partial line while the probe is still writing.
            lines = path.read_text().split("\n")[:-1] if path.exists() else []
            if len(lines) <= len(rows):
                if (not rows and elapsed() > 45) or (rows and time.time() - rows[-1]["ts"] > 45):
                    raise RuntimeError("探针超过 45 秒无新数据，请核对 Docker 文件共享和 cgroup v2")
                time.sleep(.5)
                continue
            batch = []
            for line in lines[len(rows):]:
                row = json.loads(line)
                require(not rows or row["ts"] > rows[-1]["ts"], "重复或倒序的采样时间")
                require(row["quota"] == "10000 100000" or
                        (lifted and row["quota"] == "80000 100000"), "CPU 限额与预期不符")
                batch.extend(samples(row, cid))
                rows.append(row)
            api(agent + "metrics", dict(samples=batch), headers)
            if not alert:
                found = api(alerts)["list"]
                if not found:
                    continue
                require(len(found) == 1, "出现额外告警")
                alert = found[0]
                check_target(alert, pid, aid, rule_id, cid)
                report.update(alert_id=alert["id"], incident_id=alert["incident_id"], container_id=cid)
                alert_url = f"alerts/{alert['id']}"
                incident = f"projects/{pid}/incidents/{alert['incident_id']}"
                api(incident + "/actions", dict(action="claim", version=1))
                print("已认领当前容器的节流告警", alert["id"], flush=True)
            if not task_id:
                if "first_evidence_sec" not in report:
                    series = api(alert_url + "/investigation")["series"]
                    check_signals(series, cid)
                    report.update(graphs=list(SERIES), first_evidence_sec=elapsed())
                if len(rows) < 11:
                    continue
                task_id = begin_verification(api, pid, aid, alert, cid)
                report.update(task_id=task_id, case_ref="alert:" + str(alert["id"]))
            task = api(f"verification-tasks/{task_id}")["task"]
            if not lifted and task["status"] == "running":
                lift()
                lifted = True
                report["lift_sec"] = elapsed()
                print("基线已采集，同一容器 CPU 限额由 0.10 调至 0.80 核", flush=True)
            if task["status"] in ("pending", "running", "queued", "waiting"):
                continue
            require(lifted and task["status"] == "succeeded", "复测结论为 " + task["status"])
            detail = api(alert_url)["alert"]
            if detail["state"] != "resolved":
                continue
            check_target(detail, pid, aid, rule_id, cid)
            delta = check_result(rows, detail, task)
            history = api(alert_url + "/verifications")
            require(history["total"] == 1 and history["list"][0]["id"] == task_id
                    and history["list"][0]["case_ref"] == report["case_ref"]
                    and history["list"][0]["evidence_id"] == task["evidence_id"], "复访未找到同一任务和证据")
            require(len(api(alerts)["list"]) == 1, "告警重复")
            current = api(incident)["incident"]
            api(incident + "/actions", dict(action="close", version=current["version"],
                                            note="已核对同一容器的连续恢复样本和限额调整前后复测"))
            require(api(incident)["incident"]["status"] == "closed", "未保存事件关闭状态")
            report.update(result="PASS", verdict=task["status"], delta_pct=delta,
                          evidence_id=task["evidence_id"], recovery=detail["resolution_reason"],
                          comparison=task["evidence"]["metrics"][0], history_count=history["total"],
                          incident="closed", duration_sec=elapsed())
            return report
    raise RuntimeError("540 秒内未取得完整的告警、复测与恢复证据")


def main(output):
    os.umask(0o077)
    output.mkdir(parents=True, exist_ok=False)
    started = time.monotonic()
    image, arch = image_info()
    with tempfile.TemporaryDirectory(prefix="tuxbuddy-first-live-") as scratch:
        root = Path(scratch)
        binary, probe = prepare(root, arch)
        with service(root, binary) as api:
            report = exercise(api, root, probe, image, arch)
        report.update(collector_commit=AGENT_REV, linux_image=image, arch=arch, probe_sha256=sha(probe),
                      server_sha256=sha(binary), total_sec=round(time.monotonic() - started, 2),
                      scope="Docker cgroup v2 + os-monitor collector test adapter + HTTP feeder + local SQLite, AI off")
    report_path = output / "first-diagnosis-live.json"
    report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print("PASS 真实节流、按容器复测、恢复与交班记录已核对", report_path)


if __name__ == "__main__":
    def stop(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)
    try:
        require(len(sys.argv) == 2, "请使用 first-diagnosis.sh verify --live")
        main(Path(sys.argv[1]))
    except KeyboardInterrupt:
        sys.exit("已中止演练")
    except (RuntimeError, OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, http.client.HTTPException) as exc:
        sys.exit(f"真实演练未通过，未切换到回放。{exc}")
