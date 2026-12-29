"""Exercise the actual console image with a small, self-contained build context."""

import gzip
import http.client
import json
import os
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

import yaml

from console_replacement import check_access_lines, test_replacement


ROOT = Path(__file__).resolve().parents[2]
INDEX = b'<script src="/assets/app-abc123.js"></script>'
SCRIPT = b'console.log("manage");\n' * 128


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True).strip()


def get(port, path, encoding="identity", **headers):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", path, headers={"Accept-Encoding": encoding, **headers})
        response = conn.getresponse()
        return response.status, response.headers, response.read()
    finally:
        conn.close()


def verify(port):
    for attempt in range(50):
        try:
            status, headers, body = get(port, "/")
            break
        except ConnectionError:
            if attempt == 49:
                raise
            time.sleep(0.1)
    assert status == 200 and body == INDEX
    assert "no-store" in ", ".join(headers.get_all("Cache-Control", []))

    path = "/assets/app-abc123.js"
    status, headers, body = get(port, path)
    assert status == 200 and body == SCRIPT and not headers.get("Content-Encoding")
    assert "immutable" in headers["Cache-Control"]
    assert get(port, path, **{"If-None-Match": headers["ETag"]})[0] == 304

    status, headers, body = get(port, path, "gzip")
    assert status == 200 and headers["Content-Encoding"] == "gzip"
    assert "accept-encoding" in headers["Vary"].lower()
    # Static gzip has a known length, unlike on-the-fly compression.
    assert int(headers["Content-Length"]) == len(body) < len(SCRIPT)
    assert gzip.decompress(body) == SCRIPT

    status, headers, _ = get(port, "/assets/missing.js", "gzip")
    assert status == 404 and headers.get_all("Cache-Control") == ["no-store"]


def verify_routes(image, config, upstream, legacy, entrypoint=None, command=(), renderer=None):
    args = ["run", "-d", "--rm", "-p", "127.0.0.1::80", "--add-host", f"{upstream}:127.0.0.1"]
    if config:
        args.extend(["-v", f"{config}:/etc/nginx/nginx.conf:ro"])
    if legacy:
        args.extend(["--add-host", "ai-service:127.0.0.1"])
    if renderer:
        args.extend(["-v", f"{renderer}:/etc/nginx/manage-compose.sh:ro"])
    if entrypoint:
        args.extend(["--entrypoint", entrypoint[0]])
        command = [*entrypoint[1:], *command]
    container = docker(*args, image, *command)
    try:
        port = int(docker("port", container, "80/tcp").rsplit(":", 1)[1])
        verify(port)
        # No upstream listens on loopback. A 502 proves the path is proxied and
        # did not silently fall through to the SPA or the disabled legacy route.
        assert get(port, "/api/v2/ai/models")[0] == 502
        legacy_code = 502 if legacy else 503
        assert get(port, "/ai/api/v1/diagnosis-tasks")[0] == legacy_code
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        path = "/api/v1/agents/7/metrics"
        try:
            conn.request("POST", path + "?trace=omit-this-query", b"sample",
                         headers={"Referer": "https://example.invalid/omit-this-referrer"})
            response = conn.getresponse()
            assert response.status == 502 and response.read() != INDEX
        finally:
            conn.close()
        check_access_lines(container, {("POST", path, "502"): 1, ("GET", "/api/v2/ai/models", "502"): 1,
                                       ("GET", "/ai/api/v1/diagnosis-tasks", str(legacy_code)): 1})
    finally:
        docker("stop", "-t", "2", container)


def compose(edge=False, ai_url="", manager_url=None):
    args = ["docker", "compose", "--env-file", os.devnull, "-f", str(ROOT / "docker/compose.yaml")]
    if edge:
        args.extend(["-f", str(ROOT / "docker/compose.edge.yaml"), "--profile", "edge", "--profile", "console"])
        if ai_url:
            args.extend(["--profile", "ai"])
    env = dict(os.environ, AUTH_JWT_SECRET="ci", ADMIN_INITIAL_PASSWORD="ci", AGENT_REGISTER_TOKEN="ci",
               MYSQL_ROOT_PASSWORD="", AI_SERVICE_BASE_URL=ai_url, COMPOSE_PROFILES="")
    env.pop("MANAGER_BASE_URL", None)
    if manager_url is not None:
        env["MANAGER_BASE_URL"] = manager_url
    raw = subprocess.check_output([*args, "config", "--format", "json"], env=env)
    return json.loads(raw)["services"]


def verify_manager_url():
    for url in (None, "", "https://manage.example.test"):
        ai_env = compose(manager_url=url)["ai-service"]["environment"]
        assert ai_env["MANAGER_BASE_URL"] == ("http://manage-service:18080" if url is None else url)
        assert ai_env["MANAGER_TOKEN"] == ""


def verify_compose(image):
    verify_manager_url()
    url = "http://ai-service:18000"
    for edge, ai_url in ((False, ""), (True, ""), (True, url)):
        services = compose(edge, ai_url)
        expected = ai_url if edge else url
        assert services["manage-service"]["environment"]["AI_SERVICE_BASE_URL"] == expected
        assert ("ai-service" in services) == bool(expected)
        frontend = services["manage-frontend"]
        mount = next(v for v in frontend["volumes"] if v["target"] == "/etc/nginx/nginx.conf")
        renderer = next(v for v in frontend["volumes"] if v["target"] == "/etc/nginx/manage-compose.sh")
        assert mount["read_only"] and renderer["read_only"]
        assert frontend["command"] == (["without-ai"] if edge else ["legacy-ai"])
        verify_routes(image, mount["source"], "manage-service", not edge,
                      frontend["entrypoint"], frontend["command"], renderer["source"])


def verify_helm(image, context):
    checksums = set()
    for legacy in (False, True):
        raw = subprocess.check_output([
            "helm", "template", "qa", str(ROOT / "k8s/manage"), "--set", "existingSecret=ci",
            *(["--set", "frontend.legacyAiProxy=true"] if legacy else []),
        ])
        objects = {(x["kind"], x["metadata"]["name"]): x for x in yaml.safe_load_all(raw) if x}
        frontend = objects["Deployment", "qa-manage-frontend"]["spec"]["template"]
        checksums.add(frontend["metadata"]["annotations"]["checksum/console-config"])
        config = context / "helm.conf"
        config.write_text(objects["ConfigMap", "qa-manage-nginx"]["data"]["nginx.conf"])
        verify_routes(image, config, "qa-manage-service", legacy)
    assert len(checksums) == 2


def main():
    with tempfile.TemporaryDirectory() as tmp:
        context = Path(tmp)
        shutil.copytree(ROOT / "frontend-context/nginx", context / "nginx")
        (context / "dist/assets").mkdir(parents=True)
        (context / "dist/index.html").write_bytes(INDEX)
        (context / "dist/assets/app-abc123.js").write_bytes(SCRIPT)
        image = docker("build", "--quiet", "--network=none", "-f", str(ROOT / "Dockerfile.frontend"), tmp)
        verify_routes(image, None, "manage-service", True)
        verify_compose(image)
        test_replacement(image, context, compose(edge=True)["manage-frontend"])
        verify_helm(image, context)
        print("Console passed HTML, gzip, ETag, missing asset and AI route checks for Compose, Edge and Helm")


if __name__ == "__main__":
    main()
