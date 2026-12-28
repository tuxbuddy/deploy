"""Check the opt-in per-ingress budgets using real Nginx workers and a local delayed sink."""
import asyncio
from collections import Counter
from contextlib import suppress
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
NGINX = shutil.which("nginx")


class Defaults(unittest.TestCase):
    def test_default_entry_stays_unchanged(self):
        files = [ROOT / folder / "nginx/manage-console.conf" for folder in ("", "frontend-context")]
        for file in files:
            self.assertNotIn("agent-ingest-", file.read_text())
            self.assertIn("location /api/ {", file.read_text())


@unittest.skipUnless(NGINX, "requires a local nginx executable")
class AgentIngress(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        # Keep debug tracing of 96 sockets out of this concurrency measurement.
        asyncio.get_running_loop().set_debug(False)
        self.release = asyncio.Event()
        self.received = asyncio.Queue()
        self.seen = Counter()
        self.sink = await asyncio.start_server(self.upstream, "127.0.0.1", 0)
        self.addAsyncCleanup(self.sink.wait_closed)
        self.addCleanup(self.sink.close)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        (root / "logs").mkdir()
        for name in ("zones", "limits"):
            source = ROOT / "nginx" / ("agent-ingest-" + name + ".conf")
            shutil.copyfile(source, root / source.name)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        conf = root / "nginx.conf"
        conf.write_text(f"""
worker_processes 2;
error_log logs/error.log warn;
pid logs/nginx.pid;
events {{ worker_connections 1024; }}
http {{
    include agent-ingest-zones.conf;
    client_body_temp_path body;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    access_log off;
    server {{
        listen 127.0.0.1:{self.port};
        location = /ready {{ return 200 'ok'; }}
        location /api/ {{
            include agent-ingest-limits.conf;
            proxy_pass http://127.0.0.1:{self.sink.sockets[0].getsockname()[1]};
        }}
    }}
}}
""")
        # Ubuntu 22.04's nginx lacks -e. The config above always directs
        # server logs into the temporary prefix. Keep the same live assertions.
        help_text = subprocess.run([NGINX, "-h"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, timeout=15, check=True).stdout
        startup_log = ["-e", "stderr"] if "-e " in help_text else []
        cmd = [NGINX, *startup_log, "-p", str(root) + "/", "-c", str(conf)]
        validation = subprocess.run([*cmd, "-t"], capture_output=True, text=True, timeout=15)
        self.assertEqual(validation.returncode, 0, validation.stderr)
        self.proc = subprocess.Popen([*cmd, "-g", "daemon off;"])
        self.addCleanup(self.stop)
        for _ in range(100):
            self.assertIsNone(self.proc.poll(), "temporary Nginx failed to start")
            with suppress(ConnectionRefusedError):
                if await self.send("GET", "/ready") == 200:
                    break
            await asyncio.sleep(0.05)
        else:
            self.fail("temporary Nginx did not come online")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()

    async def upstream(self, reader, writer):
        try:
            raw = await reader.readuntil(b"\r\n\r\n")
            method, path, _ = raw.splitlines()[0].decode("ascii").split()
            self.seen[method, path] += 1
            if "hold=1" in path:
                self.received.put_nowait((method, path))
                await self.release.wait()
            code = "401 Unauthorized" if path.endswith("?deny=1") else "200 OK"
            response = f"HTTP/1.1 {code}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
            writer.write(response.encode("ascii"))
            await writer.drain()
        finally:
            writer.close()
            with suppress(ConnectionResetError):
                await writer.wait_closed()

    async def request(self, method, path):
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        try:
            raw = f"{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
            writer.write(raw.encode("ascii"))
            await writer.drain()
            status = int((await reader.readline()).split()[1])
            await reader.read()
            return status
        finally:
            writer.close()
            await writer.wait_closed()

    async def send(self, method, path):
        return await asyncio.wait_for(self.request(method, path), timeout=25)

    async def test_writes_heartbeats_and_polls_have_separate_budgets(self):
        held = []
        prefix = "/api/v1/agents/"
        rejected = []
        try:
            for method, paths, budget in [("POST", ["metrics", "plugin-data"], 64),
                                          ("POST", ["heartbeat"], 16),
                                          ("GET", ["ops-tasks"], 16)]:
                expected = []
                for i in range(budget):
                    uri = f"{prefix}{i+1}/{paths[i % len(paths)]}?hold=1&limit=5"
                    expected.append((method, uri))
                    held.append(asyncio.create_task(self.send(method, uri)))
                heard = [await asyncio.wait_for(self.received.get(), timeout=5) for _ in expected]
                self.assertCountEqual(heard, expected)
                for suffix in paths:
                    uri = prefix + "777/" + suffix + "?limit=1"
                    self.assertEqual(await self.send(method, uri), 503)
                    self.assertNotIn((method, uri), self.seen)
                    rejected.append((method, uri))
            for method, uri in [
                ("GET", prefix + "1/metrics"),
                ("POST", prefix + "1/ops-tasks/88/result"),
                ("GET", "/api/v1/projects/1/incidents"),
                ("POST", "/api/v1/projects/1/incidents/3/actions"),
                ("GET", "/api/v1/alerts/123/verifications"),
            ]:
                self.assertEqual(await self.send(method, uri), 200)
                self.assertEqual(self.seen[method, uri], 1)
        finally:
            self.release.set()
            received = await asyncio.gather(*held, return_exceptions=True)
        self.assertEqual(received, [200] * 96)
        for method, path in rejected:
            self.assertEqual(await self.send(method, path), 200)
            self.assertEqual(self.seen[method, path], 1)
        self.assertEqual(await self.send("POST", prefix + "1/metrics?deny=1"), 401)


if __name__ == "__main__":
    unittest.main()
