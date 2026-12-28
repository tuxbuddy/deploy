"""One run per layout. Durations below use one monotonic millisecond clock."""
import argparse
import json
import os
from pathlib import Path
import tempfile
import threading
import time

from api import Client, ready
from cluster import Lab, require, sha


def clock():
    return time.monotonic_ns() // 1_000_000


def wait_for(check, seconds, why):
    deadline = clock() + 1000 * seconds
    while not check():
        require(clock() < deadline, why)
        time.sleep(1)
    return clock()


def rows_ok(checks):
    return all(checks[name]["matches"] for name in ("artifact", "attachment", "repomd", "primary", "payload"))


class Monitor:
    def __init__(self, client, proof, rows):
        self.client, self.proof, self.rows = client, proof, rows
        self.end = threading.Event()
        self.worker = threading.Thread(target=self.run, daemon=True)

    def run(self):
        while not self.end.is_set():
            start = clock()
            result = self.client.probe(self.proof)
            self.rows.append([start, clock(), result])
            self.end.wait(.5)

    def __enter__(self):
        self.worker.start()
        wait_for(lambda: len(self.rows) >= 4 and all(r[2] == 200 for r in self.rows[-4:]), 25, "initial traffic")
        return self

    def __exit__(self, *_):
        self.end.set()
        self.worker.join(4)
        require(not self.worker.is_alive(), "observer did not stop")

    def stable(self, after):
        return wait_for(lambda: len(self.rows) >= 6 and self.rows[-6][0] >= after
                        and all(r[2] == 200 for r in self.rows[-6:]), 60, "history not consistently available")


def sql(lab, db, statement):
    return lab.k("exec", db, "--", "psql", "-v", "ON_ERROR_STOP=1", "-qAt", "-U", "bench", "-d", "bench",
                 "-c", statement).decode().strip()


def cache(lab, name, *args):
    return lab.k("exec", name, "--", "redis-cli", "--raw", *args).decode().strip()


def seed(lab, result):
    lab.state(True)
    shared = lab.layout == "shared"
    first = lab.claim("shared" if shared else "data-a", lab.nodes[0], shared)
    peer = first if shared else lab.claim("data-b", lab.nodes[1])
    lab.app("writer", first)
    lab.app("peer", peer)
    clients = {k: Client(v) for k, v in lab.bases.items()}
    for client in clients.values():
        ready(client, lab.password)
    a, b = clients["writer"], clients["peer"]
    project = int(a.api("/projects", dict(name="c02-lab"))["project"]["id"])
    agent = a.register(project)
    result["history"] = a.task(project, agent, "base")
    # Unconfigured v1 sessions are read-only. Seed only a legacy session header,
    # then write/read its attachment through the candidate's real HTTP handlers.
    session = int(sql(lab, "db-first", """INSERT INTO ai_sessions(user_id,project_id,title,created_at,updated_at)
        SELECT id,0,'local fixture',now(),now() FROM users WHERE username='admin' RETURNING id"""))
    result["versions"] = dict(postgres=sql(lab, "db-first", "SHOW server_version"),
        redis=next(s.split(":")[1] for s in cache(lab, "cache-first", "INFO", "server").splitlines()
                   if s.startswith("redis_version:")))
    refs = result["objects"] = a.files(project, session, corrected="source_test" in result)
    manifest = sql(lab, "db-first", "SELECT manifest_sha256 FROM repository_revisions")
    require(len(manifest) == 64, "no unique revision metadata")
    result["revision"] = manifest
    checks = result["file_checks"] = dict(writer=a.read_files(refs), peer=b.read_files(refs))
    require(rows_ok(checks["writer"]), "writer could not read original files")
    require(b.probe(result["history"]) == 200, "peer cannot read history")
    print("cross-replica matches", sum(int(v["matches"]) for v in checks["peer"].values()), "of", len(refs), flush=True)
    at = clock()
    backup = lab.k("exec", "writer", "--", "tar", "-C", "/data", "-czf", "-", ".")
    result["file_backup"] = dict(start=at, end=clock(), size=len(backup), sha256=sha(backup))
    require(len(backup) > 256, "empty file backup")
    b.agent_token = a.agent_token
    return clients, peer, backup, project, agent


def app_fault(lab, result, clients, peer, backup, watch):
    b = clients["peer"]
    refs = result["objects"]
    checks = result["file_checks"]
    print("interrupt writer worker, wait for endpoint withdrawal", flush=True)
    app = result["application"] = lab.cut(0, clock)

    def removed():
        endpoints = lab.get("endpoints", "pool")
        active = [v["targetRef"]["name"] for group in endpoints.get("subsets", []) for v in group.get("addresses", [])]
        status = lab.get("node", lab.nodes[0])["status"]["conditions"]
        return active == ["peer"] and any(r["type"] == "Ready" and r["status"] != "True" for r in status)

    app["withdrawn"] = wait_for(removed, 145, "failed node still serving")
    app["history_stable"] = watch.stable(app["withdrawn"])
    checks["after_cut"] = b.read_files(refs)
    lab.check_down(0)
    if lab.layout == "local":
        # Never overwrite the existing peer volume. Rehydrate a new, empty local PV.
        print("restore offline file copy into a third PVC", flush=True)
        app["file_restore_begin"] = clock()
        peer = lab.claim("data-repaired", lab.nodes[1])
        lab.pod("recover", lab.nodes[1], "base", dict(role="restore"), "/data", peer,
                command=["sh", "-ec", "sleep 300"],
                securityContext=dict(runAsUser=os.getuid(), runAsGroup=os.getgid(), runAsNonRoot=True))
        require(not lab.k("exec", "recover", "--", "ls", "-A", "/data").strip(), "restore requires empty volume")
        lab.k("exec", "-i", "recover", "--", "tar", "-xzf", "-", "-C", "/data", data=backup)
        app["file_restore_end"] = clock()
        lab.k("delete", "pod", "recover", "peer", "--wait=true", "--timeout=70s")
        lab.app("peer", peer)
        ready(b, lab.password)
    checks["after_file_recovery"] = b.read_files(refs)
    require(rows_ok(checks["after_file_recovery"]), "files failed to recover")
    app["files_verified"] = clock()
    app["traffic_verified"] = watch.stable(app["files_verified"])
    lab.check_down(0)
    return peer


def restore_state(lab, result, clients, peer, project, agent, watch):
    b = clients["peer"]
    db = result["database"] = dict(cycle_ms=60_000, snapshots=[])
    print("two independent PostgreSQL backups on a 60s schedule", flush=True)
    for seq in range(2):
        if seq:
            b.task(project, agent, "between")
            time.sleep(max(0, (db["snapshots"][0]["start"] + db["cycle_ms"] - clock()) / 1000))
        start = clock()
        image = lab.k("exec", "db-first", "--", "pg_dump", "-U", "bench", "--no-owner", "--no-acl", "-Fc", "bench")
        require(image.startswith(b"PGDMP"), "missing pg_dump header")
        db["snapshots"].append(dict(start=start, end=clock(), size=len(image), sha256=sha(image)))
    db["late"] = b.task(project, agent, "after-backup")
    db["last_write"] = clock()
    require(cache(lab, "cache-first", "SET", "c02-sentinel", "before") == "OK"
            and cache(lab, "cache-first", "GET", "c02-sentinel") == "before", "cache marker not stored")
    db["before"] = task_rows(lab, "db-first")
    time.sleep(8)
    print("interrupt PostgreSQL and Redis worker", flush=True)
    db.update(lab.cut(2, clock))
    # Never place the standby endpoints in service until restore has completed.
    lab.state(False)
    db["new_state_ready"] = clock()
    require(sql(lab, "db-new", "SELECT count(*) FROM pg_tables WHERE schemaname='public'") == "0", "nonempty DB")
    require(cache(lab, "cache-new", "PING") == "PONG"
            and cache(lab, "cache-new", "EXISTS", "c02-sentinel") == "0", "expected an empty cache")
    db["cold_cache"] = clock()
    require(cache(lab, "cache-new", "SET", "c02-sentinel", "rebuilt") == "OK"
            and cache(lab, "cache-new", "GET", "c02-sentinel") == "rebuilt", "cache unavailable")
    db["cache_rw"] = clock()
    db["restore_begin"] = clock()
    lab.k("exec", "-i", "db-new", "--", "pg_restore", "-U", "bench", "--no-owner", "--no-acl",
          "--exit-on-error", "--single-transaction", "--dbname", "bench", data=image)
    db["restore_end"] = clock()
    db["restored"] = task_rows(lab, "db-new")
    require(sql(lab, "db-new", "SELECT manifest_sha256 FROM repository_revisions") == result["revision"],
            "revision missing after pg_restore")
    db["sql_verified"] = clock()
    for k in ("db", "cache"):
        lab.k("patch", "service", k, "--type=merge", "-p", '{"spec":{"selector":{"generation":"new"}}}')
    db["rerouted"] = clock()
    # Fence the old connections and measure a deliberate reconnect on the survivor.
    lab.k("delete", "pod", "peer", "--wait=true", "--timeout=60s")
    lab.app("peer", peer)
    ready(b, lab.password)
    db["app_login"] = clock()
    require(b.probe(result["history"]) == 200, "old target not identical")
    db["history_stable"] = watch.stable(db["app_login"])
    db["late_http"] = b.probe(db["late"])
    result["file_checks"]["after_database"] = b.read_files(result["objects"])
    require(rows_ok(result["file_checks"]["after_database"]), "files unreadable after state recovery")
    db["new"] = b.task(project, agent, "fresh")
    db["final"] = task_rows(lab, "db-new")
    db["business_verified"] = clock()
    db["final_traffic"] = watch.stable(db["business_verified"])
    lab.check_down(0)
    lab.check_down(2)
    db["failed_workers_stayed_off"] = True
    print("business verification complete", flush=True)


def task_rows(lab, db):
    raw = sql(lab, db, """SELECT t.id,t.attempt_id,x.agent_id,x.id,t.status,x.status,x.message
        FROM ops_tasks t JOIN ops_task_targets x ON t.id=x.task_id ORDER BY t.id,x.id""")
    return [line.split("|") for line in raw.splitlines()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("layout", choices=["local", "shared"])
    ap.add_argument("output", type=Path)
    ap.add_argument("--source", type=Path, nargs=2, metavar=("BASE", "FIX"),
                    help="Use a non-release test build from the two pinned local service checkouts")
    args = ap.parse_args()
    os.umask(0o077)
    require(not args.output.exists(), "fresh output required")
    result = dict(layout=args.layout, began_ms=time.time_ns() // 1_000_000, clock="monotonic_ms", traffic=[])
    with tempfile.TemporaryDirectory() as wd:
        lab = Lab(Path(wd), args.layout, result)
        os.environ["KUBECONFIG"] = lab.config
        try:
            lab.prepare(args.source)
            clients, peer, backup, project, agent = seed(lab, result)
            with Monitor(clients["pool"], result["history"], result["traffic"]) as watch:
                peer = app_fault(lab, result, clients, peer, backup, watch)
                restore_state(lab, result, clients, peer, project, agent, watch)
        finally:
            lab.down()
    result["elapsed_ms"] = time.time_ns() // 1_000_000 - result["began_ms"]
    args.output.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
