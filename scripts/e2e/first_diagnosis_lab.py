#!/usr/bin/env python3
"""A09 single-machine panel. Each run owns its servers, users, storage and feeder."""
import argparse
from contextlib import ExitStack
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import time
from urllib import request

from first_diagnosis_binding import alert_id, task_id, valid_id
import first_diagnosis_native as native
from first_diagnosis_assets import ALPINE, NGINX, ROOT, check, docker, local_engine, prepare, unpack

LABEL = "org.tuxbuddy.first-diagnosis"
TOOLS = ("first-diagnosis.sh", "first-diagnosis-feeder.py", "first_diagnosis_binding.py")


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise RuntimeError("本机试用不接受重定向")


HTTP = request.build_opener(request.ProxyHandler({}), NoRedirect())


def read(path):
    return json.loads(path.read_text())


def write(path, obj):
    tmp = path.with_suffix(".new")
    tmp.write_text(json.dumps(obj))
    tmp.replace(path)


def password():
    return "Tb!7" + secrets.token_hex(12)


def owned(tag, kind, suffix):
    name = tag + suffix
    # Require both the random run name and the exact label, even during cleanup.
    fmt = '{{ index .Config.Labels "' + LABEL + '" }}'
    if kind == "network":
        fmt = '{{ index .Labels "' + LABEL + '" }}'
    result = docker(kind, "inspect", "--format", fmt, name, required=False)
    if not result:
        check(name not in docker(kind, "ls", *(["-a"] if kind == "container" else []),
                                 "--format", "{{.Names}}" if kind == "container" else "{{.Name}}").splitlines(),
              "无法核对同名资源的归属")
        return False
    check(result == tag, "资源标签不匹配，已停止操作")
    return True


def endpoint(tag, suffix, port):
    check(owned(tag, "container", suffix), "试用容器已停止，请先 down 再 up")
    address = docker("port", tag + suffix, str(port) + "/tcp")
    check(re.fullmatch(r"127\.0\.0\.1:[1-9][0-9]{0,4}", address), "仅允许本机回环端口")
    return "http://" + address


def api(origin, path, data=None, token=None):
    check(re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}", origin), "仅允许本机面板 API")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    body = json.dumps(data).encode() if data is not None else None
    with HTTP.open(request.Request(origin + "/api/v1" + path, body, headers), timeout=20) as resp:
        return json.load(resp)["data"]


def login(origin, username, secret):
    return api(origin, "/auth/login", {"username": username, "password": secret})["token"]


def service_env(secret):
    return {
        "CONFIG_PATH": "/etc/manage/config.yaml", "SERVER_HOST": "0.0.0.0", "SERVER_PORT": "18080",
        "SERVER_MODE": "release", "MIGRATION_MODE": "auto", "DB_DRIVER": "sqlite", "DB_NAME": "/data/panel.db",
        "ARTIFACT_ROOT": "/data/artifacts", "REPOSITORY_PUBLISH_ROOT": "/data/publish",
        "AI_ATTACHMENT_DIR": "/data/attachments", "AI_SERVICE_BASE_URL": "", "ALERT_AUTODIAG_ENABLED": "false",
        "ALERT_AUTO_RESOLVE": "true", "ALERT_EVAL_INTERVAL_SEC": "15", "AUTH_COOKIE_ENABLED": "true",
        "AUTH_COOKIE_SECURE": "auto", "AUTH_JWT_SECRET": secrets.token_hex(48),
        "AGENT_REGISTER_TOKEN": secrets.token_hex(32), "ADMIN_INITIAL_PASSWORD": secret,
    }


def containers(run, tag, assets, secret):
    unpack(assets, run / "html")
    docker("network", "create", "--internal", "--label", LABEL + "=" + tag, tag)
    # Internal bridges do not publish ports. Only nginx joins the second
    # bridge, with a single ephemeral listener bound to loopback.
    docker("network", "create", "--label", LABEL + "=" + tag, tag + "-edge")
    env = service_env(secret)
    (run / "service.env").write_text("".join(f"{k}={v}\n" for k, v in env.items()))
    common = ["run", "-d", "--pull=never", "--label", LABEL + "=" + tag,
              "--security-opt=no-new-privileges", "--read-only", "--tmpfs=/tmp", "--cpus=2"]
    docker(*common, "--network", tag, "--name", tag + "-api", "--network-alias", "panel-api", "--cap-drop=ALL",
           "--memory=640m", "--tmpfs=/data:size=384m",
           "--env-file", run / "service.env", "-v", f"{assets}/manage-service:/opt/server:ro",
           "-v", f"{ROOT}/configs/manage-service.yaml:/etc/manage/config.yaml:ro", "--entrypoint=/opt/server", ALPINE)
    main = (ROOT / "nginx/manage-panel-container.conf").read_text().replace("worker_processes auto;", "worker_processes 1;")
    site = (ROOT / "nginx/manage-panel.conf.tmpl").read_text().replace("__LISTEN_PORT__", "80")
    site = site.replace("__CONSOLE_ROOT__", "/usr/share/nginx/html").replace("__SERVICE_ADDR__", "panel-api:18080")
    site = site.replace("server_name _;", "server_name _;\n    location = /health { proxy_pass http://manage_service; }")
    (run / "nginx.conf").write_text(main)
    (run / "site.conf").write_text(site)
    docker(*common, "--network", tag + "-edge", "--network", tag, "--name", tag + "-web", "--memory=128m", "--tmpfs=/run", "--tmpfs=/var/cache/nginx",
           "-p", "127.0.0.1::80", "-v", f"{run}/html:/usr/share/nginx/html:ro",
           "-v", f"{run}/nginx.conf:/etc/nginx/nginx.conf:ro",
           "-v", f"{run}/site.conf:/etc/nginx/conf.d/manage-panel-server.conf:ro",
           "--entrypoint=nginx", NGINX, "-g", "daemon off;")
    return endpoint(tag, "-web", 80)


def ready(web):
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        try:
            with HTTP.open(web + "/health", timeout=2), HTTP.open(web + "/manage/", timeout=2):
                return
        except OSError:
            time.sleep(1)
    raise RuntimeError("面板未就绪，请检查本机端口和资源")


def replay(run, action, server, token):
    check(re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}", server), "仅允许本机回放")
    # curl in first-diagnosis.sh reads only this run's private configuration.
    (run / ".curlrc").write_text("connect-timeout = 5\nmax-time = 25\n")
    tools = run / "scripts/e2e"
    if not tools.exists():
        tools.mkdir(parents=True)
        for name in TOOLS:
            shutil.copyfile(ROOT / "scripts/e2e" / name, tools / name)
    env = {"HOME": str(run), "PATH": os.environ["PATH"], "LANG": "en_US.UTF-8",
           "NO_PROXY": "*", "FIRST_DIAG_LOCAL_LAB": "1",
           "FIRST_DIAG_SERVER": server, "FIRST_DIAG_ADMIN_TOKEN": token,
           "FIRST_DIAG_STATE_DIR": str(run / "state")}
    with (run / (action + ".log")).open("a") as out:
        result = subprocess.run(["bash", tools / "first-diagnosis.sh", action], env=env,
                                cwd=run, stdout=out, stderr=subprocess.STDOUT)
    check(result.returncode == 0, f"{action} 未完成。本机私有日志位于 {run / (action + '.log')}，请勿上传")


def up(run, assets, stack=None):
    check(not run.exists(), "已有试用环境。用 status 查看，换人前先 down")
    start = time.monotonic()
    tag = "tb-a09-" + secrets.token_hex(8)
    secret = password()
    run.mkdir()
    meta = {"tag": tag, "admin": secret, "native": stack is not None}
    write(run / "run.json", meta)
    if stack is None:
        web = containers(run, tag, assets, secret)
    else:
        web = native.start(stack, run, assets, service_env(secret))
    ready(web)
    if meta["native"]:
        check(len(list(native.active(run))) == 2, "本机面板进程未就绪")
        stack.callback(stop_replay, run)
    server = web
    token = login(server, "admin", secret)
    print("隔离面板已启动，等待四组回放告警。", flush=True)
    replay(run, "up", server, token)
    state = read(run / "state/state.json")
    project = state["project_id"]
    pwd = password()
    user = api(server, "/users", {"username": "trial", "password": pwd, "display_name": "Trial",
                                  "is_super_admin": False}, token)["user"]
    api(server, f"/projects/{project}/members", {"user_id": user["id"], "role": "member"}, token)
    member = login(web, "trial", pwd)
    alerts = api(web, f"/projects/{project}/alerts", token=member)["list"]
    targets = {role: alert_id(state, role, alerts) for role in "ABCD"}
    check(len(alerts) == len(set(targets.values())) == 4, "试用成员未看到四条独立示例告警")
    # Freeze the four initial alerts before waiting for the participant. In
    # particular, D can recover and breach the threshold again while they read.
    state["alert_ids"] = targets
    write(run / "state/state.json", state)
    (run / "participant.txt").write_text(f"试用成员  trial\n临时口令  {pwd}\n登录入口  {web}/manage/#/manage/login\n")
    meta.update(server=server, web=web, project=project, targets=targets,
                row=next(i for i, a in enumerate(alerts, 1) if a["id"] == targets["A"]),
                setup_s=round(time.monotonic() - start, 1))
    write(run / "run.json", meta)
    return meta


def existing(run):
    check(not run.is_symlink() and not (run / "run.json").is_symlink()
          and (run / "run.json").is_file(), "缺少独立试用目录，请先 serve")
    meta = read(run / "run.json")
    check(re.fullmatch("tb-a09-[a-f0-9]{16}", meta["tag"]), "试用标识无效")
    return meta


def feeder_alive(run):
    state = run / "state"
    try:
        pid = int((state / "feeder.pid").read_text())
        return f"first-diagnosis-feeder.py --state {state}" in command_line(pid)
    except (FileNotFoundError, ValueError):
        return False


def status(run, meta):
    tag = meta["tag"]
    if meta.get("native"):
        check(len(list(native.active(run))) == 2 and re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}", meta.get("web", ""))
              and meta["web"] == meta["server"], "本机面板已停止，请先 down")
    else:
        local_engine()
        check(owned(tag, "container", "-api") and meta.get("server") == meta.get("web") == endpoint(tag, "-web", 80),
              "试用端口已变化，请 down 后重新 serve")
    check(read(run / "state/state.json")["server"] == meta["server"], "回放服务端不匹配")
    check(feeder_alive(run), "回放已中断，请先 down 再用 serve 重新开始")
    with HTTP.open(meta["web"] + "/health", timeout=5):
        pass
    print(f"面板 {meta['web']}/manage/　仅本机 · 回放 · 无 AI")
    print(f"主持人登录用的临时成员信息保存在 {run / 'participant.txt'}")
    print(f"登录后打开 {meta['web']}/manage/#/manage/alerts?project_id={meta['project']}")
    print(f"启动到就绪 {meta['setup_s']} 秒。")
    if "verify_s" not in meta:
        state = read(run / "state/state.json")
        print(f"请指向初始默认列表的第 {meta['row']} 行，主持人核对节点 #{state['agents']['A']['id']}，不要提示节点。")
    if "verify_s" in meta:
        control = "已关闭 B 组对照" if meta.get("closed") else "尚未人工关闭 B 组对照"
        print(f"脚本复测耗时 {meta['verify_s']} 秒。{control}。")
        show_groups(run)


def show_groups(run):
    state = read(run / "state/state.json")
    print("主持人核对用的节点顺序", " ".join(f"{role}=#{state['agents'][role]['id']}" for role in "ABCD"))


def verify(run, meta):
    if "verify_s" in meta:
        return
    check(read(run / "state/state.json")["alert_ids"] == meta["targets"], "初始样本已改变，请重新开始")
    server = meta["server"]
    token = login(server, "admin", meta["admin"])
    print("开始复测，等待基线、复测窗口和对照结果，通常需数分钟。", flush=True)
    start = time.monotonic()
    replay(run, "verify", server, token)
    state = read(run / "state/state.json")
    check(state["alert_ids"] == meta["targets"], "复测告警与初始样本不匹配")
    control = state.get("verification_task_ids", {}).get("B")
    check(valid_id(control), "缺少 B 组原始复测任务，请重新开始试用")
    meta["control_task_id"] = control
    meta["verify_s"] = round(time.monotonic() - start, 1)
    write(run / "run.json", meta)
    show_groups(run)
    print(f"四组复测已核对，耗时 {meta['verify_s']} 秒。请刷新面板查看结果。")


def close_control(run, meta):
    check("verify_s" in meta, "请先完成 verify")
    if meta.get("closed"):
        return
    state = read(run / "state/state.json")
    alert = state["alert_ids"]["B"]
    pin = meta.get("control_task_id")
    current_id = state.get("verification_task_ids", {}).get("B")
    check(valid_id(alert) and meta["targets"].get("B") == alert and state["project_id"] == meta["project"],
          "对照告警或项目已改变")
    check(valid_id(pin) and valid_id(current_id) and pin == current_id,
          "缺少原复测编号或编号已更改，请重新开始试用")
    server = meta["server"]
    token = login(server, "admin", meta["admin"])
    path = f"/alerts/{alert}"

    def control(closed):
        row = api(server, path, token=token)["alert"]
        check(row["state"] in (("closed",) if closed else ("firing", "closed")) and not row.get("resolved_at")
              and valid_id(row.get("verification_task_id")) and row["verification_task_id"] == pin,
              "对照告警状态或当前复测任务不符合预期")
        try:
            check(alert_id(state, "B", [row]) == alert, "对照告警不匹配")
            task = api(server, f"/verification-tasks/{pin}", token=token)["task"]
            check(task_id(state, "B", {"list": [task], "total": 1}) == pin and task["status"] == "failed",
                  "B 组必须保留原任务的失败结论")
        except SystemExit as exc:
            raise RuntimeError(str(exc)) from exc
        return row

    # This isolated exercise must never close an alert first and only then
    # discover that a different attempt or object was being inspected.
    if control(closed=False)["state"] == "firing":
        api(server, path + "/resolve", {"reason": "A09 manual control"}, token)
    after = control(closed=True)
    meta["closed"] = True
    write(run / "run.json", meta)
    print(f"已核对人工关闭。请复访节点 #{after['agent_id']} 的告警并解释处理结果。")


def stop_replay(run):
    state = run / "state"
    pid_file = state / "feeder.pid"
    if pid_file.exists() and feeder_alive(run):
        (state / "flags/stop").touch()
        for _ in range(60):
            if not feeder_alive(run):
                break
            time.sleep(1)
        else:
            raise RuntimeError("回放正在结束，请稍后重试 down")


def down(run):
    if not run.exists():
        print("当前没有试用环境。")
        return
    meta = existing(run)
    tag = meta["tag"]
    stop_replay(run)
    if meta.get("native"):
        native.wait_for_exit(run)
    else:
        local_engine()
        for suffix in ("-web", "-api"):
            if owned(tag, "container", suffix):
                docker("container", "rm", "-f", "-v", tag + suffix)
        for suffix in ("-edge", ""):
            if owned(tag, "network", suffix):
                docker("network", "rm", tag + suffix)
    shutil.rmtree(run)
    print("本次回放、服务、临时数据库与凭据已清理。浏览器观察记录单独保留。")


def command_line(pid):
    return subprocess.run(["ps", "-ww", "-p", str(pid), "-o", "command="],
                          capture_output=True, text=True).stdout


def main(stack):
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "up", "serve", "status", "verify", "close-control", "down"))
    parser.add_argument("--home", type=Path, default=Path.home() / ".local/share/tuxbuddy/a09")
    parser.add_argument("--native", action="store_true", help="Apple 芯片 Mac 上以普通用户前台运行本机 nginx 和服务端")
    args = parser.parse_args()
    check(not (args.native and args.action == "up"), "本机模式请使用 serve --native 并保持窗口打开")
    home = args.home.expanduser().resolve()
    home.mkdir(mode=0o700, parents=True, exist_ok=True)
    check(home.stat().st_uid == os.getuid() and home.stat().st_mode & 0o077 == 0,
          "试用目录应为当前用户所有，权限 0700")
    run = home / "session"
    with (home / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "down":
            down(run)
            return
        if args.action in ("prepare", "up", "serve"):
            assets = prepare(home, args.native)
            print(f"安装准备耗时 {read(assets / 'build.json')['install_s']} 秒（每套只计一次）。")
            if args.action == "prepare":
                return
            up(run, assets, stack if args.native else None)
        meta = existing(run)
        status(run, meta)
        if args.action == "verify":
            verify(run, meta)
        elif args.action == "close-control":
            close_control(run, meta)
    if args.action == "serve":
        # Keep the launching terminal alive even on hosts that reap children
        # when the parent exits. Verification and cleanup run in another window.
        print("请保持此窗口打开，另开窗口执行 verify、close-control 和 down。", flush=True)
        try:
            while (run / "run.json").exists() and existing(run)["tag"] == meta["tag"]:
                time.sleep(2)
                if (run / "end-session").exists():
                    return
                if meta.get("native") and len(list(native.active(run))) != 2:
                    raise RuntimeError("本机面板进程已退出，请先 down 再重新开始")
                if not feeder_alive(run):
                    if (run / "state/flags/stop").exists() or not run.exists():
                        return
                    raise RuntimeError("回放已中断，请先 down 再重新开始")
        except KeyboardInterrupt:
            print("请执行 down 回收本次资源。")


if __name__ == "__main__":
    try:
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        with ExitStack() as resources:
            main(resources)
    except KeyboardInterrupt:
        sys.exit("已中断操作。请执行 down 清理本次试用。")
    except BlockingIOError:
        sys.exit("另一条试用命令仍在运行。")
    except (OSError, ValueError, RuntimeError, KeyError) as exc:
        sys.exit(f"试用未完成。{exc}。保留现场，可用 down 收回本次资源。")
