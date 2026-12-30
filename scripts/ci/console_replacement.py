"""Exercise replica replacement through the production Compose entrypoint.

Only an ephemeral, loopback-bound console and dummy upstreams on a new network
are used. Every mutation has a unique path so a replay is visible in the logs.
"""
import contextlib
import http.client
import re
import secrets
import subprocess
import time
from collections import Counter


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=60).strip()


def check_access_lines(container, expected):
    # Only stdout contains the public access log. The backend ledger independently
    # confirms that a failed POST was never submitted to a second replica.
    deadline = time.monotonic() + 4
    observed = Counter()
    while time.monotonic() < deadline:
        output = docker("logs", container)
        assert "omit-this-query" not in output and "omit-this-referrer" not in output
        observed = Counter(re.findall(r'"(\S+) (\S+) HTTP/[.0-9]+" (\d+) ', output))
        if all(observed[k] >= n for k, n in expected.items()):
            break
        time.sleep(0.1)
    assert all(observed[k] == n for k, n in expected.items()), (observed, expected)
    assert not any(path == "/50x.html" for _, path, _ in observed)


def test_replacement(image, context, frontend):
    name = "manage-console-test-" + secrets.token_hex(6)
    label = "org.tuxbuddy.console-test=" + name
    path = context / "receipt.conf"
    path.write_text("""
worker_processes 1;
events {}
http {
    log_format receipt 'seen $request_method $uri $status';
    access_log /dev/stdout receipt;
    server {
        listen 18080;
        location = /api/refuse { return 503; }
        location = /api/abort { return 444; }
        location /api/ { return 200 "$hostname"; }
    }
}
""")
    with contextlib.ExitStack() as cleanup:
        network = docker("network", "create", "--label", label, name)
        assert re.fullmatch("[0-9a-f]{64}", network)
        cleanup.callback(docker, "network", "rm", network)
        live = {}

        def stop(slot):
            if slot in live:
                docker("rm", "-f", "-v", live[slot])
                del live[slot]

        def launch(slot, options, args):
            cid = docker("run", "-d", "--pull=never", "--network", network,
                         "--label", label, "--hostname", slot, "--memory=128m",
                         "--security-opt", "no-new-privileges", *options, image, *args)
            assert re.fullmatch("[0-9a-f]{64}", cid)
            live[slot] = cid
            cleanup.callback(stop, slot)
            return cid

        def backend(slot):
            cid = launch(slot, ["--network-alias", "manage-service", "-v", f"{path}:/tmp/receipt.conf:ro",
                                "--entrypoint", "nginx"], ["-c", "/tmp/receipt.conf", "-g", "daemon off;"])
            return docker("inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", cid)

        old, second, third = (backend(slot) for slot in ("first", "second", "third"))
        assert old and len({old, second, third}) == 3
        entry, *args = frontend["entrypoint"]
        options = ["--entrypoint", entry, "-p", "127.0.0.1::80"]
        for mount in frontend["volumes"]:
            if mount["target"] in ("/etc/nginx/nginx.conf", "/etc/nginx/manage-compose.sh"):
                assert mount["read_only"]
                options.extend(["-v", f"{mount['source']}:{mount['target']}:ro"])
        edge = launch("console", options, [*args, *frontend["command"]])
        port = int(docker("port", edge, "80/tcp").rsplit(":", 1)[1])

        def request(uri, method="POST"):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
            try:
                conn.request(method, "/api/" + uri, None if method == "GET" else b"sample")
                response = conn.getresponse()
                return response.status, response.read().decode()
            finally:
                conn.close()

        def wait_for(slots):
            deadline = time.monotonic() + 20
            seen = set()
            while time.monotonic() < deadline:
                try:
                    code, body = request("ready", "GET")
                except (OSError, http.client.HTTPException):
                    code, body = 0, ""
                if code == 200:
                    seen.add(body)
                if seen == slots:
                    return
                time.sleep(.1)
            raise RuntimeError(f"Expected live backends {sorted(slots)}, saw {sorted(seen)}")

        def ledger():
            rows = []
            for slot, cid in live.items():
                if slot == "console":
                    continue
                rows.extend(re.findall(r"^seen POST /api/(\S+) (\d+)$", docker("logs", cid), re.M))
            return Counter(rows)

        wait_for({"first", "second", "third"})
        # An upstream closed the socket after it saw a POST. It must not be retried.
        assert request("abort?trace=omit-this-query")[0] == 502
        assert request("refuse")[0] == 503
        assert ledger() == Counter({("abort", "444"): 1, ("refuse", "503"): 1})
        check_access_lines(edge, {("POST", "/api/abort", "502"): 1, ("POST", "/api/refuse", "503"): 1})

        # Allocate the new peer while the old address is occupied. Exercise
        # cached DNS, then verify it refreshes without restarting the console.
        replacement = backend("replacement")
        assert replacement and replacement not in {old, second, third}
        stop("first")
        current = {"second", "third", "replacement"}
        expected = Counter()
        longest = 0
        for step in range(30):
            uri = "batch-" + str(step)
            started = time.monotonic()
            code, body = request(uri)
            longest = max(longest, time.monotonic() - started)
            assert (code == 200 and body in current), (uri, code, body)
            expected[uri, "200"] += 1
        wait_for(current)
        observed = Counter({pair: count for pair, count in ledger().items() if pair[0].startswith("batch-")})
        assert observed == expected, (observed, expected)
        print(f"Compose replacement passed, 30 unique POSTs, slowest {longest:.3f}s, no replay on abort or refusal")
