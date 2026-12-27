#!/usr/bin/env python3
"""Open one short-lived AI Agent terminal on the 20 cluster."""
import argparse
import contextlib
import hashlib
import json
import os
import secrets
import signal
import subprocess
import sys
import time

NAMESPACE = "ai-agent"
API = "https://10.10.10.20:6443"
IMAGE = "10.10.10.253:50080/tuxbuddy/ai-agent:release-bdc3e21@sha256:08a4da4a62f87308fe38774ad8cacfd31e445c3b7f509c993c734d2a53345178"
CONFIG_HASH = "540465366dc3a60fb2215f74767a0a72a3f841feba474f02aaa5a64052b4c89f"
TRUST_HASH = "a376d27160275eaffa4afed62ab233e330fe9d3246000d83419e108d1d9d53b3"
RUNTIME = "ai-agent-runtime-bdc3e21-a376d271"
REVISION = "bdc3e21b882f7dcca85514f4b35817fc71527dcd"
BINARY_HASH = "f1a83f40fe2be19a854cfb35c44e5fded008c04adad428414c3f9611cdbad8c6"
PREFIX = "ai-agent-"


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def job(name):
    """No credentials are embedded in this template or its parent process."""
    labels = {"app": "ai-agent", "app.kubernetes.io/managed-by": "terminal"}
    container = {
        "name": "terminal", "image": IMAGE, "imagePullPolicy": "IfNotPresent",
        "command": ["/bin/sh", "-ec", "test -r /etc/agent/config.yaml; exec sleep 3660"],
        "env": [{"name": "SSL_CERT_FILE", "value": "/etc/agent/ca.crt"}],
        "resources": {"requests": {"cpu": "20m", "memory": "32Mi"},
                      "limits": {"cpu": "1", "memory": "256Mi"}},
        "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                            "capabilities": {"drop": ["ALL"]}},
        "volumeMounts": [
            {"name": "runtime", "mountPath": "/etc/agent", "readOnly": True},
            {"name": "home", "mountPath": "/home/terminal"},
            {"name": "tmp", "mountPath": "/tmp"},
        ],
    }
    pod = {
        "restartPolicy": "Never", "serviceAccountName": "terminal",
        "automountServiceAccountToken": False, "enableServiceLinks": False,
        "imagePullSecrets": [{"name": "ai-agent-image-pull"}],
        "nodeSelector": {"kubernetes.io/arch": "arm64", "kubernetes.io/os": "linux"},
        "hostAliases": [{"ip": "10.10.10.20", "hostnames": ["manage.10.10.10.20.nip.io"]}],
        "securityContext": {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001,
                            "fsGroup": 10001, "seccompProfile": {"type": "RuntimeDefault"}},
        "terminationGracePeriodSeconds": 2,
        "volumes": [
            {"name": "runtime", "configMap": {"name": RUNTIME,
             "items": [{"key": s, "path": s} for s in ("config.yaml", "ca.crt")]}},
            {"name": "home", "emptyDir": {"medium": "Memory", "sizeLimit": "48Mi"}},
            {"name": "tmp", "emptyDir": {"medium": "Memory", "sizeLimit": "48Mi"}},
        ],
        "containers": [container],
    }
    return {
        "apiVersion": "batch/v1", "kind": "Job",
        "metadata": {"name": name, "namespace": NAMESPACE, "labels": labels},
        "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 3600, "ttlSecondsAfterFinished": 60,
                 "template": {"metadata": {"labels": labels}, "spec": pod}},
    }


def digest(s):
    return hashlib.sha256(s.encode()).hexdigest()


def verify_runtime(cfg):
    check(cfg.get("immutable") is True, "终端配置必须固定")
    data = cfg["data"]
    check(data["image"] == IMAGE and data["sdk"] == "v0.2.0" and
          data["revision"] == REVISION and data["binary.sha256"] == BINARY_HASH,
          "终端版本已变化，请使用对应的启动器")
    check(digest(data["config.yaml"]) == CONFIG_HASH and digest(data["ca.crt"]) == TRUST_HASH,
          "终端配置或受信证书已变化，请先核对发布版本")
    check(json.loads(data["job.json"]) == job("ai-agent-session"), "集群模板与启动器不一致")


class Terminal:
    def __init__(self, context):
        self.cmd = ["kubectl", "--context", context, "--namespace", NAMESPACE]
        self.env = {k: v for k, v in os.environ.items() if k != "MANAGE_SERVICE_TOKEN"}

    def call(self, *args, payload=None):
        command = [*self.cmd, *args, "-o", "json"]
        if args[0] != "get" or payload is not None:
            # The API may have accepted a create even if the response was lost.
            data = json.dumps(payload).encode() if payload is not None else b""
            return json.loads(subprocess.check_output(command, input=data, timeout=90, env=self.env))

        # Only repeat a read, never an exec, a login or a write. Keep all three
        # attempts inside the previous 90 second per-command budget.
        transient = (b"timeout", b"timed out", b"deadline exceeded", b"connection reset",
                     b"connection refused", b"serviceunavailable", b"too many requests",
                     b"toomanyrequests", b"unexpected eof", b": eof")
        for attempt in range(3):
            try:
                raw = subprocess.check_output([*command, "--request-timeout=24s"], input=b"",
                                              stderr=subprocess.PIPE, timeout=28, env=self.env)
            except subprocess.CalledProcessError as exc:
                reason = (exc.stderr or b"").lower()
                if any(word in reason for word in (b"forbidden", b"unauthorized", b"x509:", b"notfound")):
                    raise RuntimeError("无法读取终端资源，请核对集群登录、权限和配置版本") from exc
                if not any(word in reason for word in transient):
                    raise
            except subprocess.TimeoutExpired:
                pass
            else:
                return json.loads(raw)
            if attempt == 2:
                raise RuntimeError("连续三次读取终端资源失败，请检查集群连接后重试")
            print("集群读取暂时失败，正在重试", file=sys.stderr, flush=True)
            time.sleep(2 ** attempt)

    def verify(self):
        cfg = self.call("config", "view", "--minify")
        cluster = cfg["clusters"][0]["cluster"]
        check(cluster["server"] == API and not cluster.get("insecure-skip-tls-verify")
              and not cluster.get("tls-server-name"),
              "仅支持启用 TLS 校验的 20 环境")
        verify_runtime(self.call("get", "configmap", RUNTIME))

    @contextlib.contextmanager
    def start(self):
        self.verify()
        name = PREFIX + secrets.token_hex(10)
        spec = job(name)
        uid = None
        try:
            print("正在创建独立终端", name, file=sys.stderr, flush=True)
            uid = self.call("create", "-f", "-", payload=spec)["metadata"]["uid"]
            end = time.monotonic() + 155
            while time.monotonic() < end:
                pods = self.call("get", "pods", "-l", "job-name=" + name)["items"]
                for pod in pods:
                    refs = pod["metadata"].get("ownerReferences", [])
                    check(any(r["uid"] == uid and r.get("controller") for r in refs), "终端归属不匹配")
                    check(pod["status"]["phase"] != "Failed", "终端启动失败")
                    statuses = pod["status"].get("containerStatuses", [])
                    if len(statuses) == 1 and statuses[0].get("ready"):
                        validate_pod(pod)
                        yield pod["metadata"]["name"]
                        return
                time.sleep(1)
            raise RuntimeError("等待终端就绪超时")
        finally:
            if uid:
                self.cleanup(name, uid)

    def cleanup(self, name, uid):
        try:
            obj = self.call("get", "job", name)
            check(obj["metadata"]["uid"] == uid, "终端已替换，跳过清理")
            subprocess.run([*self.cmd, "delete", "job", name, "--wait=false",
                            "--ignore-not-found", "--cascade=background"],
                           check=True, env=self.env, timeout=45, stdout=subprocess.DEVNULL)
        except (OSError, RuntimeError, subprocess.SubprocessError):
            print("未确认清理，集群会在会话超时后回收", name, file=sys.stderr)


def validate_pod(pod):
    spec = pod["spec"]
    expected = job("check")["spec"]["template"]["spec"]
    statuses = pod["status"]["containerStatuses"]
    check(len(spec["containers"]) == 1 and not spec.get("initContainers") and
          not spec.get("ephemeralContainers") and not spec.get("automountServiceAccountToken", True)
          and spec["serviceAccountName"] == "terminal", "终端隔离配置不符")
    c = spec["containers"][0]
    check(all(c.get(k) == v for k, v in expected["containers"][0].items() if k != "resources")
          and not c.get("envFrom") and not c.get("args") and not c.get("lifecycle")
          and spec.get("hostAliases") == expected["hostAliases"]
          and spec.get("securityContext") == expected["securityContext"], "实际容器配置不符")
    check(c["image"] == IMAGE and c["name"] == "terminal" and len(statuses) == 1 and
          statuses[0]["name"] == "terminal" and statuses[0]["ready"] and
          statuses[0]["imageID"].endswith(IMAGE.split("@")[1]), "运行镜像摘要不符")
    check(not spec.get("hostNetwork") and not spec.get("hostPID") and not spec.get("hostIPC")
          and not spec.get("shareProcessNamespace") and not spec.get("enableServiceLinks", True),
          "终端隔离配置不符")
    # Match each source to its mount, including file projections. A matching
    # ConfigMap name on an unrelated volume is insufficient.
    volumes = {v["name"]: v for v in spec["volumes"]}
    check(len(volumes) == len(spec["volumes"]) == 3, "检测到意外挂载")
    for volume in expected["volumes"]:
        if "configMap" in volume:
            volume["configMap"]["defaultMode"] = 0o644
        check(volumes.get(volume["name"]) == volume, "终端挂载与模板不符")


def main():
    parser = argparse.ArgumentParser(description="20 集群 AI Agent 个人终端")
    parser.add_argument("--context", default="prod-home", help="指向 20 的 Kubernetes 上下文")
    parser.add_argument("--check", action="store_true", help="验证个人 Manage 登录态和可见主机总数后退出")
    args = parser.parse_args()
    tty = sys.stdin.isatty()
    check(args.check or (tty and sys.stdout.isatty()), "交互模式需要终端")
    terminal = Terminal(args.context)
    with terminal.start() as name:
        return subprocess.call([*terminal.cmd, "exec", "-it" if tty else "-i", name, "-c", "terminal",
                                "--", "/usr/local/bin/ai-agent", "-config", "/etc/agent/config.yaml",
                                "-check-manage" if args.check else "-manage-session"], env=terminal.env)


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.default_int_handler)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (KeyError, ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print("无法打开 AI Agent 终端", exc, file=sys.stderr)
        sys.exit(1)
