"""Disposable two-cluster exercise. See README for dependencies and scope."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import secrets
import tempfile
import time

from lab import Cluster, Control, KIND_NODE, CONTROL, NS, POD, POSTGRES, ROOT, IMAGE, SAMPLER, require, run, wait


def sdk_dir():
    # The archived B08 exercise used a short-name checkout.
    return Path("kubuddy-sdk") if Path("kubuddy-sdk").is_dir() else Path("ku-sdk")


def owner(item, kind):
    refs = [x for x in item["metadata"]["ownerReferences"] if x.get("controller")]
    require(len(refs) == 1 and refs[0]["kind"] == kind and refs[0]["apiVersion"] == "apps/v1" and
            refs[0]["name"] == ("panel-rs" if kind == "ReplicaSet" else ROOT), "ambiguous controller")
    return refs[0]["uid"]


def truth(c):
    """Independent Kubernetes API read. Do not pass any UIDs to the SDK."""
    dep = c.get("deployment", ROOT)
    rs = c.get("replicaset", "panel-rs")
    pod = c.get("pod", POD)
    root, replica = dep["metadata"]["uid"], rs["metadata"]["uid"]
    require(owner(pod, "ReplicaSet") == replica and owner(rs, "Deployment") == root, "changed parents")
    node = pod["spec"]["nodeName"]
    statuses = [v for v in pod["status"]["containerStatuses"] if v["name"] == "app"]
    require(len(statuses) == 1 and statuses[0]["ready"], "container unavailable")
    runtime, container = statuses[0]["containerID"].split("://")
    require(runtime == "containerd" and len(container) == 64, "runtime")
    require(c.get("node", node)["metadata"]["uid"] == c.hosts[node]["node_uid"], "changed node")
    return dict(registration=c.reg, namespace=NS, root_uid=root, replica_set_uid=replica,
                pod=POD, pod_uid=pod["metadata"]["uid"], node=node, container_id=container)


def sample(t):
    node, cid = t["node"], t["container_id"]
    status = json.loads(run("docker", "exec", node, "crictl", "inspect", cid))
    require(status["status"]["id"] == cid, "unexpected CRI ID")
    pid = str(int(status["info"]["pid"]))
    return json.loads(run("docker", "exec", node, SAMPLER, pid))


def read_once(api, c, name, pulse=False):
    # Only cluster readiness is polled. Every scored observer call is made once.
    print("sampling", name, flush=True)
    start = time.time_ns()
    reference = truth(c)
    initial = sample(reference)
    if pulse:
        c.k("exec", POD, "-c", "app", "--", "/fixture", "pulse")
    current = api.observe(c)
    final = sample(reference)
    require(reference == truth(c), "object changed during sample")
    birth = c.get("pod", POD)["metadata"]["creationTimestamp"]
    result = dict(case=name, site=c.site, start_ns=start, end_ns=time.time_ns(), created_at=birth,
                  expected=reference, before=initial, node=final, sdk=current)
    print(name, "observer", bool(current), "throttle delta",
          final["nr_throttled"] - initial["nr_throttled"], flush=True)
    return result


def ready(api, cluster):
    attempts = 0

    def check():
        nonlocal attempts
        attempts += 1
        if attempts in (1, 15, 30):
            truth(cluster)
            pods = json.loads(cluster.k("get", "pods", "-o", "json"))["items"]
            print("warmup", cluster.site, attempts, "pods", len(pods),
                  "running", sum(p["status"]["phase"] == "Running" for p in pods), flush=True)
        row = api.observe(cluster)
        return row and row["root_uid"] == cluster.get("deployment", ROOT)["metadata"]["uid"]

    wait(check, "cache not ready on " + cluster.site, 150)
    return attempts


def exercise(work):
    tag = "tb-b08-" + secrets.token_hex(3)
    a, b = [Cluster(name, work, tag) for name in ("a", "b")]
    api = Control(work, tag)
    report = {"schema": "b08/v1", "source": api.source, "warmup": {}, "cases": [],
              "versions": {"service": CONTROL, "postgres": POSTGRES, "nodes": KIND_NODE,
                           "kind": run("kind", "version"), "sdk": run("git", "-C", sdk_dir(), "rev-parse", "HEAD"),
                           "plugin": run("git", "-C", "manage-plugins", "rev-parse", "HEAD"),
                           "deploy": run("git", "-C", "deploy", "rev-parse", "HEAD")}}
    cases, warmup = report["cases"], report["warmup"]
    with ExitStack() as stack:
        for c in (a, b):
            stack.callback(c.close)
            c.start()
        require(a.anchor != b.anchor, "duplicate cluster anchor")
        stack.callback(api.close)
        api.start()
        for c in (a, b):
            api.register(c)
        require(a.reg != b.reg, "duplicate registration")
        api.allow("a", "b")
        report["sites"] = {c.site: {"anchor": c.anchor, "registration": c.reg, "hosts": c.hosts}
                           for c in (a, b)}
        for c in (a, b):
            warmup[c.site] = ready(api, c)
        cases.append(read_once(api, b, "control"))
        cases.append(read_once(api, a, "pulse", pulse=True))
        cases.append(read_once(api, b, "control-after"))
        # A new Pod under a new ReplicaSet, same Deployment and same node.
        a.replace(a.name + "-worker")
        cases.append(read_once(api, a, "rebuilt"))
        a.replace(a.plane)
        cases.append(read_once(api, a, "rescheduled"))
        # This root is removed immediately after sampling its short-lived Pod.
        b.replace(b.plane)
        cases.append(read_once(api, b, "short"))
        report["short_deleted_ns"] = b.replace(b.plane, root=True)
        warmup["new-root"] = ready(api, b)
        cases.append(read_once(api, b, "new-root"))
        # Deliver the buffered sample only after verifying the old Pod has
        # disappeared and the same names have been reused by a new root.
        report["late"] = {"received_ns": time.time_ns(), "old": cases[-2]["node"], "current": truth(b)}
        report["cross_registration"] = api.observe(a, credential=b.client)
        api.allow("b")
        report["revoked"] = api.observe(a, revoked=True)
        cases.append(read_once(api, b, "still-authorized"))
        api.allow("a", "b")
        cases.append(read_once(api, a, "re-enabled"))
        report["audit"] = {c.site: c.audit() for c in (a, b)}
    report["cleaned"] = True
    return report


def prepare(work):
    for image in (KIND_NODE, CONTROL, POSTGRES):
        print("pull", image.split("@")[0], flush=True)
        run("docker", "pull", image, timeout=240)
    run("bash", sdk_dir() / "go/examples/release-pair/build.sh", work / "client", timeout=480)
    (work / "client/current").rename(work / "current")
    import shutil
    base = Path(__file__).resolve().parent
    module = Path("manage-plugins/ebpf-sensor")
    adapter = module / "cmd/b08-node"
    adapter.mkdir()
    try:
        shutil.copyfile(base / "node/main.go", adapter / "main.go")
        run("go", "-C", module, "build", "-trimpath", "-o", work / "node-sample", "./cmd/b08-node",
            env={"GOWORK": "off", "CGO_ENABLED": "0"}, timeout=360)
    finally:
        (adapter / "main.go").unlink(missing_ok=True)
        adapter.rmdir()
    context = work / "image"
    context.mkdir()
    run("go", "build", "-trimpath", "-o", context / "fixture", base / "fixture/main.go",
        env={"GOWORK": "off", "CGO_ENABLED": "0"}, timeout=180)
    # Only the scratch payload must be executable by the unprivileged UID.
    # Credentials and other binaries retain the operator's private umask.
    (context / "fixture").chmod(0o555)
    (context / "Dockerfile").write_text('FROM scratch\nCOPY fixture /fixture\nENTRYPOINT ["/fixture"]\n')
    run("docker", "build", "--network=none", "-t", IMAGE, context)


if __name__ == "__main__":
    require(os.environ.get("B08_DISPOSABLE") == "yes" and os.uname().machine == "x86_64" and
            os.uname().sysname == "Linux", "fresh x86_64 Linux runner required")
    require(not run("kind", "get", "clusters") and not run("docker", "images", "-q", IMAGE),
            "use a new disposable runner")
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        os.environ["KUBECONFIG"] = str(root / "empty-config")
        try:
            prepare(root)
            data = exercise(root)
            with open("b08.json", "x") as report_file:
                json.dump(data, report_file, indent=2, sort_keys=True)
                report_file.write("\n")
        finally:
            if run("docker", "images", "-q", IMAGE):
                run("docker", "image", "rm", IMAGE)
