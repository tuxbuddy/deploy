"""Operator for disposable C02 clusters. No existing kubeconfig, targets or credentials."""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess as sp
import time

NS = "c02"
ROOT = Path(__file__).resolve().parents[3]
KINDEST = "kindest/node:v1.31.0@sha256:25a3504b2b340954595fa7a6ed1575ef2edadf5abd83c0776a4308b64bf47c93"
SOURCES = {
    "base": "alpine@sha256:b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a",
    "db": "postgres@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93",
    "cache": "redis@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe",
}
SERVICE = "2136bd0f5760d6e714a3832e940eff9075fc9f8621ac64d2f0d70d83a94f0018"
CONFIG = "03bb0d210641de3d0fbdaf9104c2172717f887055024e764d161f6f4617e6802"
PORTS = {"writer": 31101, "peer": 31102, "pool": 31103}


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def sha(b):
    return hashlib.sha256(b).hexdigest()


def run(*args, data=None, timeout=120):
    # stdin can contain ephemeral secrets, tar or a pg_dump. Never log either stream.
    try:
        p = sp.run(args, input=data, stdout=sp.PIPE, stderr=sp.PIPE, timeout=timeout)
    except sp.TimeoutExpired:
        raise RuntimeError("deadline exceeded for " + args[0]) from None
    if p.returncode:
        hints = ["connection refused", "already exists", "not found", "timed out", "invalid", "no such file",
                 "permission denied", "not ready", "no matching manifest", "too many requests", "forbidden",
                 "no space", "context deadline exceeded", "unauthorized", "exceeded its progress deadline"]
        reason = [h for h in hints if h in p.stderr.decode(errors="replace").lower()]
        raise RuntimeError(f"{args[0]} returned {p.returncode}, diagnostics {reason}")
    return p.stdout


def obj(kind, name, **fields):
    return dict(apiVersion="v1", kind=kind, metadata=dict(name=name), **fields)


def service(name, selector, port):
    spec = dict(selector=selector, ports=[dict(port=port, targetPort=port)])
    if name in PORTS:
        spec["type"] = "NodePort"
        spec["ports"][0]["nodePort"] = PORTS[name]
    return obj("Service", name, spec=spec)


class Lab:
    def __init__(self, work, layout, result):
        self.work = work
        self.layout = layout
        self.result = result
        self.name = "tb-c02-" + secrets.token_hex(4)
        self.config = str(work / "kubeconfig")
        self.nodes = [self.name + "-worker" + (str(i) if i > 1 else "") for i in range(1, 5)]
        self.owner = None
        self.images = {}
        self.password = "Ca!8" + secrets.token_hex(16)
        self.created = False

    def k(self, *args, **kw):
        return run("kubectl", "--kubeconfig", self.config, "--context", "kind-" + self.name,
                   "-n", NS, *args, **kw)

    def get(self, kind, name):
        return json.loads(self.k("get", kind, name, "-o", "json"))

    def create(self, spec):
        self.k("create", "-f", "-", data=json.dumps(spec).encode())

    def prepare(self, source=None):
        require(os.getenv("C02_DISPOSABLE") == "yes" and os.uname().sysname == "Linux"
                and os.uname().machine == "aarch64", "requires a disposable Linux arm64 runner")
        require(os.getuid() > 0 and os.getgid() > 0, "use an unprivileged runner")
        require(not os.environ.get("DOCKER_HOST") and run("docker", "context", "show").strip() == b"default",
                "use the VM's local Docker only")
        require(self.name not in run("kind", "get", "clusters").decode().splitlines(), "cluster name conflict")
        dest = self.work / "build"
        dest.mkdir()
        lock = json.loads((ROOT / "releases/candidate.json").read_text())
        conf = ROOT / "configs/manage-service.yaml"
        require(lock["release"] == "0.4.3-rc.1" and lock["platform"] == "linux/arm64"
                and lock["components"]["manage-service"]["sha256"] == SERVICE
                and sha(conf.read_bytes()) == CONFIG, "candidate inputs changed")
        if source:
            import retest
            print("build isolated service control from fixed inputs", flush=True)
            binary = retest.build(source, dest / "app")
            require(binary != SERVICE, "source test must not use the release binary")
            self.result.update(candidate=None, binary=binary, source_test=retest.inputs())
        else:
            print("fetch verified release and ARM images", flush=True)
            run("curl", "-fsSL", "--retry", "4", "--max-time", "300", "-o", str(dest / "app"),
                "https://github.com/tuxbuddy/manage-service/releases/download/v0.9.0/manage-service-linux-arm64", timeout=600)
            require(sha((dest / "app").read_bytes()) == SERVICE, "service binary changed")
            self.result.update(candidate=lock["release"], binary=SERVICE)
        shutil.copyfile(conf, dest / "config.yaml")
        (dest / "app").chmod(0o555)
        (dest / "config.yaml").chmod(0o444)
        for key, source in SOURCES.items():
            run("docker", "pull", "--platform", "linux/arm64", source, timeout=400)
            tag = f"docker.io/local/{self.name}-{key}:1"
            run("docker", "tag", source, tag)
            self.images[key] = tag
        (dest / "Dockerfile").write_text(f"FROM {self.images['base']}\nCOPY app /app\n"
                                         'COPY config.yaml /etc/manage/config.yaml\nENTRYPOINT ["/app"]\n')
        tag = f"docker.io/local/{self.name}-app:1"
        run("docker", "build", "--network=none", "--pull=false", "-t", tag, str(dest), timeout=300)
        self.images["app"] = tag
        nodes = [{"role": "control-plane"}] + [{"role": "worker"} for _ in self.nodes]
        if self.layout == "shared":
            common = self.work / "shared"
            common.mkdir()
            for n in nodes[1:3]:
                n["extraMounts"] = [dict(hostPath=str(common), containerPath="/mnt/c02-shared")]
        spec = dict(kind="Cluster", apiVersion="kind.x-k8s.io/v1alpha4", nodes=nodes,
                    networking=dict(apiServerAddress="127.0.0.1"))
        path = self.work / "kind.json"
        path.write_text(json.dumps(spec))
        self.created = True
        print("creating four workers and control plane", flush=True)
        sp.run(["kind", "create", "cluster", "--name", self.name, "--config", str(path),
                "--kubeconfig", self.config, "--image", KINDEST, "--wait", "240s"], timeout=440, check=True)
        self.k("wait", "nodes", "--all", "--for=condition=Ready", "--timeout=180s", timeout=200)
        self.owner = self.get("namespace", "kube-system")["metadata"]["uid"]
        self.k("create", "namespace", NS)
        print("loading isolated images", flush=True)
        run("kind", "load", "docker-image", *self.images.values(), "--name", self.name, timeout=500)
        ip = run("docker", "inspect", "--format", "{{.NetworkSettings.Networks.kind.IPAddress}}",
                 self.name + "-control-plane").decode().strip()
        require(ipaddress.ip_address(ip).is_private, "require a private kind network")
        self.bases = {k: f"http://{ip}:{port}" for k, port in PORTS.items()}
        self.create(obj("Secret", "ephemeral", stringData={
            "DB_PASSWORD": secrets.token_hex(24), "AUTH_JWT_SECRET": secrets.token_hex(36),
            "ADMIN_INITIAL_PASSWORD": self.password}))
        self.result.update(template=CONFIG, images=SOURCES,
            kind_image=KINDEST, kind_version=run("kind", "version").decode().strip(), kernel=os.uname().release,
            source=run("git", "-C", str(ROOT), "rev-parse", "HEAD").decode().strip(),
            local_images={k: run("docker", "inspect", "--format", "{{.Id}}", v).decode().strip()
                          for k, v in self.images.items()},
            nodes=[self.get("node", w)["status"]["nodeInfo"]["kubeletVersion"] for w in self.nodes])
        for key in ("db", "cache"):
            self.create(service(key, {"role": key, "generation": "first"}, 5432 if key == "db" else 6379))
        for name in PORTS:
            self.create(service(name, {"role": "app"} if name == "pool" else {"side": name}, 18080))

    def owned(self, node):
        require(self.owner and node in self.nodes and self.get("namespace", "kube-system")["metadata"]["uid"]
                == self.owner, "unexpected cluster")
        label = run("docker", "inspect", "--format",
                    '{{index .Config.Labels "io.x-k8s.kind.cluster"}}', node).decode().strip()
        require(label == self.name, "not a member of the test cluster")

    def claim(self, name, node, shared=False):
        self.owned(node)
        mode = "ReadWriteMany" if shared else "ReadWriteOnce"
        common = dict(accessModes=[mode], storageClassName="")
        spec = dict(**common, capacity=dict(storage="1Gi"), persistentVolumeReclaimPolicy="Retain")
        if shared:
            spec["hostPath"] = dict(path="/mnt/c02-shared", type="Directory")
        else:
            path = "/mnt/" + name
            run("docker", "exec", node, "mkdir", "-p", path)
            if name.startswith("data-"):
                run("docker", "exec", node, "chown", f"{os.getuid()}:{os.getgid()}", path)
            spec["local"] = {"path": path}
            spec["nodeAffinity"] = {"required": {"nodeSelectorTerms": [{"matchExpressions": [
                {"key": "kubernetes.io/hostname", "operator": "In", "values": [node]}]}]}}
        self.create(obj("PersistentVolume", name, spec=spec))
        self.create(obj("PersistentVolumeClaim", name, spec=dict(**common, volumeName=name,
                        resources=dict(requests=dict(storage="1Gi")))))
        return name

    def pod(self, name, node, image, labels, mount, claim=None, **options):
        vol = {"persistentVolumeClaim": {"claimName": claim}} if claim else {"emptyDir": {}}
        c = dict(name="main", image=self.images[image], imagePullPolicy="Never",
                 volumeMounts=[dict(name="data", mountPath=mount)], **options)
        spec = dict(nodeName=node, containers=[c], automountServiceAccountToken=False, restartPolicy="Never",
                    terminationGracePeriodSeconds=3, volumes=[dict(name="data", **vol)])
        p = obj("Pod", name, spec=spec)
        p["metadata"]["labels"] = labels
        self.create(p)
        try:
            self.k("wait", "pod/" + name, "--for=condition=Ready", "--timeout=140s", timeout=165)
        except RuntimeError:
            summary = self.get("pod", name)["status"]
            print(name, "not ready", summary.get("phase"),
                  [list(v["state"].keys()) for v in summary.get("containerStatuses", [])], flush=True)
            logs = self.k("logs", name, "--tail=50").decode(errors="replace").lower()
            print("startup diagnostics", [h for h in ("permission denied", "no such file", "connect", "timeout",
                  "migration", "unknown flag", "invalid", "panic", "mismatch", "password authentication failed")
                  if h in logs], flush=True)
            raise
        p = self.get("pod", name)
        require(p["spec"]["nodeName"] == node and p["status"]["containerStatuses"][0]["ready"], "wrong placement")
        pv = self.get("pv", claim)["spec"] if claim else {}
        if claim:
            require(pv["claimRef"]["name"] == claim and self.get("pvc", claim)["status"]["phase"] == "Bound",
                    "unbound claim")
        self.result.setdefault("placements", []).append(dict(pod=name, worker=self.nodes.index(node)+1,
            claim=claim, mode=pv.get("accessModes", ["emptyDir"])[0], pinned="nodeAffinity" in pv,
            image_id=p["status"]["containerStatuses"][0]["imageID"].split("@")[-1]))

    def state(self, first):
        stage = "first" if first else "new"
        node = self.nodes[2 if first else 3]
        db = "db-" + stage
        cache = "cache-" + stage
        print("starting", stage, "state on worker", self.nodes.index(node)+1, flush=True)
        self.pod(db, node, "db", dict(role="db", generation=stage), "/var/lib/postgresql/data",
                 claim=self.claim(db, node), env=[
                     dict(name="POSTGRES_USER", value="bench"), dict(name="POSTGRES_DB", value="bench"),
                     dict(name="PGDATA", value="/var/lib/postgresql/data/pgdata"),
                     dict(name="POSTGRES_PASSWORD", valueFrom={"secretKeyRef": {"name": "ephemeral", "key": "DB_PASSWORD"}})],
                 readinessProbe={"exec": {"command": ["pg_isready", "-U", "bench", "-h", "127.0.0.1"]}, "periodSeconds": 2})
        self.pod(cache, node, "cache", dict(role="cache", generation=stage), "/data",
                 readinessProbe={"exec": {"command": ["redis-cli", "ping"]}, "periodSeconds": 2})

    def app(self, side, claim):
        env = dict(CONFIG_PATH="/etc/manage/config.yaml", SERVER_MODE="release", SERVER_HOST="0.0.0.0",
            SERVER_PORT="18080", MIGRATION_MODE="auto", DB_DRIVER="postgres", DB_HOST="db", DB_PORT="5432",
            DB_USER="bench", DB_NAME="bench", DB_SSL_MODE="disable", REDIS_ADDR="cache:6379", LOG_LEVEL="warn",
            ARTIFACT_ROOT="/data/artifacts", REPOSITORY_PUBLISH_ROOT="/data/publish", AI_ATTACHMENT_DIR="/data/ai-attachments",
            AI_SERVICE_BASE_URL="", AGENT_ONETIME_TOKEN_ONLY="true", GOMAXPROCS="2")
        print("starting", side, claim, flush=True)
        self.pod(side, self.nodes[0 if side == "writer" else 1], "app", dict(role="app", side=side), "/data", claim,
            envFrom=[dict(secretRef=dict(name="ephemeral"))], env=[dict(name=k, value=v) for k, v in env.items()],
            # Same non-root identity in both layouts. The private bind mount
            # is 0700 and owned by the runner, as are the fresh local PVs.
            securityContext=dict(allowPrivilegeEscalation=False, capabilities={"drop": ["ALL"]},
                                 runAsNonRoot=True, runAsUser=os.getuid(), runAsGroup=os.getgid()),
            readinessProbe=dict(httpGet=dict(path="/health", port=18080), periodSeconds=2, timeoutSeconds=1))

    def cut(self, index, clock):
        node = self.nodes[index]
        self.owned(node)
        run("docker", "update", "--restart=no", node)
        started = clock()
        run("docker", "kill", "--signal=KILL", node)
        finished = clock()
        self.check_down(index)
        return dict(worker=index+1, start=started, stopped=finished)

    def check_down(self, index):
        state = json.loads(run("docker", "inspect", "--format", "{{json .State}}", self.nodes[index]))
        require(not state["Running"] and state["ExitCode"] == 137, "fault not active")

    def down(self):
        if self.created:
            sp.run(["kind", "delete", "cluster", "--name", self.name, "--kubeconfig", self.config],
                   timeout=200, check=True)
            left = run("docker", "ps", "-aq", "--filter", "label=io.x-k8s.kind.cluster=" + self.name)
            require(not left.strip(), "node containers remain")
        for tag in reversed(list(self.images.values())):
            run("docker", "image", "rm", tag)
        self.result["cleaned"] = True
