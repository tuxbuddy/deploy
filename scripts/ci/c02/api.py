"""The disposable C02 client's synthetic inputs and business checks."""
import gzip
import json
import socket
import time
from http.client import HTTPException
from urllib.error import HTTPError, URLError
from urllib.request import ProxyHandler, Request, build_opener
from xml.etree import ElementTree

from cluster import require, sha

ART = b"C02 isolated management artifact\n"
NOTE = b"C02 local legacy session attachment\n"
PACKAGE = b"non-executable publication fixture, no installation or signature\n"
FILENAME = "trial-1.0-1.el9.aarch64.rpm"


def upload(name, data, project=None):
    boundary = "----tbc02file-boundary"
    parts = []
    if project:
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="project_id"\r\n\r\n{project}\r\n'.encode())
    parts.append((f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{name}"\r\n'
                  'Content-Type: text/plain\r\n\r\n').encode() + data + f'\r\n--{boundary}--\r\n'.encode())
    return b"".join(parts), "multipart/form-data; boundary=" + boundary


class Client:
    def __init__(self, addr):
        self.addr = addr
        self.token = ""
        self.agent_token = ""

    def request(self, path, body=None, kind=None, method=None, auth="user", timeout=12):
        headers = {"Accept-Encoding": "identity", "Connection": "close"}
        if auth == "user" and self.token:
            headers["Authorization"] = "Bearer " + self.token
        elif auth == "agent":
            headers["X-Agent-Token"] = self.agent_token
        elif auth == "register":
            headers["X-Register-Token"] = body["register_token"]
        if body is not None:
            headers["Content-Type"] = kind or "application/json"
            if kind is None:
                body = json.dumps(body).encode()
        try:
            req = Request(self.addr + path, data=body, headers=headers, method=method)
            with build_opener(ProxyHandler({})).open(req, timeout=timeout) as r:
                return r.status, r.read(4 << 20)
        except HTTPError as e:
            with e:
                return e.code, e.read(4096)
        except (TimeoutError, socket.timeout):
            return -1, b""
        except (HTTPException, URLError, OSError):
            return 0, b""

    def api(self, path, *args, **kwargs):
        status, body = self.request("/api/v1" + path, *args, **kwargs)
        hints = [hint for hint in ("create artifact dir", "permission denied", "database error",
                 "record not found", "unauthorized", "save artifact", "create temp file", "move artifact")
                 if hint.encode() in body.lower()] if status != 200 else []
        require(status == 200, f"{path} HTTP {status} {hints}")
        doc = json.loads(body)
        require(doc.get("code") == 0, f"{path} code {doc.get('code')}")
        return doc.get("data") or {}

    def login(self, password):
        self.token = ""
        self.token = self.api("/auth/login", dict(username="admin", password=password))["token"]
        require(bool(self.token), "no token")

    def register(self, project):
        reg = self.api("/agent-register-tokens", dict(description="c02", ttl_hours=1))["token_value"]
        result = self.api("/agents/register", dict(agent_uuid="c02-trial-worker", hostname="c02-trial",
            ip="10.77.0.8", mac="02:00:00:00:00:08", agent_version="0.0.0-c02", server_sub_type="virtual",
            register_token=reg), auth="register")
        node = int(result["agent"]["id"])
        self.agent_token = result["agent_token"]
        require(bool(self.agent_token), "missing node identity")
        self.api(f"/agents/{node}/assignment", {"project_id": project}, method="PATCH")
        return node

    def task(self, project, agent, label):
        self.api(f"/agents/{agent}/heartbeat", {"agent_version": "0.0.0-c02"}, auth="agent")
        task = self.api(f"/projects/{project}/ops-tasks", dict(action="config_fetch", agent_ids=[agent],
                        payload=dict(c02=label)))["task"]
        items = self.api(f"/agents/{agent}/ops-tasks?limit=5", auth="agent")["list"]
        require(len(items) == 1, "unexpected task delivery")
        item = items[0]
        require(item["action"] == "config_fetch" and item["payload"]["c02"] == label
                and item["task_id"] == task["id"] and item["attempt_id"] == task["attempt_id"] == 1,
                "unexpected task or attempt")
        target = item["target_id"]
        self.api(f"/agents/{agent}/ops-tasks/{target}/result", {"status": "success", "message": label}, auth="agent")
        proof = dict(id=int(task["id"]), attempt=1, target=int(target), agent=agent, label=label)
        require(self.probe(proof) == 200, "task was not confirmed")
        return proof

    def probe(self, proof):
        status, b = self.request(f"/api/v1/ops-tasks/{proof['id']}", timeout=1)
        if status != 200:
            return status
        try:
            result = json.loads(b)
            task = result["data"]["task"]
            target, = task["targets"]
            valid = (result["code"] == 0 and task["id"] == proof["id"] and task["status"] == "success"
                     and task["payload"]["c02"] == proof["label"] and task["attempt_id"] == proof["attempt"]
                     and target["agent_id"] == proof["agent"] and target["id"] == proof["target"]
                     and target["status"] == "success" and target["message"] == proof["label"])
            return 200 if valid else -2
        except (KeyError, TypeError, ValueError):
            return -3

    def files(self, project, session, *, corrected=False):
        art = self.api("/artifacts", *upload("trial.txt", ART, project))["artifact"]
        note = self.api(f"/ai/sessions/{session}/attachments", *upload("note.txt", NOTE))["attachment"]
        require(art["sha256"] == sha(ART) and note["sha256"] == sha(NOTE), "upload mismatch")
        repo = self.api(f"/projects/{project}/repositories", dict(name="c02-demo", package_format="rpm",
            arch="aarch64", mirror_path="/trial/c02", allow_upload=True))["repository"]
        rid = int(repo["id"])
        uploads = f"/repositories/{rid}/uploads"
        uid = self.api(uploads, dict(filename=FILENAME, size=len(PACKAGE), chunk_size=len(PACKAGE)))["upload"]["id"]
        self.api(f"{uploads}/{uid}/chunks/0", PACKAGE, "application/octet-stream", method="PUT")
        pkg = self.api(f"{uploads}/{uid}/complete", {})["package"]
        task = self.api(f"/repositories/{rid}/publish", {})["task"]
        require(task["status"] == "success", "publication did not complete")
        root = f"/repo/{rid}/current/"
        repomd = self.request(root + "repodata/repomd.xml", auth="none")
        primary = self.request(root + "repodata/primary.xml.gz", auth="none")
        require(repomd[0] == primary[0] == 200, "incomplete publication")
        doc = ElementTree.fromstring(repomd[1])
        require(doc.findtext(".//{*}checksum") == sha(primary[1]), "generated metadata checksum")
        xml = ElementTree.fromstring(gzip.decompress(primary[1]))
        advertised = xml.find(".//{*}location").attrib["href"]
        require(pkg["location"] == f"uploads/{sha(PACKAGE)[:12]}-{FILENAME}", "unexpected object key")
        require(xml.findtext(".//{*}checksum") == sha(PACKAGE)
                and advertised == ("packages/" if corrected else "") + pkg["location"], "repository link broken")
        return {
            "artifact": dict(path=f"/api/v1/artifacts/{art['id']}/download", sha256=sha(ART)),
            "attachment": dict(path=f"/api/v1/ai/attachments/{note['id']}/download", sha256=sha(NOTE)),
            "repomd": dict(path=root + "repodata/repomd.xml", sha256=sha(repomd[1])),
            "primary": dict(path=root + "repodata/primary.xml.gz", sha256=sha(primary[1])),
            # Check the client-facing link even if the separate storage probe
            # below succeeds. Never count a successful direct read as a valid index.
            "advertised": dict(path=root + advertised, sha256=sha(PACKAGE)),
            "payload": dict(path=root + "packages/" + pkg["location"], sha256=sha(PACKAGE)),
        }

    def read_files(self, refs):
        result = {}
        for name, ref in refs.items():
            status, data = self.request(ref["path"], auth="none" if ref["path"].startswith("/repo/") else "user")
            result[name] = dict(http=status, sha256=sha(data) if status == 200 else None,
                                matches=status == 200 and sha(data) == ref["sha256"])
        print("object status", {k: (v["http"], v["matches"]) for k, v in result.items()}, flush=True)
        return result


def ready(client, password):
    for _ in range(70):
        if client.request("/readyz", auth="none", timeout=2)[0] == 200:
            client.login(password)
            return
        time.sleep(1)
    raise ValueError("client could not reach deployed process")
