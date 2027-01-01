"""离线检查 Kustomize 部署差异，无需 kubeconfig 或连接集群。"""
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[2]


def render(path):
    raw = subprocess.check_output(["kubectl", "kustomize", str(ROOT / path)])
    return {(obj["kind"], obj["metadata"]["name"]): obj for obj in yaml.safe_load_all(raw)}


def service(objects):
    sts = objects["StatefulSet", "manage-service"]
    pod = sts["spec"]["template"]["spec"]
    container = next(c for c in pod["containers"] if c["name"] == "manage-service")
    env = {item["name"]: item for item in container["env"]}
    assert len(env) == len(container["env"]), "重复的环境变量"
    return sts["spec"]["replicas"], pod, container, env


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


def anti_affinity_targets(spec):
    """取 preferred 反亲和指向的组件名集合（matchLabels 单标签，键可为 app.*）。"""
    terms = (spec.get("affinity", {}).get("podAntiAffinity", {})
             .get("preferredDuringSchedulingIgnoredDuringExecution") or [])
    return {
        next(iter(t["podAffinityTerm"]["labelSelector"]["matchLabels"].values()))
        for t in terms
    }


def check_service_dep(sts, pod, container, env, objects):
    assert sts["spec"]["replicas"] == 2
    assert sts["spec"]["serviceName"] == "manage-service-headless"
    # StatefulSet 滚动按序替换，等价原 Deployment maxUnavailable=0 的「可用数不下降」
    assert sts["spec"]["updateStrategy"] == {"type": "RollingUpdate"}, sts["spec"]["updateStrategy"]
    # issue deploy#28：每副本独立 PVC（local-path 20Gi），与其它副本/中间件解耦
    vct = sts["spec"]["volumeClaimTemplates"]
    assert len(vct) == 1 and vct[0]["metadata"]["name"] == "data"
    vct_spec = vct[0]["spec"]
    assert vct_spec["accessModes"] == ["ReadWriteOnce"]
    assert vct_spec["storageClassName"] == "local-path"
    assert vct_spec["resources"]["requests"]["storage"] == "20Gi"
    # issue deploy#28：副本硬打散（43 共 3 可调度节点 / 2 副本），不回退同节点
    required = (pod["affinity"]["podAntiAffinity"]
                ["requiredDuringSchedulingIgnoredDuringExecution"])
    assert any(
        t["labelSelector"]["matchLabels"] == {"app.kubernetes.io/name": "manage-service"}
        and t["topologyKey"] == "kubernetes.io/hostname"
        for t in required
    ), required
    # issue deploy#28 建议 2：PDB 兜住自愿驱逐（排水不打空控制面）
    pdb = objects["PodDisruptionBudget", "manage-service"]
    assert pdb["spec"]["minAvailable"] == 1
    assert ("Service", "manage-service-headless") in objects
    assert ("StatefulSet", "manage-postgres") in objects
    assert objects["Service", "manage-postgres"]["spec"]["ports"][0]["port"] == 5432
    for name, value in {
        "DB_DRIVER": "postgres", "DB_HOST": "manage-postgres-rw", "DB_PORT": "5432",
        "DB_NAME": "manage", "DB_USER": "manage", "DB_SSL_MODE": "disable",
        "REDIS_SENTINEL_ADDRS": "manage-redis-ha-0.manage-redis-headless.manage.svc.cluster.local:26379,"
        "manage-redis-ha-1.manage-redis-headless.manage.svc.cluster.local:26379,"
        "manage-redis-ha-2.manage-redis-headless.manage.svc.cluster.local:26379",
        "REDIS_MASTER_NAME": "manage-redis",
        "SSL_CERT_FILE": "/etc/zeus-ca/ca.crt",
        "AI_ATTACHMENT_DIR": "/data/ai-attachments",
    }.items():
        assert env[name]["value"] == value, name
    assert "REDIS_ADDR" not in env, "Redis 已切 Sentinel，不再配置单点 REDIS_ADDR"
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


def check_workload_spread(base):
    """issue deploy#28：PG/Redis 独立 StatefulSet + 反亲和打散断言。"""
    assert ("StatefulSet", "manage-redis") in base, "manage-redis 应为 StatefulSet"
    redis_pod = base["StatefulSet", "manage-redis"]["spec"]["template"]["spec"]
    assert anti_affinity_targets(redis_pod) == {"manage-postgres", "manage-service"}
    pg_pod = base["StatefulSet", "manage-postgres"]["spec"]["template"]["spec"]
    targets = anti_affinity_targets(pg_pod)
    assert {"manage-service", "manage-redis"} <= targets, targets
    # 旧共享 PVC manage-data 已由 per-replica volumeClaimTemplates 取代
    assert ("PersistentVolumeClaim", "manage-data") not in base, "共享 PVC manage-data 应已移除"


def load_docs(path):
    return [o for o in yaml.safe_load_all((ROOT / path).read_text()) if o]


def required_anti_affinity(spec, label):
    required = (spec.get("affinity", {}).get("podAntiAffinity", {})
                .get("requiredDuringSchedulingIgnoredDuringExecution") or [])
    return any(
        t["labelSelector"]["matchLabels"] == {"app": label}
        and t["topologyKey"] == "kubernetes.io/hostname"
        for t in required
    )


def check_ha_manifests():
    """deploy#28：PG/Redis/ClickHouse 跨节点 HA 清单断言。"""
    # PostgreSQL：CNPG 3 实例流复制，反亲和打散，local-path 每副本 PVC，rw 服务由 operator 生成
    pg = next(o for o in load_docs("k8s/ha/postgres/cnpg-cluster.yaml") if o["kind"] == "Cluster")
    assert pg["apiVersion"] == "postgresql.cnpg.io/v1"
    spec = pg["spec"]
    assert spec["instances"] == 3
    assert spec["imageName"] == "ghcr.io/cloudnative-pg/postgresql:16.4"
    assert spec["storage"]["storageClass"] == "local-path"
    aff = spec["affinity"]
    assert aff["enablePodAntiAffinity"] is True
    assert aff["topologyKey"] == "kubernetes.io/hostname"
    assert aff["podAntiAffinityType"] == "required"
    assert spec["bootstrap"]["initdb"]["secret"]["name"] == "manage-postgres-cnpg"

    # Redis：3 副本 master/replica + Sentinel sidecar
    redis_docs = load_docs("k8s/ha/redis/manage-redis-ha.yaml")
    redis_svc = next(o for o in redis_docs if o["kind"] == "Service" and o["metadata"]["name"] == "manage-redis-headless")
    assert redis_svc["spec"]["clusterIP"] == "None"
    assert redis_svc["spec"].get("publishNotReadyAddresses") is True
    redis_sts = next(o for o in redis_docs if o["kind"] == "StatefulSet")
    assert redis_sts["metadata"]["name"] == "manage-redis-ha"
    assert redis_sts["spec"]["replicas"] == 3
    assert required_anti_affinity(redis_sts["spec"]["template"]["spec"], "manage-redis-ha")
    assert {c["name"] for c in redis_sts["spec"]["template"]["spec"]["containers"]} == {"redis", "sentinel"}

    # ClickHouse：3 副本 ReplicatedMergeTree + 内置 Keeper；业务入口 clickhouse 指向 HA Pod
    ch_docs = load_docs("k8s/ha/clickhouse/clickhouse-ha.yaml")
    ch_sts = next(o for o in ch_docs if o["kind"] == "StatefulSet")
    assert ch_sts["metadata"]["name"] == "clickhouse-ha"
    assert ch_sts["spec"]["replicas"] == 3
    assert ch_sts["spec"]["podManagementPolicy"] == "Parallel"
    assert required_anti_affinity(ch_sts["spec"]["template"]["spec"], "clickhouse-ha")
    ch_containers = {c["name"]: c for c in ch_sts["spec"]["template"]["spec"]["containers"]}
    assert set(ch_containers) == {"clickhouse", "keeper"}
    # Keeper 以 clickhouse(101) 用户运行，避免 Pod 重建后 root 与数据属主 clickhouse 不一致崩溃
    keeper_sc = ch_containers["keeper"].get("securityContext", {})
    assert keeper_sc.get("runAsUser") == 101 and keeper_sc.get("runAsGroup") == 101
    assert keeper_sc.get("runAsNonRoot") is True
    ch_svc = next(o for o in ch_docs if o["kind"] == "Service" and o["metadata"]["name"] == "clickhouse")
    assert ch_svc["spec"]["selector"] == {"app": "clickhouse-ha"}
    ch_cm = next(o for o in ch_docs if o["kind"] == "ConfigMap")
    assert "<remote_servers>" in ch_cm["data"]["ha.xml.tmpl"]
    assert "<keeper_server>" in ch_cm["data"]["keeper.xml.tmpl"]


def check():
    base = render("k8s/base")
    sts = base["StatefulSet", "manage-service"]
    replicas, pod, container, env = service(base)
    assert replicas == 2
    check_service_dep(sts, pod, container, env, base)
    check_workload_spread(base)
    cfg = base["ConfigMap", "manage-service-config"]["data"]["config.yaml"]
    assert "enabled: true" in cfg and "issuer_url: https://zeus.10.60.226.44.nip.io" in cfg
    assert "redirect_url: https://manage.10.60.226.44.nip.io/api/v1/auth/oidc/callback" in cfg

    lab = render("k8s/overlays/k3s43")
    sts = lab["StatefulSet", "manage-service"]
    replicas, pod, container, env = service(lab)
    assert replicas == 2
    check_service_dep(sts, pod, container, env, lab)
    assert sts["spec"]["template"] == base["StatefulSet", "manage-service"]["spec"]["template"]

    nginx = lab["ConfigMap", "manage-nginx"]["data"]["nginx.conf"]
    assert "proxy_set_header X-Forwarded-Proto $upstream_proto;" in nginx
    assert "proxy_set_header Host $http_host;" in nginx
    check_image_consistency(base)
    check_ha_manifests()
    print("OK: base/overlay k3s43 StatefulSet x2 (per-replica PVC + 反亲和 + PDB) + PG/Redis/ClickHouse HA 清单 + Zeus OIDC")


if __name__ == "__main__":
    check()
