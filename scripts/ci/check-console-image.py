"""Exercise the actual console image with a small, self-contained build context."""

import gzip
import http.client
import shutil
import subprocess
import tempfile
import time
from pathlib import Path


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


def main():
    with tempfile.TemporaryDirectory() as tmp:
        context = Path(tmp)
        shutil.copytree(ROOT / "frontend-context/nginx", context / "nginx")
        (context / "dist/assets").mkdir(parents=True)
        (context / "dist/index.html").write_bytes(INDEX)
        (context / "dist/assets/app-abc123.js").write_bytes(SCRIPT)
        image = docker("build", "--quiet", "--network=none", "-f", str(ROOT / "Dockerfile.frontend"), tmp)
        container = docker(
            "run", "-d", "--rm", "-p", "127.0.0.1::80",
            "--add-host", "manage-service:127.0.0.1", "--add-host", "ai-service:127.0.0.1", image,
        )
        try:
            port = int(docker("port", container, "80/tcp").rsplit(":", 1)[1])
            verify(port)
            print("Console image passed HTML, gzip, identity, ETag and missing asset checks")
        finally:
            docker("stop", "-t", "2", container)


if __name__ == "__main__":
    main()
