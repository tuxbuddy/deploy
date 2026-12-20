"""离线检查 Kustomize 部署差异，无需 kubeconfig 或连接集群。"""
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[2]


def render(path):
    raw = subprocess.check_output(["kubectl", "kustomize", str(ROOT / path)])
    return {(obj["kind"], obj["metadata"]["name"]): obj for obj in yaml.safe_load_all(raw)}


def service(objects):
    dep = objects["Deployment", "manage-service"]
    pod = dep["spec"]["template"]["spec"]
    container = next(c for c in pod["containers"] if c["name"] == "manage-service")
    env = {item["name"]: item for item in container["env"]}
    assert len(env) == len(container["env"]), "重复的环境变量"
    return dep["spec"]["replicas"], pod, container, env


def check():
    base = render("k8s/base")
    replicas, _, _, env = service(base)
    assert replicas == 1 and env["DB_DRIVER"]["value"] == "sqlite"
    assert ("StatefulSet", "manage-postgres") not in base
    assert "AUTH_OIDC_CLIENT_SECRET" not in env

    lab = render("k8s/overlays/k3s43")
    replicas, pod, container, env = service(lab)
    assert replicas == 2
    assert ("StatefulSet", "manage-postgres") in lab
    assert lab["Service", "manage-postgres"]["spec"]["ports"][0]["port"] == 5432
    for name, value in {
        "DB_DRIVER": "postgres", "DB_HOST": "manage-postgres", "DB_PORT": "5432",
        "DB_NAME": "manage", "DB_USER": "manage", "DB_SSL_MODE": "disable",
        "AUTH_COOKIE_ENABLED": "true", "AUTH_OIDC_ENABLED": "true",
        "AUTH_OIDC_ISSUER_URL": "https://zeus.10.60.226.44.nip.io",
        "AUTH_OIDC_PUBLIC_ORIGINS": "https://manage.10.60.226.44.nip.io",
        "AUTH_OIDC_CLIENT_ID": "tuxbuddy-manage", "AUTH_OIDC_LINK_BY_EMAIL": "false",
        "SSL_CERT_FILE": "/etc/zeus-ca/ca.crt",
    }.items():
        assert env[name]["value"] == value, name
    for name, secret, key in [
        ("DB_PASSWORD", "manage-postgres-secret", "POSTGRES_PASSWORD"),
        ("AUTH_JWT_SECRET", "manage-secrets", "AUTH_JWT_SECRET"),
        ("AUTH_OIDC_CLIENT_SECRET", "manage-secrets", "AUTH_OIDC_CLIENT_SECRET"),
    ]:
        assert "value" not in env[name], name
        assert env[name]["valueFrom"]["secretKeyRef"] == {"name": secret, "key": key}, name
    volumes = {v["name"]: v for v in pod["volumes"]}
    assert volumes["zeus-ca"]["configMap"]["name"] == "zeus-ca"
    assert {"name": "zeus-ca", "mountPath": "/etc/zeus-ca", "readOnly": True} in container["volumeMounts"]
    nginx = lab["ConfigMap", "manage-nginx"]["data"]["nginx.conf"]
    assert "proxy_set_header X-Forwarded-Proto $upstream_proto;" in nginx
    assert "proxy_set_header Host $http_host;" in nginx
    print("OK: base SQLite x1, k3s43 PostgreSQL x2 + Zeus OIDC")


if __name__ == "__main__":
    check()
