# Kubernetes 部署（Helm）

用 Helm chart 部署 manage 套件。chart 位于 `k8s/manage/`，默认部署 service、frontend 和 ingress，使用 SQLite。Helm 版按需接入外部 AI 服务。

> [C02 节点恢复演练](https://github.com/tuxbuddy/deploy/issues/28) 中，独立卷对端能读取的文件为 0/5，空卷恢复后 5/5。数据库还原丢失备份后已确认的任务。现有分卷、反亲和与 PDB 不足以承诺跨节点高可用。

> 弱网 / 间歇连接 / 资源受限的 **Edge 模式**（`mode: edge`，values 预设 `k8s/manage/values-edge.yaml`）
> 见 [deploy-edge.md](deploy-edge.md)；本文第 9 节的模式校验含 Edge 组合。

| 组合 | 安装参数 | 对应 compose |
| --- | --- | --- |
| 基线（SQLite） | 默认 | `docker compose up -d` |
| + MySQL 替代 SQLite | `--set mysql.enabled=true` | `--profile mysql` |
| + ClickHouse 指标库 | `--set clickhouse.enabled=true` | `--profile clickhouse` |
| 两者都启用 | 两个开关同时给 | 两个 profile 同时启用 |
| + eBPF 观测档（agent） | `--set agent.enabled=true --set agent.observability.enabled=true` | `--profile observability`（见第 10 节） |
| + 监控栈（Prometheus/Grafana） | `--set monitoring.enabled=true` | `-f compose.monitoring.yaml --profile monitoring`（见第 11 节） |

组件开关打开后自动接线：`DB_*` 指向集群内 MySQL、`CLICKHOUSE_URL` 指向集群内 ClickHouse，无需手工对环境变量。推荐把参数写进 values 文件而不是散落在命令行（可重复、可审计）。

## prod-home 的 HTTPS 入口

[20 环境的 Manage 与 Ark 单点登录](20-zeus-sso.md)提供已有 StatefulSet 的补丁、证书与客户端配置（issue deploy#28 起 manage-service 清单为 StatefulSet）。该环境保留 NodePort 本地登录，使用两个独立的 Zeus 客户端，尚未登记后端登出通知。

## k3s43 离线环境的 Kustomize 配置

43 线上配置已固化到 `k8s/base`：PostgreSQL（`manage-postgres.yaml`）+ Redis + Zeus OIDC + `tuxbuddy-zeus-ca` 卷 + `hostAliases`；`manage-service` 为 2 副本 StatefulSet（issue deploy#28：每副本独立 local-path PVC + 副本 required 反亲和 + PDB，滚动按序替换保持可用数不下降），PG/Redis 均为独立 StatefulSet 且与 service 副本反亲和打散。应用前先运行 `python3 scripts/ci/check-k3s43.py`（需要 kubectl 和 PyYAML，仅在本地渲染）；`k8s/overlays/k3s43` 保留为等价渲染入口（仅引用 base）。

- 两个 manage-service 副本共用 PostgreSQL 和 `manage-secrets/AUTH_JWT_SECRET`。在 `manage` 命名空间准备 `manage-postgres-secret`，其中 `POSTGRES_USER`、`POSTGRES_DB` 均为 `manage`，`POSTGRES_PASSWORD` 为数据库口令。清单不迁移 SQLite 数据，已有环境应先核对数据库及备份。
- 在现有 `manage-secrets` 中提供 `AUTH_OIDC_CLIENT_SECRET`。ConfigMap `tuxbuddy-zeus-ca` 的 `ca.crt` 为 Zeus 的 CA 证书链，只放公有证书（卷挂载到 `/etc/zeus-ca`）；`hostAliases` 将 `zeus.10.60.226.44.nip.io` 指向 `10.60.226.44`。切换前核对现场的对象名、键名、TLS 入口及 DNS。该配置复用现有 HTTPS 入口，不管理 Ingress 或集群路由。
- 前端使用 Cookie 构建。Zeus 客户端 `tuxbuddy-manage` 需登记 `https://manage.10.60.226.44.nip.io` 下的登录和退出回调 `/api/v1/auth/oidc/callback`、`/api/v1/auth/oidc/logout/callback`。仅在 Zeus 可以投递时登记后端通知 `/api/v1/auth/oidc/backchannel-logout`。只有登记的 HTTPS 入口展示 SSO，NodePort 本地口令登录仍可用。
- `manage-service` 为 StatefulSet，每副本独立 PVC（`data-manage-service-0/1`，local-path 20Gi），副本被 required 反亲和拆到不同节点；`/data`（物料/发布树/AI 附件）不再跨副本共享，跨副本一致读需 RWX 共享存储或对象存储（issue deploy#28 建议 1，真机验证待 20 集群演练）。local-path 的 PV 钉在首挂节点，节点故障后对应副本 PVC 无法跨节点迁移，恢复走备份/人工重绑。PostgreSQL 也是单副本。跨节点高可用需另行安排共享存储和数据库容灾。

## 前置要求

- Kubernetes 1.25+，Helm 3.8+（v4 亦可）
- ingress-nginx controller（不用 ingress 见下文）
- 镜像可被集群拉取：推送到镜像仓库，或 `kind load docker-image` / `minikube image load`

```bash
# 构建镜像（与 compose 共用 scripts/build-images.sh）
cd deploy && ./scripts/build-images.sh --push     # REGISTRY/TAG 可覆盖
```

## 1. 准备 values

```bash
cp k8s/manage/values.yaml my-values.yaml
```

必填三项（release 模式强制校验，缺了 Pod 起不来，`helm` 渲染阶段也会直接报错）：

```yaml
secrets:
  authJwtSecret: "<openssl rand -hex 32>"
  adminInitialPassword: "<admin 初始密码>"
  agentRegisterToken: "<agent 注册共享令牌>"
# 启用 mysql 时再加：mysqlRootPassword
```

已有外部 Secret 机制时改用 `existingSecret: <名字>`（键名 `AUTH_JWT_SECRET` / `ADMIN_INITIAL_PASSWORD` / `AGENT_REGISTER_TOKEN` / `MYSQL_ROOT_PASSWORD` / `CLICKHOUSE_PASSWORD`），`secrets.*` 留空即可。

### 控制台内 AI（可选）

Chart 本身不安装 `ai-service`。缺省安装可直接启动控制台。使用已有 AI 服务时，在 values 中填写服务根地址，确认 AI 服务能验证 Manage 的用户 JWT。

```yaml
service:
  extraEnv:
    AI_SERVICE_BASE_URL: http://ai-service:18000
```

当前页面通过 `/api/v2/ai/` 访问 Manage。仅当旧客户端仍需 `/ai/` 且同命名空间已有可解析的 `ai-service:18000` 时，才开启 `frontend.legacyAiProxy=true`。默认旧路径返回 503。Chart 在前端 Pod 模板中记录配置摘要，升级时会滚动重建挂载了 `subPath` 的前端 Pod。

## 2. 安装

```bash
./scripts/sync-k8s-configs.sh   # configs/ 与 nginx/ 同步为 chart 内的配置副本
helm install manage ./k8s/manage -n manage --create-namespace -f my-values.yaml
helm -n manage status manage && kubectl -n manage get pods -w
```

安装完成后 `helm` 会打印访问方式（NOTES）。`release` 名建议就叫 `manage`（资源名前缀，agent 与镜像源 URL 都基于它）。

- service 数据（SQLite、物料、发布树）在 PVC `<release>-data` 上，默认 **1 副本 + Recreate 更新策略**（SQLite 单写者）。多副本（cluster 模式）见 [第 9 节](#_9-ha-cluster-模式-多副本)——外置数据库之前不要横向扩容。
- 所有 PVC 带 `helm.sh/resource-policy: keep`：`helm uninstall` 不会删数据卷。
- 配置修改请改仓库根 `configs/manage-service.yaml` / `nginx/manage-console.conf`，重跑同步脚本后 `helm upgrade`；nginx 上游服务名在模板里按 release 前缀动态替换，任何 release 名都可用。

## 3. 访问

入口行为与 compose 的 Nginx 一致：`/` 控制台、`/api` 控制面、`/repo` 公开镜像源（ingress 或 port-forward）。

```bash
# 本地试跑
kubectl -n manage port-forward svc/manage-frontend 8080:80
# 打开 http://127.0.0.1:8080/manage/
```

生产环境在 values 里填 `ingress.host` 并按需配 `ingress.tls`：

```yaml
ingress:
  host: manage.example.com
  tls:
    - hosts: [manage.example.com]
      secretName: manage-tls
```

### 无 Ingress Controller

`--set ingress.enabled=false` 安装，然后：

```bash
kubectl -n manage patch svc manage-frontend -p '{"spec":{"type":"NodePort"}}'
kubectl -n manage patch svc manage-service  -p '{"spec":{"type":"NodePort"}}'  # 供 agent 直连 18080
```

## 4. Agent 接入

与 compose 部署相同（[agent-install.md](agent-install.md)）：

- 走 ingress/NodePort：`control_plane.base_url` 填 `http://<域名>`（同源反代 `/api`）；
- 集群内已装 manage-agent 的场景直接填 `http://manage-service.manage.svc:18080`。

旧 TCP 和 tRPC 网关已下线。存量节点按[迁移指南](migration.md)升级并切换到 HTTP 接口。

主机文件管理（只读）默认关闭：agent 侧需 `control_plane.enable_file_manager: true`，且读取范围按
`file_root` 落地。裸机 agent 直接填 `file_root: "/"`；容器化 agent 需先把节点根以只读方式挂载进容器
（43 变体为 `/host`，`k8s/base/manage-agent.yaml` 已挂载），再配 `file_root: "/host"`，请求路径仍按
宿主机绝对路径语义传入。chart 的 agent DaemonSet 默认零特权、不挂宿主机根，因此保持
`agent.controlPlane.enableFileManager: false`；确需开启时用 `agent.extraVolumes` / `extraVolumeMounts`
以 `readOnly: true` 挂载节点根，并把 `agent.controlPlane.fileRoot` 设为对应挂载点。
43 的 `k8s/agent-config.template.yaml` 已开启该能力（`enable_file_manager: true` + `file_root: "/host"`）。

## 5. 升级与回滚

```bash
git -C ../manage-service pull --ff-only && git -C ../manage-frontend pull --ff-only && git -C ../manage-agent pull --ff-only
./scripts/build-images.sh --push

# 改 my-values.yaml 里的镜像 tag（推荐用具体版本号；:latest + IfNotPresent 不会重拉）
vim my-values.yaml          # image.serviceTag / image.frontendTag

./scripts/sync-k8s-configs.sh
helm upgrade manage ./k8s/manage -n manage -f my-values.yaml
kubectl -n manage rollout status deploy/manage-service
helm -n manage test manage          # 冒烟：控制面 /health + 控制台首页
```

- 只改配置不动镜像时同样 `helm upgrade`；ConfigMap 更新后 service 容器需重启才重载，`helm upgrade` 不自动重启挂载 ConfigMap 的 Pod，可 `kubectl -n manage rollout restart deploy`。
- **跨「配置严格解码」版本升级前先自检现网 YAML**（manage-service 自 #147、ai-service 自 #29 起，未知键直接拒绝启动）。各环境早先落盘的配置可能还带着旧版静默忽略的历史死键——20 环境实测：manage-service 的 `agent_tcp:` 段、ai-service 的 `auth.token_ttl_hours`，不先删掉新版起不来。把实际挂载的文件过一遍新版加载器：

  ```bash
  kubectl -n manage get cm manage-service-config -o jsonpath='{.data.config\.yaml}' > /tmp/live-service.yaml
  (cd ../manage-service && LIVE_YAML_PATH=/tmp/live-service.yaml GOWORK=off go test ./internal/conf -run TestLiveYAMLStrict)
  kubectl -n manage get cm ai-service-config -o jsonpath='{.data.config\.yaml}' > /tmp/live-ai.yaml
  (cd ../ai-service && LIVE_YAML_PATH=/tmp/live-ai.yaml GOWORK=off go test ./internal/conf -run TestLiveYAMLStrict)
  ```

  报「未知配置键」就按提示删掉对应键段，再 `helm upgrade`；只改 ConfigMap 不影响运行中的旧 Pod。回滚到不认识新键段的旧版本前，同样反向检查一遍。
- 回滚：`helm -n manage history manage` → `helm -n manage rollback manage <版本号>`。先检查历史版本引用的卷名。若涉及数据库变更，先按第 7 节准备对应的数据副本。Helm 只切换资源配置，不恢复数据库。
- 卸载：`helm -n manage uninstall manage`（数据 PVC 按 `resource-policy: keep` 保留，需手动删除）。

## 6. 远程发布节点（repository-node）

与 k8s 无关，仍按 [deploy-docker.md](deploy-docker.md) 第 4 节：repository-node 跑在远端主机上，通过 `-service-url` 指向本集群的 manage-service 地址拉取任务。

## 7. 备份与恢复

### 单副本 SQLite

以下示例针对 Helm 默认前缀 `manage`、数据卷 `manage-data` 和卷根的 `app.db`。外置数据库、Kustomize 多副本和节点本地分卷按实际拓扑单独备份。先核对集群、命名空间、服务挂载与写入方。把 Helm values、Secret、安全配置、前后端镜像摘要和版本另存至受限位置。保留覆盖窗口的告警接收方式。为临时 Pod 的临时存储、本地校验目录和新 PVC 预留足够空间。

在 `deploy` 根目录用 Bash 执行，示例的 `PVC_TOOL_IMAGE` 需指向已验证、带 `sh`、`tar` 和 `sha256sum` 的镜像摘要。进入维护状态后停止所有写入和自动拉起，确认旧 Pod 已退出。读取原卷的临时 Pod 使用只读挂载。每次演练使用新的 Pod 名和 PVC 名。下方 `kubectl create` 在重名时会退出。

```bash
set -euo pipefail
umask 077
kubectl config current-context
kubectl -n manage get deployment/manage-service pvc/manage-data
: "${PVC_TOOL_IMAGE:?请指定已验证的工具镜像}"
work=$(mktemp -d)
echo "本地备份目录 $work"
kubectl -n manage scale deployment/manage-frontend deployment/manage-service --replicas=0
kubectl -n manage wait --for=delete pod --timeout=180s \
  -l app.kubernetes.io/instance=manage,app.kubernetes.io/component=service
kubectl -n manage create -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: manage-snapshot
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: reader
      image: "$PVC_TOOL_IMAGE"
      command: ["sleep", "3600"]
      volumeMounts:
        - {name: data, mountPath: /data, readOnly: true}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: manage-data, readOnly: true}
EOF
kubectl -n manage wait --for=condition=Ready pod/manage-snapshot --timeout=180s
kubectl -n manage exec manage-snapshot -- tar czf /tmp/cold.tgz -C /data .
kubectl -n manage exec manage-snapshot -- sha256sum /tmp/cold.tgz > "$work/source.sha256"
kubectl -n manage cp manage-snapshot:/tmp/cold.tgz "$work/cold.tgz"
python3 scripts/prepare_sqlite_restore.py "$work/cold.tgz" \
  --sha256 "$(awk '{print $1}' "$work/source.sha256")" --output "$work/prepared"
kubectl -n manage delete pod manage-snapshot --wait
```

将已核对的原始归档和摘要分别安全保存至集群外。对照 `prepared/report.json` 与停写前记录。工具在私有目录内读取备份及 WAL，用 SQLite 备份接口生成独立文件并检查完整性、关键表计数和物料文件。仅使用来源可信、完成停写的备份。归档摘要只能验证传输一致性。若实际已切换过卷，下次备份先更新 `claimName`。

### 用新卷试恢复

下面的步骤用于试恢复或回退。已完成升级时先重新停写、留存升级后的数据库与物料，以便核对差量。使用已验证的 `work` 目录、当前集群所需的存储类和足够容量。PVC 由操作者单独管理。只把新卷挂到写入 Pod。

```bash
set -euo pipefail
: "${work:?请指定已核对的备份目录}"
: "${PVC_TOOL_IMAGE:?请指定已验证的工具镜像}"
kubectl -n manage create -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: manage-restored-01
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests: {storage: 20Gi}
---
apiVersion: v1
kind: Pod
metadata:
  name: manage-restore
spec:
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: writer
      image: "$PVC_TOOL_IMAGE"
      command: ["sleep", "3600"]
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: manage-restored-01}
EOF
kubectl -n manage wait --for=condition=Ready pod/manage-restore --timeout=180s
kubectl -n manage cp "$work/prepared" manage-restore:/tmp/prepared
kubectl -n manage cp scripts/stage-sqlite-volume.sh manage-restore:/tmp/stage.sh
seal=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["seal_sha256"])' "$work/prepared/report.json")
kubectl -n manage exec manage-restore -- sh /tmp/stage.sh /tmp/prepared /data "$seal"
kubectl -n manage delete pod manage-restore --wait
```

复制失败、摘要不符、卷非空或解包后任一文件与清单不符时，停止切换。保留原卷，查明原因后用新空卷重试。请勿通过 `kubectl exec -i` 向在线数据库写入备份。

试恢复时在独立命名空间或隔离部署上核对原账号、告警证据、复测记录、物料与旧 Agent，关闭真实通知和自动执行。实际回退时，把**与快照对应的前后端镜像、密钥和配置**写入受保护的 `recovery-values.yaml`，并保存新卷名。先用 `helm template` 确认目标部署实际引用新卷且未尝试创建同名 PVC。选择支持 `service.storage.restoreClaim` 且已与镜像联合验证过的 Chart。

```bash
helm upgrade manage ./k8s/manage -n manage -f recovery-values.yaml \
  --set-string service.storage.restoreClaim=manage-restored-01 \
  --set migrationMode=skip --wait
kubectl -n manage get deployment manage-service \
  -o jsonpath='{.spec.template.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}'
kubectl -n manage get pvc manage-data manage-restored-01
```

Chart 保留原有 PVC 的声明，恢复卷始终由操作者独立管理。后续升级沿用实际卷名。核对两个账号登录、旧证据、复测历史、上报和接收端后再恢复流量。保留原卷及其备份，单独处理快照后新增数据。再次切回原卷前停写并确认程序、配置和该卷的 schema 匹配，再将 `service.storage.restoreClaim` 设为空字符串。

### 其他数据库

MySQL 与 PostgreSQL 使用[一致性备份和空库试恢复](incident-duty.md)。ClickHouse 指标另行备份。上述 SQLite 归档不包含这些数据库。

## 8. values 速查

| 字段 | 默认 | 说明 |
| --- | --- | --- |
| `image.registry` | `ghcr.io/tuxbuddy` | 镜像仓库前缀 |
| `image.serviceTag` / `frontendTag` | `latest` | 升级时改成具体版本号 |
| `imagePullSecrets` | `[]` | 私有仓库凭据 |
| `existingSecret` | `""` | 外部密钥 Secret 名（设置后 chart 不再创建） |
| `secrets.*` | 空 | 三项必填 + mysql/clickhouse 密码 |
| `service.storage.restoreClaim` | 空 | 指定已验证的恢复卷。Chart 保留原 PVC，不管理恢复卷 |
| `service.storage.size` | `20Gi` | SQLite+物料+发布树 PVC |
| `service.replicas` | `1` | 副本数；`>1` 要求外置关系库（渲染期校验），见第 9 节 |
| `service.strategy.*` | 空 | 留空自动：1 副本 Recreate / 多副本 RollingUpdate（maxSurge=1, maxUnavailable=0） |
| `service.podDisruptionBudget.*` | `true` / `1` | 多副本默认建 PDB（仅 replicas>1 时渲染） |
| `service.antiAffinity` | `true` | 多副本注入 preferred 反亲和（仅 replicas>1 时渲染） |
| `service.extraEnv` | `{}` | 追加环境变量 |
| `secrets.oidcClientSecret` | `""` | OIDC 客户端密钥（可选；注入 `AUTH_OIDC_CLIENT_SECRET`；`existingSecret` 方式请在外部 Secret 提供同名键） |
| `service.extraVolumes` / `extraVolumeMounts` | `[]` | 追加卷挂载（如自定义 CA） |
| `ingress.enabled` / `className` / `host` / `tls` | `true` / `nginx` / 空 / `[]` | 入口 |
| `mysql.enabled` / `clickhouse.enabled` | `false` | 可选组件开关（打开后自动接线） |
| `*.storage.className` / `size` | 空 / `20Gi` | 各组件存储 |
| `agent.enabled` / `imageTag` | `false` / `latest` | 可选 manage-agent DaemonSet（默认不在集群内跑 agent） |
| `agent.registerToken` | 空 | 留空回退 `secrets.agentRegisterToken`；都空且 enabled 时渲染期报错 |
| `agent.observability.enabled` | `false` | eBPF 观测档：注入 CAP_BPF/CAP_PERFMON + hostPID + `/sys` 只读（见第 10 节） |
| `agent.observability.sensorEnable` | `false` | 探针本体开关（渲染进插件配置 `enable`，默认关闭） |
| `agent.observability.extraCapabilities` | `[]` | 旧内核（<5.8）显式追加 `CAP_SYS_ADMIN` |
| `agent.nodeSelector` / `tolerations` | 空 | 收敛观测节点（如按内核版本打标） |
| `agent.controlPlane.enableOps` / `allowPluginManagement` | `false` / `false` | 控制面运维与插件管理开关；中继页面下发需同时设为 `true` |
| `agent.controlPlane.enableFileManager` / `fileRoot` | `false` / `"/"` | 只读主机文件管理开关与 agent 内落地根；开启需只读挂载节点根并指向该挂载点（如 `/host`） |
| `agent.pluginsConf.hostPath` / `existingClaim` | `""` / `""` | 可写 `plugins_conf_dir` 持久化（互斥；留空用 emptyDir，Pod 重建回到种子默认） |
| `agent.extraVolumes` / `extraVolumeMounts` | `[]` | 额外卷/挂载（上游镜像已内置 ebpf_sensor，仅特殊场景追加） |
| `monitoring.enabled` | `false` | 可选监控栈（轻量 Prometheus + Grafana，见第 11 节） |
| `monitoring.prometheus.retention` | `15d` | Prometheus TSDB 保留期 |
| `monitoring.grafana.adminPassword` | 空 | 留空回退 Secret 的 `ADMIN_INITIAL_PASSWORD`（控制台 admin 初始口令） |

完整字段见 [k8s/manage/values.yaml](../k8s/manage/values.yaml)（含注释）。

## 9. HA（cluster 模式，多副本）

chart 支持三种运行模式（顶层 `mode` 字段，留空按 `service.replicas` 与数据库配置推断 standalone/cluster；edge 只能显式声明），渲染期校验组合合法性（非法组合 `helm template` 直接报错）：

| 模式 | 组合 | 更新策略 | 适用 |
| --- | --- | --- | --- |
| standalone（默认） | SQLite + `replicas: 1` | Recreate | 个人 / 小规模；升级有秒级中断 |
| cluster | 外置 MySQL/PostgreSQL + `replicas >= 2` | RollingUpdate（零中断） | 生产 / 企业 |
| edge | 显式 `mode: edge`（`-f values-edge.yaml`）+ 单副本 + 无 ClickHouse + 默认无控制台 | Recreate | 弱网 / 间歇连接 / 资源受限的边缘站点，见 [deploy-edge.md](deploy-edge.md) |

### 前置条件（缺一不可）

1. **外置关系库**：`--set mysql.enabled=true`（chart 内建 StatefulSet），或经 `service.extraEnv.DB_DRIVER` 等指向外部 MySQL/PostgreSQL（clickhouse 只是指标库，不能替代关系库）。SQLite 是单写者，多副本直接被渲染期拒绝。
2. **数据库租约 + Fencing**：多副本下进程内 KeyedMutex 不成立，仓库任务需数据库租约 + Fencing Token 防重复执行——依赖 manage-service 仓库的对应改造（tuxbuddy/manage-service#1）**落地后再在生产开启多副本**；chart 侧已放开渲染，但应用侧未落地前多副本仍有任务重复执行风险。
3. **存储外置**：`<release>-data` PVC 是 ReadWriteOnce，多副本跨节点共用需 RWX StorageClass（`service.storage.className` 指向 NFS/CephFS 等），或把物料/附件外置到 S3 等对象存储；否则滚动升级期间新旧 Pod 分属不同节点时挂卷失败。
4. **AI 会话外置**（进行中）：ai-service 的会话/steering 状态外置在 ai-service 仓库单独推进；未完成前 cluster 模式下 AI 会话请配合 ingress 会话保持使用，或仅在副本数=1 时使用 AI 功能。

### 开启方式

```yaml
service:
  replicas: 3
  strategy:            # 留空即自动 RollingUpdate；此处显式写出便于审计
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  podDisruptionBudget:
    enabled: true      # 默认开：节点排水至少保留 1 个副本
    minAvailable: 1
  storage:
    className: nfs-rwx # 多副本需 RWX 存储类（或改用对象存储方案）
```

多副本时 chart 自动注入 preferred 反亲和（尽量打散节点，软约束不阻止小集群同节点兜底），并创建 `PodDisruptionBudget`。

### 行为说明

- `maxSurge: 1` 与 `maxUnavailable: 0` 让新 Pod 就绪后再替换旧 Pod。须另备一个副本的算力、存储挂载与数据库连接。standalone 使用 Recreate 时先停后起。
- 以就绪探针和实际请求检查服务。PDB 约束自愿驱逐。节点故障时，另测评估租约接管、进行中的复测任务、通知与审计。跨节点容灾需核对 Pod 实际位置、卷和数据库的故障域。软反亲和不能保证分散。
- Pod 退出会清空本机缓存。库与物料应独立持久化。多副本写入同一外置库时，按[值班指南](incident-duty.md)设置每进程最大连接数。
- ClickHouse 历史指标需单独备份和试恢复。Agent 恢复上报只能补充仍有原始数据的样本。

## 10. 部署档位：Observability（eBPF 观测）

chart 提供可选的 manage-agent DaemonSet（`agent.enabled`，默认 **false**——多数场景 agent 用 systemd 装在宿主机，见 [agent-install.md](agent-install.md)；43 离线集群的特权 DaemonSet 变体走 `k8s/base/` kustomize 路径，不归本 chart 管）。agent 默认渲染**零特权**（capabilities drop ALL、无 hostPID、无宿主机挂载），CI 里有渲染断言把关：任何档位都不得渲染出 `privileged: true`。

`agent.observability.enabled=true` 才注入内核观测所需的能力与挂载（对应 compose 的 `--profile observability`）：

| 注入项 | 值 | 用途 |
| --- | --- | --- |
| capabilities | `CAP_BPF` + `CAP_PERFMON` | 内核 ≥5.8 的 BPF 系统调用与采样权限 |
| hostPID | `true` | BPF 事件携带宿主机 pid，读 `/proc` 补全进程元数据需同一 pid 命名空间 |
| hostPath | `/sys`（只读） | BTF（`/sys/kernel/btf`）、tracefs、cgroup |

两级安全默认：`observability.enabled` 决定容器**能不能**加载（能力/挂载），`observability.sensorEnable` 决定探针**要不要**加载（渲染进 ebpf-sensor 插件配置的 `enable`，默认 false）。旧内核（<5.8，无 `CAP_BPF` 语义）用 `agent.observability.extraCapabilities: ["CAP_SYS_ADMIN"]` 显式追加，不隐式给。

### 内核兼容范围（各探针的加载与降级）

| 探针 | 内核要求 | BTF | 缺失/不支持时的行为 |
| --- | --- | --- | --- |
| sched（CPU 调度延迟） | ≥4.19 | 不需要 | tracepoint 缺失的子功能自动降级（如 `sched_wakeup_new`） |
| blockio（块 IO 延迟） | ≥4.19（4.19–6.6 布局一致） | 不需要 | 慢 IO 事件阈值可配；配对丢失/限流计数可观测 |
| tcp（重传/RTT/建连） | ≥5.5 | **需要** | doctor 判定 `unsupported` 并给出原因，不影响其他探针 |
| oom（OOM/异常退出） | mark_victim ≥4.19；退出事件 ≥5.5 | 退出事件需要 | 无 BTF 时退出事件降级为仅计数（结构化标注） |
| 事件通道 ringbuf | ≥5.8 | — | <5.8 自动回退 `perf_buffer` |

- 内核是否有 BTF 看 `/sys/kernel/btf/vmlinux` 是否存在；各探针的实际决策以 `ebpf_sensor -doctor` 的结构化 JSON 为准（能力探测 + 每探针 `enabled/quality/transport/reason`），**降级永远显式可见**，不影响 agent 心跳/任务。
- 内核矩阵的加载/降级/卸载证据由 `scripts/ci/ebpf-kernel-matrix.sh`（nightly/manual workflow，QEMU 云镜像：Debian 11/5.10 降级档 + Ubuntu 24.04/6.8 全量档 + Ubuntu 24.04/6.8 arm64 跨架构档 #11，档位定义见 [kernel-matrix-tiers.yaml](../scripts/ci/kernel-matrix-tiers.yaml)）持续产出；首次真实运行结果见 workflow artifact。
- seccomp：较老 container runtime 的默认 seccomp 策略可能拦截 `bpf(2)`——表现为 doctor 报 `bpf_syscall=false`，升级 runtime 或按需调整 seccomp；doctor 会如实报告，不会崩溃。

### 已知边界（诚实声明）

- manage-agent 镜像（#78 起）已内置 ebpf_sensor 插件二进制与默认插件清单（`enable: false` 安全默认）；仍可用 `agent.extraVolumes`/`extraVolumeMounts` 覆盖/追加挂载；
- 非特权 Pod 无法像 43 变体那样 unshare UTS 改名，资产名上报为 Pod 名；
- agent 状态在 emptyDir，Pod 重建即重新注册（观测档可接受；需稳定身份把 agent-data 换成 hostPath）。

### 开启方式

```bash
helm template manage k8s/manage \
  --set secrets.authJwtSecret=... --set secrets.adminInitialPassword=... \
  --set agent.enabled=true --set agent.observability.enabled=true
```

## 11. 监控栈（monitoring.enabled）

`monitoring.enabled=true`（默认 **false**，chart ≥ 0.6.0）时渲染一套**轻量堆叠**
Prometheus + Grafana（Deployment + Service + ConfigMap，不引入任何 CRD——
prometheus-operator / ServiceMonitor 替代路径见 [monitoring.md](monitoring.md) 第 2 节）：

```yaml
monitoring:
  enabled: true
  # grafana: adminPassword: "<单独设口令>"   # 留空回退 Secret 的 ADMIN_INITIAL_PASSWORD
```

```bash
helm upgrade manage ./k8s/manage -n manage -f my-values.yaml
kubectl -n manage port-forward svc/manage-grafana 3000:3000
```

- **抓取**：`<release>-service:18080/metrics`（Service DNS）+ Prometheus 自监控；
  agent Pod 发现以注释态写在 `<release>-prometheus-config` 里——agent 指标面缺省
  只绑 `127.0.0.1:19714`，放开 `metrics.listen` 并限源（manage-agent#51 D2-A）
  前抓取必然失败，放开步骤见 [monitoring.md](monitoring.md)。
- **看板**：`manage-agent.json`（34 面板，兄弟仓原样拷贝）与 `manage-service.json`
  随 chart 携带并 provisioning 导入；来源与指标名出处见 [monitoring.md](monitoring.md)
  「看板来源」。
- **边界**：数据卷为 emptyDir，Pod 重启指标历史清空；生产告警/长期存储外接
  既有监控栈（C 路径），见 [monitoring.md](monitoring.md) 已知边界。

## 12. 统一身份登录（zeus OIDC，可选）

默认关闭。启用步骤：

1. zeus 侧完成 `tuxbuddy-manage` 客户端登记（回调 `/api/v1/auth/oidc/callback`、登出中转 `/api/v1/auth/oidc/logout/callback`）。仅在 Zeus 可安全访问时登记后端通知 `/api/v1/auth/oidc/backchannel-logout`。
2. 编辑仓库根 `configs/manage-service.yaml` 的 `auth.oidc` 段（`enabled: true`、`issuer_url`、`client_id`、`redirect_url`、`post_logout_redirect`），确保 `auth.cookie.enabled: true`；执行 `./scripts/sync-k8s-configs.sh`。
3. values 填 `secrets.oidcClientSecret`（或 `existingSecret` 外部 Secret 提供 `AUTH_OIDC_CLIENT_SECRET`），`helm upgrade manage ./k8s/manage -n manage -f my-values.yaml`，随后 `kubectl -n manage rollout restart deploy/manage-service` 让 ConfigMap/Secret 生效。
4. 访问 `https://<入口>/api/v1/auth/oidc/status` 确认 `enabled=true`；登录页出现「统一身份登录（SSO）」，回调后 URL 不带 token、`/api/v1/auth/me` 可恢复会话。

双应用授权、退出、验收及回退步骤见 [Manage 与 Ark 单点登录](20-zeus-sso.md)。

## 常见问题

- **渲染报「必填」错误**：`secrets.*` 三项没设，或开了 mysql 没给 `secrets.mysqlRootPassword`。
- **渲染报「service.replicas > 1 需要外置关系库」**：SQLite 单写者不支持多副本；先 `--set mysql.enabled=true`（或经 `service.extraEnv.DB_DRIVER` 指向外部库），并核对第 9 节其余前置条件。
- **多副本 Pod Pending（挂卷失败）**：`<release>-data` PVC 是 RWO，第二个副本在其他节点挂不上卷；`service.storage.className` 换 RWX 存储类，见第 9 节前置条件 3。
- **Pod 起不来，日志出现 JWT/密码/令牌校验失败**：密钥值用了开发默认值；release 模式下三类密钥都不能是默认值。
- **ImagePullBackOff**：私有仓库需要 `imagePullSecrets`，或先把镜像 load 进 kind/minikube。
- **upgrade 后配置没生效**：ConfigMap 挂载不会热更新，`kubectl -n manage rollout restart deploy`。
- **升级后镜像没变**：`:latest` + `IfNotPresent` 不重拉；`image.*Tag` 用具体版本号。
- **agent 探针全部 unsupported**：先看 `ebpf_sensor -doctor` 的结构化原因——常见为内核无 BTF（tcp/退出事件不可用，属预期降级）、seccomp 拦截 `bpf(2)`（升级 runtime 或放开）、内核 <5.8 未追加 `CAP_SYS_ADMIN`。内核兼容范围见第 10 节。
- **agent DaemonSet 起不来（能力相关报错）**：节点内核 <5.8 不存在 `CAP_BPF` 能力名；去掉 `agent.observability.enabled`，或改用 `agent.observability.extraCapabilities: ["CAP_SYS_ADMIN"]`。
- **上传 413**：ingress 注解已按 2 GiB 物料上限设置 `proxy-body-size: 2200m`；自建 LB/CDN 需同步调整。
- **AI 回答中断/卡住**：确认 ingress 的 `proxy-buffering: off` 与 `proxy-read-timeout: 600` 注解未被覆盖。
- **存储类**：各 PVC 未指定 storageClassName 时用集群默认；需要指定时填 `*.storage.className`。

## 中继插件与页面下发（r31/r32）

控制台「系统管理 → 中继管理」的「下发」走 `plugin_action configure`：agent 需能**写** `plugins_conf_dir/relay.yaml`（默认 `/opt/manage-agent/plugin-conf`），且该目录已有 relay 插件清单种子、`/opt/manage-agent/plugins/relay/relay` 有二进制，同时 agent 配置需开启 `control_plane.enable_ops: true` 与 `control_plane.allow_plugin_management: true`（均默认关，高危开关显式开启）。完整概念、证书准备、四节点配置与排障见 [中继部署与配置指南](relay.md)。

- **Helm chart（`agent-daemonset.yaml`，已内置可写 plugins_conf_dir）**：agent 配置改挂到 `/etc/manage-agent/config.yaml`（Secret），不再用只读 projected 卷遮蔽整个 `/opt/manage-agent`；chart 为 `/opt/manage-agent/plugin-conf` 提供可写卷（默认 `emptyDir`），并由 `seed-plugin-conf` initContainer 把 ConfigMap 中的默认清单种子（`relay.yaml`、`ebpf_sensor.yml`）复制进去（已存在不覆盖，保留控制台下发/现场修改）。镜像内 `/opt/manage-agent/plugins/relay/relay` 保持可见。开启示例：

  ```yaml
  agent:
    enabled: true
    controlPlane:
      enableOps: true
      allowPluginManagement: true
    pluginsConf:
      # 留空 = emptyDir（Pod 内容器重启保留，Pod 重建回到种子默认）
      # 需要跨 Pod 重建保留控制台下发的 relay.yaml 时二选一：
      hostPath: /opt/manage-agent/plugin-conf   # 每节点宿主机目录
      # existingClaim: my-rwx-pvc               # 已有 PVC；多节点共享需 RWX
  ```

  `agent.pluginsConf.hostPath` 与 `existingClaim` 互斥（同时设置渲染期报错）。默认 `emptyDir` 适合临时/可接受重下发的场景；生产长期节点建议 `hostPath`。Agent 镜像需为已内置 relay 插件的版本（`manage-agent` 当前镜像）；老镜像缺少 `/opt/manage-agent/plugins/relay/relay` 时需先升级镜像。
- **kustomize / 43 变体（`k8s/base/manage-agent.yaml`）**：`/opt/manage-agent` 为宿主机 hostPath（可写）；prepare initContainer 每次启动把镜像 `/usr/local/share/manage-agent/plugins/*` 刷新到宿主机 `/opt/manage-agent/plugins/`，并把 `/usr/local/share/manage-agent/plugin-conf/*` 种子仅首次落到 `/opt/manage-agent/plugin-conf/`（不覆盖现场/控制台下发配置）。`Dockerfile.agent` 镜像已内置全部插件（含 relay 二进制与默认清单）；旧镜像缺少 `/usr/local/share/manage-agent/` 产物时该段自动跳过，需重建镜像。
