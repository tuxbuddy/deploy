# Edge 部署模式（弱网 / 受限资源 / 间歇连接）

> Standalone / Cluster 的机房形态见 [deploy-docker.md](deploy-docker.md) 与 [deploy-k8s.md](deploy-k8s.md)；
> 本文定义与之并列的第三种模式 **Edge**：工厂产线、门店、车机、偏远机房等
> 「网络条件与资源预算和机房完全不同」的场景。本单只做模式定义 + 配置预设 + 文档，不引入新组件。

## 1. 三种部署模式矩阵

| 维度 | Standalone（默认） | Cluster（HA） | **Edge（本文）** |
| --- | --- | --- | --- |
| 适用场景 / 规模 | 个人 / 小规模试点；单机可运维 | 生产 / 企业；多节点可替换 | 边缘站点：产线、门店、车机、偏远机房；单站点 1 台或少量主机 |
| 组件边界 | service + frontend + ai-service + 可选 mysql/clickhouse/agent（compose 默认全起；chart 基线 = service + frontend） | 同 Standalone + 外置关系库 + `replicas ≥ 2` + PDB/反亲和 | **必选** manage-service + manage-agent；**默认裁掉** frontend（控制台）、ai-service、ClickHouse；**允许** 站点本地 MySQL（SQLite 仍是默认） |
| 控制面可达性假设 | 常连（局域网 / 机房内） | 常连（多副本互为高可用） | **间歇 + 仅上行**：常态断线/半连状态下本地继续工作；对中心只保证上行可达（拉更新、上报），不要求中心下行可达本节点 |
| 关系库 | SQLite 默认（单写者） | 必须外置 MySQL/PostgreSQL | SQLite 默认；站点有本地 MySQL 时可换（仍属 Edge，单副本） |
| 指标（ClickHouse） | 可选（`--profile clickhouse` / `clickhouse.enabled`） | 可选 | **排除**：预算不含指标落库，指标仅上行转发或不落库（Helm `mode=edge` + `clickhouse.enabled` 渲染期报错） |
| 控制台 / AI | 默认开 | 默认开 | **默认关**（省内存/带宽/攻击面）；需要时显式打开（`--profile console` / `--set frontend.enabled=true`）；AI 上游在弱网不可达，默认关 |
| 资源预算 | 无上限声明（机房资源） | 按副本数线性扩展 | **有上限声明**（见第 3 节）：内存 ≤ 1 GiB、数据卷 ≤ 10 GiB、常态上行 ≤ 1 Mbps |
| 更新 / 回滚 | git pull + 重建 / helm upgrade | 同左 + 滚动零中断 | **离线包**（`scripts/build-offline-bundle.sh`）+ **仅上行拉取**（窗口期 pull，见第 6 节） |
| 合法性校验 | `replicas > 1` 无外置库 → 渲染期报错 | 同左（组合前置，见 deploy-k8s 第 9 节） | `edge + replicas>1`、`edge + clickhouse`、`控制台关 + ingress 开` → 渲染期报错（见第 5 节） |
| 节点侧配套 | agent 常连注册（[agent-install.md](agent-install.md)） | 同左 | **边缘离线自治**（manage-agent#43，另一仓库）：断线期间任务执行 / 资产本地缓存，恢复后补报 |

模式在 Helm 侧由顶层 `mode` 字段声明（留空按 `replicas` 推断 standalone/cluster，edge 只能显式声明）；
compose 侧由 overlay 文件（`docker/compose.edge.yaml`）表达，不带该文件时默认行为完全不变。

## 2. Edge 组件边界（具体到服务）

| 组件 | Edge 取舍 | 理由 / 打开方式 |
| --- | --- | --- |
| manage-service（控制面） | **必选** | 本地任务调度、agent 注册/心跳；SQLite 默认，单副本 |
| manage-agent（节点 agent） | **必选**（本机受管） | 边缘节点必须受管；compose 用 `--profile edge` 拉起，或按 [agent-install.md](agent-install.md) systemd 装宿主机；集群内 DaemonSet 用 `--set agent.enabled=true`（默认关，见 [deploy-k8s.md](deploy-k8s.md) 第 10 节） |
| manage-frontend（控制台） | **默认裁掉，可选** | 弱网省带宽/内存，运维走中心控制台或 API；`--profile console`（compose）/ `--set frontend.enabled=true`（Helm）打开 |
| ai-service（AI 助手） | **默认裁掉，可选** | LLM 上游在间歇连接下不可达，常驻只会空转；`--profile ai` 打开（Helm chart 本就不含 ai-service） |
| MySQL | **可选（允许）** | 站点有本地 MySQL 时替换 SQLite；仍单副本，不改变 Edge 归属 |
| ClickHouse（指标库） | **排除** | 20Gi 级存储 + 常驻服务与预算冲突；Helm `mode=edge` 下 `clickhouse.enabled=true` 渲染期直接报错 |
| ingress | **默认关** | 边缘站点通常无 ingress controller；且入口后端是控制台，控制台关则入口必须关（渲染期校验） |
| repository-node（远端发布节点） | 按需 | 与模式无关，见 [deploy-docker.md](deploy-docker.md) 第 4 节 |

## 3. 资源预算（上限声明）

Edge 的预设把预算写成**声明值**；哪些能被强制、哪些只是运维约定如下：

| 预算项 | 上限 | 强制方式 |
| --- | --- | --- |
| 容器内存（常驻基线：service + agent） | **≤ 768 MiB**（service 512 MiB + agent 256 MiB） | **可强制**：compose `mem_limit`（`docker/compose.edge.yaml`）；Helm `service.resources.limits.memory: 512Mi` |
| 容器内存（含可选控制台） | **≤ 1 GiB**（再 + console 256 MiB） | 同上（console 打开后按预设的 256m 计入） |
| CPU（含可选控制台） | **≤ 1.5 核** | **可强制**：compose `cpus`；Helm `resources.limits.cpu` |
| 数据卷 / 磁盘 | **≤ 10 GiB**（SQLite + 物料 + 发布树） | Helm `service.storage.size: 10Gi` 声明并由 PVC 执行；compose 侧为运维约定（宿主机卷配额 / 监控告警） |
| 离线安装包体积 | **≤ 5 GiB**（三镜像 tar.gz + chart + agent + 校验和） | 构建期检查约定（`build-offline-bundle.sh` 产物，超预算需裁镜像）；**无 CI 强制** |
| 常态上行带宽 | **≤ 1 Mbps**（心跳批量上报 + 资产/任务增量） | **仅声明**：compose/Helm 无法强制，由站点网关 QoS / 监控执行 |
| 更新期突发上行 | ≤ 离线包 / 镜像层大小（GB 级，仅更新窗口） | 同上；建议限速窗口（见第 6 节） |

> 诚实声明：表中「仅声明」两项（磁盘配额的 compose 侧、带宽、离线包体积）没有 CI 或运行时强制，
> 是给部署方的运维约定；内存/CPU 由 compose 与 k8s limits 真正执行。

## 4. 可运行的 Edge 预设

### 4.1 compose overlay：`docker/compose.edge.yaml`

与 observability 档同一思路——**默认行为不变**，显式带上 overlay 才进入 Edge：

```bash
cd docker
cp .env.example .env        # 三项密钥必填（同基线）
docker compose -f compose.yaml -f compose.edge.yaml --profile edge up -d
```

- 起来的服务：**manage-service + manage-agent**（`mem_limit` / `cpus` 按第 3 节预算注入）；
- 控制台 / AI 挂在 `console` / `ai` profile 上，不激活不起：确需时追加 `--profile console`（或 `--profile ai`）；
- `mysql` 仍是原有可选 profile（`--profile mysql` + `.env` 改 `DB_*`），Edge 允许；
- 不带 `--profile edge` 时 agent 也不起（与 observability 档语义一致）；
- eBPF 观测档可与 Edge 叠加：`--profile edge --profile observability`（能力面见 deploy-docker 第 8 节）。

单独追加 `--profile console` 即可使用控制台，不需要 AI 服务或模型。需要诊断功能时，在 `.env` 填写 `AI_SERVICE_BASE_URL=http://ai-service:18000` 和模型参数，使用以下命令。额外的 AI 容器会占用第 3 节基线以外的资源。

```bash
docker compose -f compose.yaml -f compose.edge.yaml --profile edge --profile console --profile ai up -d
```

Edge 通过 `/api/v2/ai/` 请求 Manage。旧的 `/ai/` 直连路径始终返回 503。若站点已有可信的内部 AI 服务，也可把 `AI_SERVICE_BASE_URL` 指向该服务并省略 `--profile ai`。

### 4.2 Helm values 预设：`k8s/manage/values-edge.yaml`

```bash
./scripts/sync-k8s-configs.sh
helm install manage ./k8s/manage -n manage --create-namespace \
  -f k8s/manage/values-edge.yaml -f my-values.yaml   # secrets 三项仍必填
```

预设内容：`mode: edge`、`replicas: 1`、service 内存 limits 512Mi（requests 128Mi）、
数据卷 10Gi、`frontend.enabled: false`、`ingress.enabled: false`、`clickhouse.enabled: false`。
与 compose 预设同一套边界与预算；不带该文件时 chart 行为不变。

## 5. 渲染期校验（模式组合合法性）

与 standalone/cluster 的「SQLite + 多副本」校验（deploy-k8s 第 9 节）**同一套风格**，
定义在 `k8s/manage/templates/_helpers.tpl`（`manage.mode` / `manage.validateMode`），
非法组合 `helm template` / `helm install` 直接报错：

| 组合 | 结果 | 报错要点 |
| --- | --- | --- |
| `mode=edge` + `service.replicas > 1` | **拒绝** | Edge 单副本单写者，多副本属 cluster 模式 |
| `mode=edge` + `clickhouse.enabled=true` | **拒绝** | Edge 预算不含指标落库 |
| `frontend.enabled=false` + `ingress.enabled=true` | **拒绝** | 入口后端是控制台 Service，控制台关则入口必须关 |
| 未知 `mode` 取值 | **拒绝** | 只支持 standalone / cluster / edge |
| `replicas > 1` 且无外置关系库（mode 留空或 cluster） | **拒绝**（既有校验） | SQLite 单写者，见 deploy-k8s 第 9 节 |

CI（`.github/workflows/ci.yaml`）对以上正反例都有渲染断言：`lint-chart` 跑 edge 正渲染 + 反例，
`validate-compose` 跑 overlay 的 `docker compose config` 断言。

## 6. Edge 下的更新与回滚

两条互补路径（对应「间歇连接」与「仅上行」两种可达性）：

### 6.1 离线包（断线期间 / 现场介质）

```bash
./scripts/build-offline-bundle.sh --tag v1.2.3    # 见 --help：镜像 tar + chart + agent + 校验和
# 产物 dist/offline-bundle-<tag>/：images/*.tar.gz、install-offline.sh、verify.sh、sha256sums.txt
```

- 拷贝到站点（U 盘 / 捎带）→ `./verify.sh` 校验 → `install-offline.sh`：`docker load` → 写 `.env` → `compose up` → `/health`；
- **离线包内含 compose 文件**（`docker/compose.yaml` 原样携带）：要 Edge 形态，把本仓 `docker/compose.edge.yaml` 一并带上，按第 4.1 节命令启动；
- 回滚 = 重放**上一版**离线包（同卷重建；数据库 schema 迁移不可自动回退，只回退程序版本——与 deploy-docker 升级注记一致）。

### 6.2 仅上行拉取（有窗口时）

- 版本单一事实源 [release.yaml](https://github.com/tuxbuddy/deploy/blob/main/release.yaml)（`scripts/check-release-consistency.py` 防漂移，chart 发版走 `chart-v*` tag → OCI，见 [release.md](release.md)）；
- 更新窗口打开时：`docker pull` 新镜像 tag → `docker compose ... up -d` 重建（同卷）；Helm 侧改 `image.*Tag` → `helm upgrade`（回滚用 `helm history` / `helm rollback`，见 deploy-k8s 第 5 节）；
- 带宽敏感时给 pull 限速（`daemon.json` 的 `max-concurrent-downloads` / 网关 QoS），或干脆等离线包。

### 6.3 断线期间怎么工作（节点侧配套）

本仓只解决「控制面在边缘怎么部署」；**断线期间的离线自治**（任务继续执行、资产/事件本地缓存、
恢复连接后补报）在节点侧实现：tuxbuddy/**manage-agent#43**（边缘离线自治，独立仓库，另行演进）。
两者合起来才是「边缘可用」的完整答案：本文 = 站点侧形态与预算，#43 = 节点侧断线行为。

## 7. 已知取舍（诚实声明）

- 预算表中带宽、离线包体积、compose 侧磁盘是**声明值**，无 CI/运行时强制（第 3 节已标注）；
- Edge 单副本意味着站点控制面本身无高可用——坏了等恢复或重装（离线包路径），这是资源约束下的显式取舍；
- 指标不落库后，中心侧看不到该站点的历史指标曲线（仅上行转发的实时数据除外）；
- compose overlay 关掉控制台后，站点本地没有 Web UI，只能 API / 中心控制台运维；
- Helm chart 不含 ai-service（本来就没有），AI 的 Edge 取舍只体现在 compose 预设。
