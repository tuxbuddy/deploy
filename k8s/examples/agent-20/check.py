#!/usr/bin/env python3
"""Read-only verification of the prod-home Agent DaemonSet and local endpoints."""

import argparse
import json
import subprocess
import sys

NODE = "10.10.10.20"
NAME = "manage-agent"
SECRET = "manage-agent-config-env20"
ROOT = "/opt/manage-agent-20"
PORT = 19720
PROBE = r"""
set -eu
dir=/opt/manage-agent
host=/host/opt/manage-agent-20
test -s "$dir/data/http-agent-state.json"
test ! -L "$dir/data/http-agent-state.json"
test "$(stat -c '%a:%h' "$dir/data/http-agent-state.json")" = 600:1
test ! -L "$host"
test -S "$dir/var/chan.sock"
test "$(stat -c '%d:%i' "$dir")" = "$(stat -c '%d:%i' "$host")"
if test -d /host/opt/manage-agent; then
  test "$(stat -c '%d:%i' "$dir")" != "$(stat -c '%d:%i' /host/opt/manage-agent)"
fi
# hostNetwork shares the node's TCP tables. Reject wildcard and IPv6 listeners.
awk -v port="$(printf '%04X' "$1")" '
  $4 == "0A" && $2 ~ (":" port "$") {
    count++
    if ($2 == "0100007F:" port) loopback++
  }
  END { exit !(count == 1 && loopback == 1) }
' /proc/net/tcp /proc/net/tcp6
wget -q -T 5 -O- "http://127.0.0.1:$1/metrics"
"""


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check_spec(spec, name):
    volumes = {v["name"]: v for v in spec["volumes"]}
    require(volumes["agent-root"]["hostPath"]["path"] == ROOT, f"{name} hostPath")
    require(volumes["agent-config"]["secret"]["secretName"] == SECRET, f"{name} Secret")
    require("agent-legacy" not in volumes, f"{name} legacy volume")
    for v in volumes.values():
        path = v.get("hostPath", {}).get("path", "")
        require(not any(path == root or path.startswith(root + "/")
                        for root in ("/opt/manage-agent", "/opt/ocm-agent")),
                f"{name} shared volume")
    require(all(c["name"] != "migrate-legacy-state" for c in spec["initContainers"]),
            f"{name} legacy init")
    require(spec["hostNetwork"] is True, f"{name} hostNetwork")
    require(any(c["name"] == "prepare" for c in spec["initContainers"])
            and any(c["name"] == NAME for c in spec["containers"]), f"{name} containers")
    for container in spec["initContainers"] + spec["containers"]:
        if container["name"] in ("prepare", NAME):
            mounts = {v["name"]: v["mountPath"] for v in container["volumeMounts"]}
            require(mounts["agent-root"] == "/opt/manage-agent", f"{name} mount")
            if container["name"] == NAME:
                require(mounts["agent-config"] == "/etc/manage-agent", f"{name} config")


def verify(kube):
    ds = json.loads(kube("get", "ds", NAME, "-o", "json"))
    check_spec(ds["spec"]["template"]["spec"], NAME)
    strategy = ds["spec"]["updateStrategy"]
    require(strategy["type"] == "RollingUpdate"
            and strategy["rollingUpdate"]["maxUnavailable"] == 1, "update strategy")
    status = ds["status"]
    require(status["observedGeneration"] == ds["metadata"]["generation"], "generation")
    require(all(status.get(k) == 7 for k in ("desiredNumberScheduled", "numberReady",
                "numberAvailable", "updatedNumberScheduled")), "expected 7 updated and ready")
    pods = json.loads(kube("get", "pods", "-l", f"app.kubernetes.io/name={NAME}",
                           "-o", "json"))["items"]
    require(len(pods) == len({pod["spec"]["nodeName"] for pod in pods}) == 7,
            "expected one Pod on each of 7 nodes")
    for pod in sorted(pods, key=lambda item: item["spec"]["nodeName"]):
        node = pod["spec"]["nodeName"]
        meta = pod["metadata"]
        require(not meta.get("deletionTimestamp") and any(
            ref.get("controller") and ref["uid"] == ds["metadata"]["uid"]
            for ref in meta["ownerReferences"]), f"{node} owner or termination")
        check_spec(pod["spec"], node)
        require(any(c["type"] == "Ready" and c["status"] == "True"
                    for c in pod["status"]["conditions"]), f"{node} not ready")
        metrics = kube("exec", meta["name"], "-c", NAME, "--", "sh", "-ec", PROBE,
                       "check", str(PORT)).splitlines()
        require(any(s.startswith("app_build_info{") and 'service="manage-agent"' in s
                    and s.endswith(" 1") for s in metrics), f"{node} metrics")
        require(any(s.startswith("manage_agent_version_info{") and s.endswith(" 1")
                    for s in metrics), f"{node} version")
        print(f"PASS {node}  {ROOT}  127.0.0.1:{PORT}/metrics", flush=True)


def main():
    options = argparse.ArgumentParser(description=__doc__)
    options.add_argument("--tunnel-port", type=int, help="Local port forwarded to 10.10.10.20:6443")
    port = options.parse_args().tunnel_port
    if port is not None and not 1 <= port <= 65535:
        options.error("invalid tunnel port")
    address = f"127.0.0.1:{port}" if port else f"{NODE}:6443"
    prefix = ["kubectl", "--context=prod-home", "--namespace=manage",
              f"--server=https://{address}", f"--tls-server-name={NODE}", "--request-timeout=40s"]

    def kube(*args):
        proc = subprocess.run(prefix + list(args), text=True, capture_output=True, timeout=65)
        require(proc.returncode == 0, f"kubectl {args[0]} {args[1]} failed")
        return proc.stdout

    verify(kube)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
        sys.exit(f"FAIL {error}")
