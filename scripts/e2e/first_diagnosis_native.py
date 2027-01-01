"""Local Apple Silicon panel, supervised by the foreground 'serve' process."""
import json
import os
import socket
import subprocess
import time

from first_diagnosis_assets import ROOT, check, unpack


def ports():
    with socket.socket() as web, socket.socket() as api:
        web.bind(("127.0.0.1", 0))
        api.bind(("127.0.0.1", 0))
        return web.getsockname()[1], api.getsockname()[1]


def stop(proc):
    # Only the parent has the Popen object. Never signal a PID read from disk.
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def nginx_config(web_port, api_port):
    site = (ROOT / "nginx/manage-panel.conf.tmpl").read_text()
    site = site.replace("listen [::]:__LISTEN_PORT__ default_server;", "")
    site = site.replace("listen __LISTEN_PORT__", f"listen 127.0.0.1:{web_port}")
    site = site.replace("__CONSOLE_ROOT__", "html").replace("__SERVICE_ADDR__", f"127.0.0.1:{api_port}")
    site = site.replace("access_log /var/log/nginx/access.log manage_panel;", "access_log off;")
    site = site.replace("server_name _;", "server_name _;\n    location = /readyz { proxy_pass http://manage_service; }")
    listeners = [line.strip() for line in site.splitlines() if line.strip().startswith("listen ")]
    check(listeners == [f"listen 127.0.0.1:{web_port} default_server;"], "仅允许本机 nginx 端口")
    return """
daemon off;
master_process off;
error_log stderr warn;
pid nginx.pid;
events { worker_connections 256; }
http {
    client_body_temp_path client;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    types {
        text/html html; text/css css; application/javascript js mjs;
        image/svg+xml svg; image/png png; image/jpeg jpg jpeg; application/json json;
        font/woff2 woff2; font/woff woff; image/x-icon ico; application/wasm wasm;
    }
""" + site + "\n}\n"


def start(stack, run, assets, env):
    unpack(assets, run / "html")
    web, api = ports()
    conf = run / "host.conf"
    conf.write_text(nginx_config(web, api))
    base = {"HOME": str(run), "PATH": os.environ["PATH"], "TMPDIR": str(run), "NO_PROXY": "*"}
    env.update(SERVER_HOST="127.0.0.1", SERVER_PORT=str(api), CONFIG_PATH=str(ROOT / "configs/manage-service.yaml"),
               DB_NAME=str(run / "panel.db"), ARTIFACT_ROOT=str(run / "artifacts"),
               REPOSITORY_PUBLISH_ROOT=str(run / "publish"), AI_ATTACHMENT_DIR=str(run / "attachments"))
    programs = (([assets / "manage-service"], dict(base, **env)), (["nginx", "-p", str(run) + "/",
                                                                   "-e", "stderr", "-c", conf], base))
    log = stack.enter_context((run / "native.log").open("ab"))
    for command, scope in programs:
        child = subprocess.Popen(command, cwd=run, env=scope, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        stack.callback(stop, child)
        (run / (str(child.pid) + ".child")).write_text(json.dumps([str(arg) for arg in command]))
    return f"http://127.0.0.1:{web}"


def active(run):
    for marker in run.glob("*.child"):
        pid = int(marker.stem)
        raw = subprocess.run(["ps", "-ww", "-p", str(pid), "-o", "command="], capture_output=True, text=True)
        if raw.returncode == 0 and " ".join(json.loads(marker.read_text())) in raw.stdout:
            yield pid


def wait_for_exit(run):
    # A separate 'down' command asks the supervisor to stop via a file.
    (run / "end-session").touch()
    for _ in range(25):
        if not any(active(run)):
            return
        time.sleep(1)
    raise RuntimeError("请先在启动试用的窗口中按 Ctrl+C，结束后重试 down")
