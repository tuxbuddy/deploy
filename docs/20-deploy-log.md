# 20 环境（prod-home）Manage 套件与 Ark 部署记录

> 20 环境（dev 集群，kubectl context `prod-home`，API `https://10.10.10.20:6443`）上 TuxBuddy 控制面与 Ark 的部署、升级与验收记录。43 环境的记录见 [43-deploy-log.md](43-deploy-log.md)。

## 环境现状

| 项 | 值 |
| --- | --- |
| kubectl context | `prod-home`（`https://10.10.10.20:6443`），7 个节点均为 arm64（rpi4/rpi5/rk3566） |
| 命名空间 | `manage`（Manage 套件）、`ark`（Ark）、`zeus`（统一身份） |
| 控制台入口 | `http://10.10.10.20:30999/`（manage-frontend，NodePort 30999） |
| manage-service | NodePort `30998` → `18080`；`/health` 返回 `{"code":0,...}` |
| ai-service | ClusterIP `ai-service.manage.svc:18000`（前端经 manage-service `/api/v2/ai/*` 代理） |
| Ark 入口 | `https://ark.10.10.10.20.nip.io:30743/`（Traefik NodePort 30743，自签证书由 cert-manager 签发） |
| Zeus issuer | `http://10.10.10.11:30892`；Ark 另配 `ARK_OIDC_TRANSPORT_ORIGIN=https://zeus.10.10.10.20.nip.io` + hostAliases + `SSL_CERT_FILE` |
| 镜像仓库 | Harbor `10.10.10.253:50080/tuxbuddy/*`（HTTP；daemon 已配 insecure-registries） |
| 数据 | manage: SQLite `/data/app.db`（PVC `manage-data`）；Ark: SQLite `/app/data/ark.db`（PVC `ark-data` 2Gi，单副本 Recreate） |
| 部门 / 环境 / 主机 | 1 个部门「20集群」（id 1）、1 个环境 `k3s20`（id 1）、7 台主机（id 1–7） |
| Ark 同步 | `ARK_MANAGE_SOURCE=prod-home`、`ARK_SYNC_INTERVAL=5m`、`ARK_CONTEXT_PROJECTS=1` |
| 归属摘要开关 | manage-service `ARK_CONTEXT_URL=http://ark.ark.svc.cluster.local`、`ARK_CONTEXT_SOURCE=prod-home`；两端 `ARK_CONTEXT_TOKEN` 分别引用各自命名空间的 Secret `ark-context-v1`（键 `token`） |
| Ark OIDC 客户端 | Zeus `sso.clients` 的 `tuxbuddy-ark`（两个 redirect_uri：`https://ark.10.10.10.20.nip.io:30743/api/v1/auth/oidc/callback` 与 `.../logout/callback`）；两端密钥 `ark/ark-oidc` ↔ `zeus/ark-oidc-client` |
| 只读采集账号 | Manage 服务账号 `ark-cmdb`（id 1，read，不设过期），密钥 `ark/ark-manage` |

## 2026-12-21 第一轮：Ark v0.2.0 接入（单部门试运行）

- 镜像：ark `c815e9e` → `tuxbuddy/ark:ark-c815e9e`（`sha256:f10cf362cb6e3a26648ad2c58168e68812d3f6b6621f05ca9d3016fc57378cee`）；manage-service `09b4330`（`sha256:38b877e71b9301d6736407a3ef80e6cb93284158f9077bc9fd5085e6c6f4c7bf`）；manage-frontend `a20a683`（`sha256:c7af263b544bef4a48a352afad4d7a159a50a793273ad767914f5cf897d33ca5`）。
- 结果：保留 7 个主机 ID 与 34 条既有变更，新增 1 个来源环境 `k3s20` 与 7 条环境关系；移除首次绑定映射后重启及下一次定时同步均为 7 条未变化；当前无已确认应用或负责人。
- 升级前快照：本机 `.deploy-20/context-20261221/`（ark-before.db 94208 字节、Deployment JSON、升级后摘要与 patch），未入库。说明见本机 `.deploy-20/ark-README.md`。

## 2026-12-21 第二轮：按批撤回 + 独立 AI 工具

- 代码：ark `35adc5f`（v0.3.0：同步批次与按时间倒序撤回、控制台「撤回本批」、环境改名与人工/同步关系回归测试）；manage-service `be9944c`（biztools 注册 `manage_get_instance_asset_context`、修 `asset_context.go` errcheck）；ai-service `52ecc62`（`ManagerGetAssetContextTool` + 单测 + 风险矩阵）。
- 镜像（linux/arm64，Harbor tag → digest）：
  - ark：`tuxbuddy/ark:ark-35adc5f` → `sha256:755b68a7e7b406e640df902cd880a3b36fe82765811b03ead0745a0d8f6e499c`
  - manage-service：`tuxbuddy/manage-service:ark-be9944c` → `sha256:4c89f962590c93d2f53e2dcb58d4f3f6f21361c6762a5e05dcff1784f4d5122f`
  - ai-service：`tuxbuddy/ai-service:ark-52ecc62` → `sha256:3004fa1c7a6873e6448abeae80c15c12864cf7fedbdebd8dafac971cbeefb829`
- 方式：`kubectl set image` 按 digest 依次滚动 ark / manage-service / ai-service（构建见 [20-env-image-build.md](20-env-image-build.md)）。升级前快照在本机 `.deploy-20/context-20261221-2/`（ark.json、manage-service.json、ai-service.json、ark-before.db 131072 字节、pods-before.txt）。
- 验收（2026-12-21）：
  - 真实 Zeus OIDC：`fuxi_e2e` 与一次性「普通用户」角色账号回调后 `/api/v1/auth/me` 200，登出后 401（临时账号已删）；跨应用会话吊销未验（现网未登记后端登出通知）。
  - 按批撤回：临时环境「验收环境2」承接主机 7 产生批次 #54（added 1 / removed 1）→ 浏览器登录控制台，在「同步主机」弹窗实际点击「撤回本批」→ toast「已撤回同步批次 #54」→ 重开弹窗显示「已于 14:12:24 撤回」且无按钮；`POST /api/v1/sync/batches/54/revert` 200，关系恢复 `managed → k3s20`。第二轮另一次移动（跨部门）产生的批次 #2 以 API 撤回并验证重复撤回 409 `batch_none`。
  - 第二部门 + 普通成员越权矩阵：项目详情/实例列表 403、归属单查与批查 404、混合批查只返回可见项；移动主机立即 `restricted`，同步后 `linked`（无旧项目应用与变更摘要）；移回恢复。临时部门/账号/环境/应用已清理（Ark 中临时 CI 置 `retired`）。
  - 断开 Ark（缩容至 0）：归属摘要 `unavailable`，主机详情/清单/总览/指标/告警/运维任务均 200；恢复后 `linked` 且同步时间刷新。
  - 关闭开关（移除 `ARK_CONTEXT_URL` 并重启 manage-service）：返回 `disabled`；Ark 仍缩容时亦为 `disabled`（未发起查询）；恢复后重新 `linked`。
  - 独立 AI 工具：ai-service 镜像内二进制与本地构建一致、启动日志有 manager 工具注册；20 环境未配置 LLM，`/api/v2/ai/tools` 因对话服务降级返回空，工具行为由单测覆盖。
- 终态：三 Deployment 1/1 Running；`ARK_CONTEXT_URL=http://ark.ark.svc.cluster.local`、`ARK_CONTEXT_SOURCE=prod-home`、`ARK_CONTEXT_PROJECTS=1`；主机 7 回到项目 1 环境 1，`asset-context` 为 `linked / k3s20`；批次 #54、#2 均已撤回；Ark 保留退役的临时 CI（id 9/10/11）。
- 证据（本机工作区，未入库）：`.deploy-20/acceptance-20261221/`（step1–step7 JSON、final-state.txt、browser/ 截图与 playwright-run.json）。

## 回滚与排查

- 回滚镜像：把对应 Deployment 的镜像改回升级前快照里的 digest（`kubectl set image deploy/<name> <container>=<repo>@sha256:<旧 digest> -n <ns>`）；第二轮升级前的三份 Deployment JSON 在 `.deploy-20/context-20261221-2/`。
- Ark 数据回滚：恢复 `ark-before.db` 前先缩容停同步（`kubectl scale deploy/ark -n ark --replicas=0`），恢复后确认人工编辑未丢失；第二轮新增的 `sync_batch` / `sync_batch_relation` 属加法迁移。
- manage-service 为 `Recreate` 策略，滚动期间短暂不可用；若恰逢 Ark 同步周期会打一条 `host sync failed error=manage request failed`，下一轮 5 分钟同步恢复。
- 排查命令：`kubectl --context prod-home -n ark get pod,pvc,ingress`、`kubectl --context prod-home -n ark logs deploy/ark --tail=50`、`kubectl --context prod-home -n manage logs deploy/manage-service --tail=50`。
