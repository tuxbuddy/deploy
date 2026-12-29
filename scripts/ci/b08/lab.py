"""Operator side of the B08 trial. Only creates resources on a fresh runner."""
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import time
import uuid
from urllib.request import build_opener, ProxyHandler, Request

CONTROL = "ghcr.io/tuxbuddy/kubuddy-service@sha256:63457c04ca354b17865018bcdeae92478c8fcdba2bee6c444110ff3d5bc5d0b3"
POSTGRES = "postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93"
KIND_NODE = "kindest/node:v1.31.0@sha256:25a3504b2b340954595fa7a6ed1575ef2edadf5abd83c0776a4308b64bf47c93"
IMAGE = "docker.io/local/b08-fixture:1"
SAMPLER = "/usr/local/bin/b08-node-sample"
NS, ROOT, POD = "phase-b", "panel-api", "panel-0"


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def run(*args, data=None, env=None, timeout=180):
    # Never pass credentials in command arguments or persist raw server responses.
    p = subprocess.run(args, text=True, capture_output=True, input=data, timeout=timeout,
                       env={**os.environ, **(env or {})})
    if p.returncode:
        raise RuntimeError(f"{args[0]} {args[1]} exited {p.returncode}")
    return p.stdout.strip()


def wait(fn, label, seconds=150):
    end = time.monotonic() + seconds
    while True:
        value = fn()
        if value:
            return value
        require(time.monotonic() < end, "timeout: " + label)
        time.sleep(2)


def start_container(name, image, env, *flags):
    return run("docker", "run", "--pull=never", "-d", "--network", "kind", "--name", name,
               *flags, *(arg for key in env for arg in ("-e", key)), image, env=env)


class Cluster:
    def __init__(self, site, work, tag):
        self.site = site
        self.name = f"{tag}-{site}"
        self.plane = self.name + "-control-plane"
        self.config = work / (self.name + ".config")
        self.work = work
        self.anchor = None
        self.hosts = {}
        self.created = False

    def k(self, *args, data=None):
        return run("kubectl", "--kubeconfig", self.config, "--context", "kind-" + self.name,
                   "-n", NS, *args, data=data)

    def get(self, kind, name):
        return json.loads(self.k("get", kind, name, "-o", "json"))

    def put(self, obj):
        obj.setdefault("apiVersion", "v1")
        return json.loads(self.k("create", "-f", "-", "-o", "json", data=json.dumps(obj)))

    def start(self):
        print("creating", self.site, flush=True)
        # Metadata only, restricted to the read-only service identity.
        audit = self.work / "audit.yaml"
        audit.write_text(json.dumps({"apiVersion": "audit.k8s.io/v1", "kind": "Policy", "rules": [
            {"level": "Metadata", "users": [f"system:serviceaccount:{NS}:observer"],
             "omitStages": ["RequestReceived", "ResponseStarted"]},
            {"level": "None"}]}))
        patch = """kind: ClusterConfiguration
apiServer:
  extraArgs:
    audit-policy-file: /etc/b08-policy.yaml
    audit-log-path: /var/log/b08/audit.jsonl
  extraVolumes:
  - name: policy
    hostPath: /etc/b08-policy.yaml
    mountPath: /etc/b08-policy.yaml
    pathType: File
    readOnly: true
  - name: log
    hostPath: /var/log/b08
    mountPath: /var/log/b08
    pathType: DirectoryOrCreate
    readOnly: false
"""
        nodes = [{"role": "control-plane", "kubeadmConfigPatches": [patch], "extraMounts": [
            {"hostPath": str(audit), "containerPath": "/etc/b08-policy.yaml", "readOnly": True}]}]
        if self.site == "a":
            nodes.append({"role": "worker"})
        spec = self.work / (self.name + ".json")
        spec.write_text(json.dumps({"kind": "Cluster", "apiVersion": "kind.x-k8s.io/v1alpha4",
                                    "networking": {"apiServerAddress": "127.0.0.1"}, "nodes": nodes}))
        require(self.name not in run("kind", "get", "clusters").splitlines(), "name in use")
        self.created = True
        subprocess.run(["kind", "create", "cluster", "--name", self.name, "--image", KIND_NODE,
                        "--kubeconfig", self.config, "--config", spec, "--wait", "180s"],
                       check=True, timeout=350)
        self.k("wait", "nodes", "--all", "--for=condition=Ready", "--timeout=150s")
        self.anchor = self.get("namespace", "kube-system")["metadata"]["uid"]
        run("kind", "load", "docker-image", IMAGE, "--name", self.name)
        self.k("create", "namespace", NS)
        self.k("create", "serviceaccount", "observer")
        self.k("create", "clusterrole", "b08-read", "--verb=get,list,watch",
               "--resource=pods,nodes,namespaces,services,deployments.apps,replicasets.apps")
        self.k("create", "clusterrolebinding", "b08-read", "--clusterrole=b08-read",
               "--serviceaccount=phase-b:observer")
        for node in json.loads(self.k("get", "nodes", "-o", "json"))["items"]:
            name = node["metadata"]["name"]
            require(name in (self.plane, self.name + "-worker"), "unexpected node")
            self.hosts[name] = {"node_uid": node["metadata"]["uid"], "host_ref": str(uuid.uuid4()),
                                "kernel": node["status"]["nodeInfo"]["kernelVersion"],
                                "runtime": node["status"]["nodeInfo"]["containerRuntimeVersion"]}
            run("docker", "cp", self.work / "node-sample", name + ":" + SAMPLER)
            run("docker", "exec", name, "chmod", "0700", SAMPLER)
            run("docker", "exec", name, "test", "-x", SAMPLER)
        self.create_root()

    def create_root(self):
        self.labels = {"app": ROOT}
        self.template = {"metadata": {"labels": self.labels}, "spec": {
            "automountServiceAccountToken": False, "terminationGracePeriodSeconds": 1,
            "tolerations": [{"key": "node-role.kubernetes.io/control-plane", "operator": "Exists",
                             "effect": "NoSchedule"}],
            "containers": [{"name": "app", "image": IMAGE, "imagePullPolicy": "Never",
                            "resources": {"limits": {"cpu": "80m", "memory": "48Mi"}},
                            "securityContext": {"runAsNonRoot": True, "runAsUser": 65532,
                                                "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                                "capabilities": {"drop": ["ALL"]}}}]}}
        # A paused root and explicit ReplicaSet let both clusters have exactly
        # the same names without modifying controller-generated UIDs.
        self.put({"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": ROOT},
                  "spec": {"replicas": 1, "paused": True, "selector": {"matchLabels": self.labels},
                           "template": self.template}})
        self.place(self.name + "-worker" if self.site == "a" else self.plane)

    def place(self, node):
        dep = self.get("deployment", ROOT)
        owner = {"kind": "Deployment", "apiVersion": "apps/v1", "name": ROOT,
                 "uid": dep["metadata"]["uid"], "controller": True, "blockOwnerDeletion": True}
        self.put({"kind": "Pod", "metadata": {"name": POD, "labels": self.labels},
                  "spec": {**self.template["spec"], "nodeSelector": {"kubernetes.io/hostname": node}}})
        # The Deployment matches the ReplicaSet itself, not only its Pod
        # template. An unlabeled ReplicaSet can lose its controller reference.
        self.put({"apiVersion": "apps/v1", "kind": "ReplicaSet",
                  "metadata": {"name": "panel-rs", "labels": self.labels, "ownerReferences": [owner]},
                  "spec": {"replicas": 1, "selector": {"matchLabels": self.labels}, "template": self.template}})
        try:
            self.k("wait", "pod/" + POD, "--for=condition=Ready", "--timeout=90s")
        except RuntimeError:
            status = self.get("pod", POD)["status"]
            print("pod phase", status.get("phase"), [
                entry.get("reason") for item in status.get("containerStatuses", [])
                for entry in item["state"].values()], flush=True)
            raise
        wait(lambda: self.get("pod", POD)["metadata"].get("ownerReferences"), "adoption", 45)
        print("ready", self.site, node, flush=True)

    def replace(self, node, root=False):
        self.k("delete", "deployment" if root else "replicaset", ROOT if root else "panel-rs",
               "--cascade=foreground", "--wait=true", "--timeout=60s")
        require(not self.k("get", "pod", POD, "--ignore-not-found", "-o", "name"), "pod still present")
        deleted = time.time_ns()
        if root:
            self.create_root()
        else:
            self.place(node)
        return deleted

    def api_config(self):
        internal = run("kind", "get", "kubeconfig", "--name", self.name, "--internal")
        private = self.work / (self.name + ".internal")
        private.write_text(internal)
        cfg = json.loads(run("kubectl", "--kubeconfig", private, "config", "view", "--raw",
                             "-o", "json"))["clusters"][0]["cluster"]
        private.unlink()
        require(cfg["server"] == f"https://{self.plane}:6443", "foreign API")
        return cfg, self.k("create", "token", "observer", "--duration=60m")

    def audit(self):
        lines = run("docker", "exec", self.plane, "cat", "/var/log/b08/audit.jsonl")
        counts = {}
        for line in lines.splitlines():
            row = json.loads(line)
            require(row["user"]["username"] == "system:serviceaccount:phase-b:observer", "wrong audit scope")
            verb = row["verb"]
            counts[verb] = counts.get(verb, 0) + 1
        require(counts.get("list", 0) and set(counts) <= {"list", "get", "watch"}, "non-read request or no audit")
        return counts

    def close(self):
        if self.created:
            run("kind", "delete", "cluster", "--name", self.name, "--kubeconfig", self.config)
            require(self.name not in run("kind", "get", "clusters").splitlines(), "cluster still present")


class Control:
    """A disposable KuBuddy instance. No Manage registration or credentials."""
    def __init__(self, work, tag):
        self.work = work
        self.db, self.api = tag + "-db", tag + "-api"
        self.source = str(uuid.uuid4())
        self.policy = work / "policy"
        self.policy.mkdir(mode=0o755)
        self.policy.chmod(0o755)
        self.created = []
        self.rules = {}
        self.http = build_opener(ProxyHandler({}))

    def start(self):
        password = secrets.token_hex(20)
        boot = "Tmp!" + secrets.token_hex(16)
        self.created.append(start_container(self.db, POSTGRES, {
            "POSTGRES_USER": "trial", "POSTGRES_DB": "trial", "POSTGRES_PASSWORD": password,
        }, "--tmpfs", "/var/lib/postgresql/data:size=512m"))

        def database_ready():
            try:
                run("docker", "exec", self.db, "pg_isready", "-U", "trial", "-d", "trial", "-h", "127.0.0.1")
                return True
            except RuntimeError:
                return False

        wait(database_ready, "postgres")
        ports = [a for p in (9090, 9091, 19095) for a in ("-p", "127.0.0.1::" + str(p))]
        self.created.append(start_container(self.api, CONTROL, {
            "KUBUDDY_ADMIN_DEFAULT_PASSWORD": boot, "GOMAXPROCS": "2",
            "DB_USERNAME": "trial", "DB_PASSWORD": password, "DB_DRIVER": "postgresql",
            "DB_URL": "jdbc:postgresql://" + self.db + ":5432/trial", "LOG_LEVEL": "warn",
            "KUBUDDY_ACCESS_LOG": "false"}, *ports, "-v", str(self.policy) + ":/var/run/secrets/kubuddy-observer:ro"))

        def bound(port):
            return str(int(run("docker", "port", self.api, str(port)).splitlines()[0].split(":")[-1]))

        self.base = "http://127.0.0.1:" + bound(9090)
        self.port = bound(9091)
        ready = "http://127.0.0.1:" + bound(19095) + "/readyz"

        def live():
            try:
                with self.http.open(ready, timeout=3) as res:
                    return res.status == 200
            except OSError:
                return False

        wait(live, "kubuddy-service")
        self.session = None
        self.session = self.call("login", "login", {"userSource": "dao", "username": "admin",
                                 "password": base64.b64encode(boot.encode()).decode()})["accessToken"]

    def call(self, area, path, body=None):
        headers = {"Content-Type": "application/json", "Accept": "application/json"}
        if self.session:
            headers["Authorization"] = "Bearer " + self.session
        url = self.base + "/api/" + area + ".kubuddy.cn/v4/" + path
        payload = None if body is None else json.dumps(body).encode()
        with self.http.open(Request(url, payload, headers), timeout=60) as res:
            data = res.read()
        content = json.loads(data) if data else {}
        return content.get("data", content)

    def register(self, cluster):
        config, token = cluster.api_config()
        name = cluster.name
        secret = {"certificateAuthorityData": config["certificate-authority-data"], "token": token}
        self.call("cluster", "cluster", {"metadata": {"name": name}, "spec": {
            "importType": "kubeconfig", "importSecretInfo": json.dumps(secret),
            "apiServerUrl": config["server"], "apiServerSkipVerifyHostname": False,
            "timeZone": "UTC", "description": "B08 ephemeral read-only"}})
        rows = self.call("cluster", "cluster?pageNum=1&pageSize=20")["list"]
        match = [x["metadata"]["uid"] for x in rows if x["metadata"]["name"] == name]
        require(len(match) == 1, "not a unique registration")
        cluster.reg = match[0]
        observer = "obs-" + secrets.token_hex(8) + "." + secrets.token_hex(32)
        self.rules[cluster.site] = {
            "tokenSHA256": hashlib.sha256(observer.encode()).hexdigest(),
            "expires": int(time.time()) + 3600,
            "scope": {"clusterId": cluster.reg, "apiServer": config["server"], "namespace": NS,
                      "targets": {ROOT: "app"}, "resources": ["deployments", "replicasets", "pods", "services"]}}
        cluster.client = self.work / (cluster.site + ".client")
        cluster.client.write_text(json.dumps({"clusterId": cluster.reg, "clusterName": name, "token": observer}))
        cluster.client.chmod(0o600)

    def allow(self, *sites):
        pending = self.policy / "pending"
        pending.write_text(json.dumps([self.rules[x] for x in sites]))
        pending.chmod(0o644)
        pending.replace(self.policy / "policy.json")

    def observe(self, cluster, revoked=False, credential=None):
        file = credential or cluster.client
        env = {"PAIR_CLUSTER_ID": cluster.reg, "PAIR_CLUSTER_NAME": cluster.name,
               "PAIR_RPC_PORT": self.port, "PAIR_OBSERVER_FILE": str(file), "PATH": os.environ["PATH"]}
        p = subprocess.run([self.work / "current", "snapshot"], env=env, capture_output=True,
                           text=True, timeout=45)
        if revoked:
            require(p.returncode != 0 and "rpc code 40101," in p.stderr and not p.stdout.strip(),
                    "expected explicit observer revocation")
            return {"code": 40101}
        if credential:
            require(p.returncode != 0 and "snapshot rejected: credential" in p.stderr
                    and not p.stdout.strip(), "expected explicit credential refusal")
            return {"rejected": True, "reason": "credential"}
        if p.returncode:
            # Do not log server text, client files or credentials.
            import re
            code = re.search(r"(?:rpc code |snapshot rejected: )([a-z0-9-]{1,20})", p.stderr)
            reason = code.group(1) if code else "client-exit-" + str(p.returncode)
            if getattr(cluster, "reason", None) != reason:
                print("observation unavailable", cluster.site, reason, flush=True)
            cluster.reason = reason
            return None
        return json.loads(p.stdout)

    def close(self):
        for cid in reversed(self.created):
            run("docker", "rm", "-fv", cid)
