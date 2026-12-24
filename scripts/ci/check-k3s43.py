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


def container_image(objects, workload, container=None):
    """按名字取 workload（Deployment/StatefulSet）指定容器镜像，kind 变化时仍可用。"""
    for (kind, name), obj in objects.items():
        if name == workload and kind in ("Deployment", "StatefulSet"):
            containers = obj["spec"]["template"]["spec"]["containers"]
            return next(
                c["image"]
                for c in containers
                if container is None or c["name"] == container
            )
    raise AssertionError(f"清单里找不到 workload：{workload}")


def check_image_consistency(base):
    """import-images.sh 的导入 Pod 候选 / 默认导出与清单镜像一致（issue #47）。"""
    script = (ROOT / "import-images.sh").read_text()
    postgres = container_image(base, "manage-postgres", "postgres")
    redis = container_image(base, "manage-redis", "redis")
    clickhouse = next(
        c["image"]
        for obj in yaml.safe_load_all(
            (ROOT / "k8s/components/clickhouse/clickhouse.yaml").read_text()
        )
        if obj and obj.get("kind") == "StatefulSet"
        for c in obj["spec"]["template"]["spec"]["containers"]
        if c["name"] == "clickhouse"
    )
    # 候选与清单同版本：节点只预置了清单镜像，候选版本更高必然 ErrImageNeverPull 回退
    assert f'"{postgres}"' in script, "NODE_CANDIDATES 缺清单 postgres 镜像：" + postgres
    # 中间件默认导出（MIDDLEWARE=1 缺省开）：三个中间件都是 imagePullPolicy: Never，
    # 节点没预置就起不来，脚本默认清单要跟清单镜像保持一致
    for var, image in [("IMG_REDIS", redis), ("IMG_POSTGRES", postgres), ("IMG_CLICKHOUSE", clickhouse)]:
        assert f'{var}="${{{var}:-{image}}}"' in script, f"import-images.sh 默认导出与清单不一致：{var}≠{image}"


def check_service_dep(dep, pod, container, env, objects):
    assert dep["spec"]["replicas"] == 2
    strategy = dep["spec"]["strategy"]
    assert strategy["type"] == "RollingUpdate", strategy
    assert strategy["rollingUpdate"] == {"maxUnavailable": 0, "maxSurge": 1}, strategy
    assert ("StatefulSet", "manage-postgres") in objects
    assert objects["Service", "manage-postgres"]["spec"]["ports"][0]["port"] == 5432
    for name, value in {
        "DB_DRIVER": "postgres", "DB_HOST": "manage-postgres", "DB_PORT": "5432",
        "DB_NAME": "manage", "DB_USER": "manage", "DB_SSL_MODE": "disable",
        "REDIS_ADDR": "manage-redis:6379", "SSL_CERT_FILE": "/etc/zeus-ca/ca.crt",
        "AI_ATTACHMENT_DIR": "/data/ai-attachments",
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
    assert volumes["zeus-ca"]["configMap"]["name"] == "tuxbuddy-zeus-ca"
    assert {"name": "zeus-ca", "mountPath": "/etc/zeus-ca", "readOnly": True} in container["volumeMounts"]
    aliases = pod.get("hostAliases", [])
    assert any(a.get("ip") == "10.60.226.44" and "zeus.10.60.226.44.nip.io" in a.get("hostnames", [])
               for a in aliases), aliases


def check():
    base = render("k8s/base")
    dep = base["Deployment", "manage-service"]
    replicas, pod, container, env = service(base)
    assert replicas == 2
    check_service_dep(dep, pod, container, env, base)
    cfg = base["ConfigMap", "manage-service-config"]["data"]["config.yaml"]
    assert "enabled: true" in cfg and "issuer_url: https://zeus.10.60.226.44.nip.io" in cfg
    assert "redirect_url: https://manage.10.60.226.44.nip.io/api/v1/auth/oidc/callback" in cfg

    lab = render("k8s/overlays/k3s43")
    dep = lab["Deployment", "manage-service"]
    replicas, pod, container, env = service(lab)
    assert replicas == 2
    check_service_dep(dep, pod, container, env, lab)
    assert dep["spec"]["template"] == base["Deployment", "manage-service"]["spec"]["template"]

    nginx = lab["ConfigMap", "manage-nginx"]["data"]["nginx.conf"]
    assert "proxy_set_header X-Forwarded-Proto $upstream_proto;" in nginx
    assert "proxy_set_header Host $http_host;" in nginx
    check_image_consistency(base)
    print("OK: base/overlay k3s43 PostgreSQL x2 RollingUpdate + Zeus OIDC")


if __name__ == "__main__":
    check()
