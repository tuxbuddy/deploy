#!/usr/bin/env python3
"""Protect only the Bound PV of this StatefulSet against accidental PVC deletion."""
import json
import subprocess

k = ["kubectl", "--context=prod-studio", "--request-timeout=15s"]
server = subprocess.check_output(
    k + ["config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}"], text=True
).strip()
if server != "https://10.10.30.31:6443":
    raise SystemExit("Unexpected cluster endpoint")


def item(kind, name, *extra):
    return json.loads(subprocess.check_output(k + ["get", kind, name, *extra, "-o", "json"]))

claim = item("pvc", "data-clickhouse-0", "-n", "clickhouse")
if claim["status"]["phase"] != "Bound" or claim["spec"]["storageClassName"] != "local-path":
    raise SystemExit("Expected Bound local-path PVC")
volume = item("pv", claim["spec"]["volumeName"])
spec = volume["spec"]
ref = spec["claimRef"]
if (ref["namespace"], ref["name"], ref["uid"]) != ("clickhouse", "data-clickhouse-0", claim["metadata"]["uid"]):
    raise SystemExit("PV points at a different claim")
if spec["capacity"]["storage"] != "500Gi" or not any(
    e["key"] == "kubernetes.io/hostname" and e["operator"] == "In" and e["values"] == ["node33"]
    for term in spec["nodeAffinity"]["required"]["nodeSelectorTerms"] for e in term["matchExpressions"]
):
    raise SystemExit("Unexpected PV capacity or node affinity")
if spec["persistentVolumeReclaimPolicy"] == "Delete":
    patch = [{"op":"test","path":"/spec/claimRef/uid","value":ref["uid"]},
             {"op":"test","path":"/spec/persistentVolumeReclaimPolicy","value":"Delete"},
             {"op":"replace","path":"/spec/persistentVolumeReclaimPolicy","value":"Retain"}]
    subprocess.run(k + ["patch","pv",volume["metadata"]["name"],"--type=json","-p",json.dumps(patch)],check=True)
if item("pv", volume["metadata"]["name"])["spec"]["persistentVolumeReclaimPolicy"] != "Retain":
    raise SystemExit("PV Retain check failed")
print("500Gi PV on node33, reclaim policy Retain")
