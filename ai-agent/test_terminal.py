"""Offline checks. Never use a cluster, registry, session or real certificate."""
from contextlib import redirect_stderr
import io
import json
import os
import subprocess
import unittest
from unittest.mock import patch

import render
import terminal as t


def running():
    spec = t.job("sample")["spec"]["template"]["spec"]
    spec["volumes"][0]["configMap"]["defaultMode"] = 420
    return {
        "metadata": {"name": "test-pod", "ownerReferences": [{"controller": True, "uid": "owner"}]},
        "spec": spec,
        "status": {"phase": "Running", "containerStatuses": [
            {"name": "terminal", "ready": True, "imageID": t.IMAGE.split("@")[1]}]},
    }


class TerminalTest(unittest.TestCase):
    def test_template(self):
        j = t.job("sample")
        s = j["spec"]
        self.assertEqual((s["backoffLimit"], s["activeDeadlineSeconds"], s["ttlSecondsAfterFinished"]),
                         (0, 3600, 60))
        pod = s["template"]["spec"]
        self.assertFalse(pod["automountServiceAccountToken"])
        self.assertEqual(pod["securityContext"]["runAsUser"], 10001)
        self.assertTrue(pod["containers"][0]["securityContext"]["readOnlyRootFilesystem"])
        self.assertNotIn("MANAGE_SERVICE_TOKEN", json.dumps(j))
        self.assertNotIn("secretKeyRef", json.dumps(j))
        with patch.dict(os.environ, {"MANAGE_SERVICE_TOKEN": "unused"}):
            self.assertNotIn("MANAGE_SERVICE_TOKEN", t.Terminal("prod-home").env)
        t.validate_pod(running())

    def test_runtime(self):
        pem = "-----BEGIN CERTIFICATE-----\nexample\n-----END CERTIFICATE-----\n"
        with self.assertRaises(RuntimeError):
            render.render(pem)
        with patch.object(t, "TRUST_HASH", t.digest(pem)):
            for key in ("config.yaml", "image", "job.json", "ca.crt", "sdk", "binary.sha256", "revision"):
                with self.subTest(key=key):
                    cfg = render.render(pem)
                    cfg["data"][key] = "{}"
                    with self.assertRaises(RuntimeError):
                        t.verify_runtime(cfg)
            cfg = render.render(pem)
            cfg["immutable"] = False
            with self.assertRaises(RuntimeError):
                t.verify_runtime(cfg)
        for invalid in ("", "-----BEGIN PRIVATE KEY-----", pem + "-----BEGIN PRIVATE KEY-----"):
            with patch.object(t, "TRUST_HASH", t.digest(invalid)), self.assertRaises(RuntimeError):
                render.render(invalid)

    def test_cluster_identity(self):
        for cluster in ({"server": "https://other"}, {"server": t.API, "insecure-skip-tls-verify": True},
                        {"server": t.API, "tls-server-name": "other"}):
            client = t.Terminal("test")
            with patch.object(client, "call", return_value={"clusters": [{"cluster": cluster}]}) as call:
                with self.assertRaises(RuntimeError):
                    client.verify()
                self.assertEqual(call.call_count, 1)

    def test_pod_drift(self):
        for change in (
            lambda s: s.update(hostPID=True), lambda s: s.update(automountServiceAccountToken=True),
            lambda s: s.update(shareProcessNamespace=True), lambda s: s.update(enableServiceLinks=True),
            lambda s: s.update(initContainers=[{}]), lambda s: s["containers"].append({}),
            lambda s: s["containers"][0].update(envFrom=[{}]),
            lambda s: s["containers"][0].update(image="other"),
            lambda s: s["containers"][0].update(command=["other"]),
            lambda s: s["volumes"][0]["configMap"].update(name="other"),
            lambda s: s["volumes"][0]["configMap"]["items"][0].update(key="other"),
            lambda s: s["volumes"][1].update(hostPath={"path": "/"}),
            lambda s: s["volumes"][2].update(name="runtime"),
        ):
            pod = running()
            change(pod["spec"])
            with self.assertRaises(RuntimeError):
                t.validate_pod(pod)
        pod = running()
        pod["status"]["containerStatuses"][0]["imageID"] = "sha256:other"
        with self.assertRaises(RuntimeError):
            t.validate_pod(pod)

    def test_job_lifecycle(self):
        for owner in ("owner", "other"):
            client = t.Terminal("test")
            replies = [{"metadata": {"uid": owner}}, {"items": [running()]}]
            with patch.object(client, "verify"), patch.object(client, "call", side_effect=replies), \
                    patch.object(client, "cleanup") as cleanup, redirect_stderr(io.StringIO()):
                with self.assertRaisesRegex(RuntimeError, "归属" if owner == "other" else "disconnect"):
                    with client.start() as name:
                        self.assertEqual(name, "test-pod")
                        raise RuntimeError("disconnect")
                cleanup.assert_called_once()
                self.assertEqual(cleanup.call_args[0][1], owner)

    def test_read_recovers_without_replaying_create(self):
        client = t.Terminal("test")
        interrupted = subprocess.CalledProcessError(1, ["kubectl"], stderr=b"TLS handshake timeout")
        timeout = subprocess.TimeoutExpired(["kubectl"], 28)
        replies = [interrupted, timeout, b'{"items":[]}']
        with patch("subprocess.check_output", side_effect=replies) as run, \
                patch("time.sleep") as backoff, redirect_stderr(io.StringIO()):
            self.assertEqual(client.call("get", "pods"), {"items": []})
            self.assertEqual(run.call_count, 3)
            self.assertEqual([c[0][0] for c in backoff.call_args_list], [1, 2])
            self.assertTrue(all("--request-timeout=24s" in c[0][0] for c in run.call_args_list))
        for failure in (interrupted, timeout):
            with patch("subprocess.check_output", side_effect=failure) as run, patch("time.sleep") as wait:
                with self.assertRaises(type(failure)):
                    client.call("create", "-f", "-", payload=t.job("example"))
                run.assert_called_once()
                wait.assert_not_called()

    def test_read_limit_and_permanent_failures(self):
        client = t.Terminal("test")
        for message, count in ((b"connection reset by peer", 3), (b"Forbidden", 1),
                               (b"Unauthorized", 1), (b"x509: certificate expired", 1),
                               (b"NotFound", 1), (b"invalid command", 1)):
            error = subprocess.CalledProcessError(1, ["kubectl"], stderr=message)
            with self.subTest(message=message), patch("subprocess.check_output", side_effect=error) as run, \
                    patch("time.sleep"), redirect_stderr(io.StringIO()):
                with self.assertRaises((RuntimeError, subprocess.CalledProcessError)) as raised:
                    client.call("get", "configmap", t.RUNTIME)
                self.assertEqual(run.call_count, count)
                self.assertEqual("连续三次" in str(raised.exception), count == 3)
        with patch("subprocess.check_output", return_value=b"not-json") as run:
            with self.assertRaises(ValueError):
                client.call("get", "pods")
            run.assert_called_once()

    def test_cleanup_never_deletes_replacement(self):
        client = t.Terminal("test")
        with patch.object(client, "call", return_value={"metadata": {"uid": "other"}}), \
                patch("subprocess.run") as run, redirect_stderr(io.StringIO()):
            client.cleanup("session", "owner")
            run.assert_not_called()

    def test_exec_once_and_cleanup_on_each_exit(self):
        owner = b'{"metadata":{"uid":"owner"}}'
        ready = json.dumps({"items": [running()]}).encode()
        for result in (0, 1, KeyboardInterrupt(), subprocess.TimeoutExpired(["kubectl"], 28)):
            with self.subTest(result=type(result)), patch("sys.argv", ["terminal", "--check"]), \
                    patch("sys.stdin.isatty", return_value=False), patch.object(t.Terminal, "verify"), \
                    patch("subprocess.check_output", side_effect=[owner, ready, owner]) as calls, \
                    patch("subprocess.call", side_effect=[result]) as execute, \
                    patch("subprocess.run") as delete, redirect_stderr(io.StringIO()):
                if isinstance(result, BaseException):
                    with self.assertRaises(type(result)):
                        t.main()
                else:
                    self.assertEqual(t.main(), result)
                self.assertEqual([c.args[0][5] for c in calls.call_args_list], ["create", "get", "get"])
                spec = json.loads(calls.call_args_list[0].kwargs["input"])
                name = spec["metadata"]["name"]
                self.assertIn("job-name=" + name, calls.call_args_list[1].args[0])
                self.assertEqual(calls.call_args_list[2].args[0][5:8], ["get", "job", name])
                execute.assert_called_once()
                self.assertEqual(execute.call_args.args[0][5:8], ["exec", "-i", "test-pod"])
                self.assertEqual(execute.call_args.args[0][-1], "-check-manage")
                delete.assert_called_once()
                self.assertEqual(delete.call_args.args[0][5:8], ["delete", "job", name])

    def test_deadline_or_refusal_cleans_only_the_created_job(self):
        refusal = subprocess.CalledProcessError(1, ["kubectl"], stderr=b"Forbidden")
        owner = b'{"metadata":{"uid":"owner"}}'
        for pending, reason in [(b'{"items":[]}', "就绪超时"), (refusal, "无法读取")]:
            client = t.Terminal("test")
            with self.subTest(reason=reason), patch.object(client, "verify"), redirect_stderr(io.StringIO()), \
                    patch("subprocess.check_output", side_effect=[owner, pending, owner]) as calls, \
                    patch("subprocess.run") as delete, patch("time.sleep") as wait, \
                    patch("time.monotonic", side_effect=[0, 0, 155]):
                with self.assertRaisesRegex(RuntimeError, reason):
                    with client.start():
                        self.fail("must not execute on an unverified pod")
                self.assertEqual([c.args[0][5] for c in calls.call_args_list], ["create", "get", "get"])
                self.assertEqual(wait.call_count, int(pending is not refusal))
                delete.assert_called_once()
                self.assertEqual(delete.call_args.args[0][7], calls.call_args_list[2].args[0][7])

    def test_missing_create_receipt_never_replays_or_deletes_by_name(self):
        client = t.Terminal("test")
        with patch.object(client, "verify"), redirect_stderr(io.StringIO()), \
                patch("subprocess.check_output", side_effect=subprocess.TimeoutExpired(["kubectl"], 90)) as create, \
                patch("subprocess.run") as delete, patch.object(client, "cleanup") as cleanup:
            with self.assertRaises(subprocess.TimeoutExpired):
                with client.start():
                    self.fail("no receipt")
            create.assert_called_once()
            self.assertEqual(create.call_args.args[0][5], "create")
            cleanup.assert_not_called()
            delete.assert_not_called()

    def test_delete_timeout_not_replayed(self):
        client = t.Terminal("test")
        with patch.object(client, "call", return_value={"metadata": {"uid": "owner"}}), \
                patch("subprocess.run", side_effect=subprocess.TimeoutExpired(["kubectl"], 45)) as delete, \
                redirect_stderr(io.StringIO()) as errors:
            client.cleanup("session", "owner")
            delete.assert_called_once()
            self.assertIn("未确认清理", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
