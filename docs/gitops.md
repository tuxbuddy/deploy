# GitOps 与 Operator 部署模式（评估结论 + 最小闭环）

对应 issue：tuxbuddy/manage#5（P2）。本文分三部分：阶段一评估（现状边界、GitOps
收益与代价）、决策记录（做/不做）、阶段二最小闭环（Argo CD 参考实现，已落地）。

## 阶段一：现状能力边界

当前四种部署路径及其状态管理方式：

| 路径 | 入口 | 部署状态的真相源 |
| --- | --- | --- |
| Docker Compose（单机控制面） | `docker/compose.yaml` + `.env` | `.env`（本机）+ 人工操作 |
| systemd（agent 节点） | `scripts/install-agent.sh` | 脚本执行时的现场参数 |
| Helm（K8s 控制面） | `k8s/manage` chart，`chart-v*` tag 发布 OCI（`ghcr.io/tuxbuddy/charts`） | chart + `helm history`，但 install/upgrade/rollback 是人工敲命令 |
| Kustomize（43 离线集群） | `k8s/base` + `components/{mysql,clickhouse}` + `overlays/{full,mysql,clickhouse}` | Git 有清单，但 apply 靠人工，没有持续对拍 |

`scripts/sync-k8s-configs.sh` 属于**脚本驱动的状态管理**：它把 `configs/` 与
`nginx/` 同步进 chart，但「集群当前应该是什么样」这个问题，仍然只能靠翻
`helm get values` / 现场清单来回答——没有持续对拍，没有回溯，没有审计。

三条结构性短板（对应 issue 原文）：

1. 部署状态的真相源散落在脚本与人工操作里，无法回溯「集群当前应该是什么样」；
2. 升级与回滚依赖人工执行脚本/命令，缺少声明式收敛；
3. 配置漂移（有人在集群上手改过 Deployment）没有任何机制能发现。

## GitOps 能补上什么

- **漂移检测**：Git 里的声明 与 集群实际状态 持续自动对拍，不一致即
  `OutOfSync`，可接通知渠道告警（人工 kubectl edit、漏提交的 patch 都会被发现）；
- **有记录的回滚**：每次变更 = 一次 Git 提交（走 PR 评审），回滚 = revert 一条
  提交再收敛；Argo 自身保留部署历史（`argocd app history/rollback`），Helm 侧
  另有 `helm history/rollback` 双保险；
- **声明式真相源**：「集群应该是什么样」完整落在 Git，新人接手/事故复盘可回溯。

## GitOps 的代价

- **多一个常驻组件**：Argo CD 自身是 `argocd` 命名空间下的一组工作负载
  （server / repo-server / application-controller / redis / notifications），
  需要升级与运维承诺；
- **凭据管理**：私有 Git 仓库、私有 ghcr（OCI chart 路径）的访问凭据要进 Argo；
- **流程约束**：GitOps 接管后，手工 `helm upgrade` / `kubectl edit` 都会变成
  「漂移」被对拍出来——这是收益也是纪律成本，需要团队约定改东西先改 Git；
- **覆盖范围边界**：GitOps 只管集群内工作负载。agent 节点（systemd）与
  compose 单机路径不在其内，不因引入 GitOps 而改变。

## 决策记录

| 事项 | 决定 | 关键理由 |
| --- | --- | --- |
| GitOps | **做**。Argo CD 作为参考实现（阶段二已落地，见下） | 漂移告警 + 有记录回滚正是当前三条短板的直接解；Argo 对 Helm 与 Kustomize 双原生支持，与本仓两种产物形态都兼容 |
| Operator | **不做**（阶段三搁置，非放弃） | 见下方理由与重新评估触发条件 |

### 为什么选 Argo CD（而不是 Flux）

- **单一 Application 对象**即可表达「一个集群一套清单」的部署，参考清单一个
  YAML 说清楚（`gitops/argocd-application.yaml`）；Flux 要 Kustomization /
  HelmRelease 两个 CR 拼装，参考实现更长；
- **同时原生消费 Helm chart 与 Kustomize**：本仓两种产物都有（chart 供 OCI
  发布与外部用户，`k8s/base`/`overlays` 供 43 离线集群），Git 路径直接吃
  kustomize 树，OCI 路径直接吃发布好的 chart，都不需要胶水；
- **漂移视图与通知生态成熟**：`argocd-notifications` 对 `OutOfSync` 告警开箱可用；
- Flux 完全能做到同样的事（若未来组织统一到 Flux，本仓 Application 的
  source/syncPolicy 语义可平移，不存在沉没成本）；当前组织没有既有 Flux 栈，
  Argo 的应用级视图/历史对运维的门槛更低，故选 Argo CD 作为参考路径。

### 为什么 Operator 明确不做

- Operator 的价值在**有状态域知识的持续自动化**（故障转移、备份编排、版本
  升级编排）。本套件的生命周期管理已被 Helm + GitOps 覆盖：安装/升级/回滚
  （helm history）、配置下发（Git）、漂移收敛（Argo 手动 sync）。当前不存在
  「必须自定义 CRD 才能表达」的运维对象；
- 写一个 manage-operator = 长期维护一个 controller 的承诺（RBAC、CRD 演进、
  reconcile 边界），没有对应收益就是纯负债——避免为做而做；
- **重新评估的触发条件**（满足其一再开单，否则维持不做）：
  1. 出现跨集群多套实例的统一编排需求（Application 覆盖不了的调度域）；
  2. HA（#2）状态外置全部落地后，出现需要领域逻辑的自动故障转移诉求；
  3. 备份/恢复策略需要 CRD 化编排（当前 `backup.sh`/`restore.sh` 已够用）。

### 与 #2（HA）的协同

HA 的前提（数据库外置、存储外置）本身就是 GitOps 化的前提：外置参数落在
chart values 里 = 可评审、可回溯的声明。两者是同一件事的两个阶段，chart
`service.replicas` 等 values 即 HA 的声明式入口（见 [deploy-k8s.md](deploy-k8s.md) 第 9 节）。

## 阶段二：Argo CD 最小闭环（已落地）

原则：**不引入与现有 Helm/Compose 流程冲突的第二套部署入口**。Argo 消费的
就是本仓已有的产物（kustomize 树或 chart），chart 与 compose 不感知 Argo、
不携带任何 Argo CRD。

落地物：

- `gitops/argocd-application.yaml` —— 参考 Application 清单（手动同步 +
  漂移告警注解，Git 路径默认，OCI chart 路径以注释给出）；
- `scripts/ci/drift-check.sh` —— 渲染 → `kubectl diff` 对拍；无可达集群时
  no-op 退出 0（CI 无凭据也能跑通，本机/带凭据环境做真实对拍）；
- `.github/workflows/drift-check.yaml` —— 手动 dispatch 触发的漂移检查 job，
  不在 PR 路径。

### 接入源二选一

| 路径 | source 写法 | 优点 | 代价 | 结论 |
| --- | --- | --- | --- | --- |
| **Git + kustomize（推荐）** | `repoURL: 本仓` + `path: k8s/base` 或 `k8s/overlays/{full,mysql,clickhouse}` | 同仓同流程：改部署 = 提 PR，天然审计；无需给 Argo 配 registry 凭据；43 离线集群的镜像覆写（images: k3s43）就在树里，所见即所得 | 参数面是 kustomize patch，不如 helm values 直观 | **当前组织现实（43 离线 + 私有镜像）用这条** |
| Chart OCI | `repoURL: oci://ghcr.io/tuxbuddy/charts` + `chart: manage`（Argo ≥ 2.9 支持 `oci://`） | 不可变版本化制品；完整 helm values 面 | ghcr 私有 → `argocd-repo-server` 要配 helm OCI 凭据；Argo 对 OCI 支持较新 | 对外/未来路径，清单中以注释块给出 |

两种路径消费的是**同一份部署定义**（chart 由本仓 `k8s/manage` 打包发布，
kustomize 树与 chart 同仓同源），不存在口径分叉。

### 使用

```bash
# 1) 集群装好 Argo CD（官方文档，此处不复制安装步骤）
# 2) 应用参考清单
kubectl apply -f gitops/argocd-application.yaml
argocd app get manage        # 健康/同步状态
argocd app diff manage       # 渲染差异预览
argocd app sync manage       # 手动收敛（syncPolicy 未开 automated）
```

### 漂移告警

- Argo 控制器默认持续对比（约 3 分钟一轮），漂移 → 应用 `OutOfSync`；
- 清单已带 `notifications.argoproj.io/subscribe.on-outofsync.*` 注解位，装好
  argocd-notifications 并填上渠道即可告警；无通知器时，`argocd app list` 的
  Sync Status 列即为人工巡检视图；
- `scripts/ci/drift-check.sh` 提供不依赖 Argo 的兜底对拍（Helm 侧渲染 diff），
  可在任意能连集群的环境手动/定时跑。

### 回滚（都有记录）

- **GitOps 路径**：常规回滚 `git revert` 提交 → `argocd app sync`（审计在
  Git）；紧急回滚 `argocd app history manage` → `argocd app rollback manage <ID>`
  （记录在 Argo 部署历史里，回滚后 Git 仍显示偏差，记得补 revert）；
- **Helm 存量路径**（未接 Argo 的集群）：`helm -n manage history manage` →
  `helm -n manage rollback manage <版本号>`，见 [deploy-k8s.md](deploy-k8s.md) 第 5 节；
- **纪律**：同一个 release 不要同时被 Argo 和手工 `helm upgrade` 管——接手
  Argo 后，对 release 的所有变更走 Git 提交；手工 helm 升级会立即表现为漂移
  并触发告警（这正是设计行为）。

## 验收对照（issue #5）

- [x] 有一份评估结论：GitOps / Operator 各自的收益与代价 + 做/不做的决定（本文「决策记录」节）；
- [x] Git 为真相源：Application 消费本仓 Git 路径；漂移可被检测并告警（Argo 原生对比 + OutOfSync 订阅注解 + drift-check.sh 兜底）；回滚有记录（git revert + argocd history + helm history）；
- [x] 不引入第二套部署入口：Argo 消费既有 chart/kustomize 产物；chart/compose 不加 Argo 相关定义。
