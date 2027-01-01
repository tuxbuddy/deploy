#!/usr/bin/env python3
"""Provision TuxBuddy's own database, login and Secret without writing passwords to disk."""
import base64
import hashlib
import json
from pathlib import Path
import secrets
import subprocess
import sys

K = ["kubectl", "--context=prod-studio", "--request-timeout=20s", "-n", "buddy"]
QUERY = Path(__file__).resolve().parent.parent / "query.sh"
LOGIN = "tuxbuddy_svc"
SECRET = "tuxbuddy-clickhouse"
DB = "tuxbuddy"


def kubectl(*args):
    return subprocess.check_output(K + list(args), text=True).strip()


def admin(sql):
    call = subprocess.run([str(QUERY)], input=sql + "\n", text=True, capture_output=True)
    if call.returncode:
        # Don't print DDL or hashes, including in errors from the client.
        import re
        code = re.search(r"Code: (\d+)", call.stderr)
        sys.exit("ClickHouse provisioning failed, error code " +
                 (code.group(1) if code else str(call.returncode)))
    return call.stdout.strip()


if kubectl("config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}") != "https://10.10.30.31:6443":
    sys.exit("Unexpected cluster endpoint")
kubectl("get", "deploy", "manage-service", "-o", "name")
existing = kubectl("get", "secret", SECRET, "--ignore-not-found", "-o", "json")
has_login = admin(f"SELECT count() FROM system.users WHERE name='{LOGIN}'") == "1"
if existing:
    obj = json.loads(existing)
    if (obj["metadata"]["labels"].get("app.kubernetes.io/part-of") != "tuxbuddy"
            or base64.b64decode(obj["data"]["username"]).decode() != LOGIN):
        sys.exit("Existing Secret is not managed by this installation")
    password = base64.b64decode(obj["data"]["password"]).decode()
    print("Keeping the existing application Secret")
else:
    if has_login or admin(f"SELECT count() FROM system.databases WHERE name='{DB}'") != "0":
        sys.exit("Unexpected existing account or database. Credentials were not replaced.")
    password = secrets.token_hex(32)
    obj = {"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "immutable": True,
           "metadata": {"name": SECRET, "namespace": "buddy",
                        "labels": {"app.kubernetes.io/part-of": "tuxbuddy",
                                   "app.kubernetes.io/name": "manage-service"}},
           "data": {k: base64.b64encode(v.encode()).decode() for k, v in
                    {"username": LOGIN, "password": password}.items()}}
    result = subprocess.run(K + ["create", "-f", "-"], input=json.dumps(obj),
                            text=True, capture_output=True)
    if result.returncode:
        sys.exit("Could not create buddy/tuxbuddy-clickhouse")
    print("Created the application Secret")
if not has_login:
    digest = hashlib.sha256(password.encode()).hexdigest()
    admin(f"CREATE USER {LOGIN} IDENTIFIED WITH sha256_hash BY '{digest}'")
    print("Created dedicated SQL user")
admin(f"CREATE DATABASE IF NOT EXISTS {DB}")
# The v0.4.2 stores issue CREATE ... IF NOT EXISTS at every process start.
admin(f"GRANT CREATE DATABASE, CREATE TABLE, CREATE VIEW, SELECT, INSERT, "
      f"ALTER TTL, ALTER MATERIALIZE TTL ON {DB}.* TO {LOGIN}")
print(admin(f"SHOW GRANTS FOR {LOGIN}"))
