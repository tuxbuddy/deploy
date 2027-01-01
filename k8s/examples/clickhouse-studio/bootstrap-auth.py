#!/usr/bin/env python3
"""Create the admin secret once. No credentials are written to local files or argv."""
import base64
import hashlib
import json
import secrets
import subprocess

kubectl = ["kubectl", "--context=prod-studio", "--request-timeout=20s", "-n", "clickhouse"]

def read(*args):
    return subprocess.check_output(kubectl + list(args), text=True).strip()

if read("config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}") != "https://10.10.30.31:6443":
    raise SystemExit("Unexpected cluster endpoint")

if read("get", "secret", "clickhouse-auth", "--ignore-not-found", "-o", "name"):
    print("Keeping existing clickhouse-auth")
else:
    password = secrets.token_hex(32)
    data = {"username": "ch_admin", "password": password,
            "password_sha256_hex": hashlib.sha256(password.encode()).hexdigest()}
    obj = {"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "immutable": True,
           "metadata": {"name": "clickhouse-auth", "namespace": "clickhouse",
                        "labels": {"app.kubernetes.io/name": "clickhouse"}},
           "data": {k: base64.b64encode(v.encode()).decode() for k,v in data.items()}}
    result = subprocess.run(kubectl + ["create", "-f", "-"], input=json.dumps(obj),
                            text=True, capture_output=True)
    if result.returncode:
        raise SystemExit("Could not create clickhouse-auth. Check namespace and permissions.")
    print("Created clickhouse-auth")
