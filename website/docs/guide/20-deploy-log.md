# 20 环境（prod-home）Manage 套件与 Ark 部署记录

> 20 环境（dev 集群，kubectl context `prod-home`，API `https://10.10.10.20:6443`）上 TuxBuddy 控制面与 Ark 的部署、升级与验收记录。43 环境的记录见 [43-deploy-log.md](43-deploy-log.md)。

## 环境现状

| 项 | 值 |
| --- | --- |
| kubectl context | `prod-home`（`https://10.10.10.20:6443`），7 个节点均为 arm64（rpi4/rpi5/rk3566） |
| 命名空间 | `manage`（Manage 套件）、`ark`（Ark）、`zeus`（统一身份） |
| 控制台入口 | [Manage HTTPS](https://manage.10.10.10.20.nip.io:30743/#/manage/login) 支持 Zeus 和本地登录。`http://10.10.10.20:30999/` 保留本地登录 |
| manage-service | NodePort `30998` → `18080`；`/health` 返回 `{"code":0,...}` |
| ai-service | ClusterIP `ai-service.manage.svc:18000`（前端经 manage-service `/api/v2/ai/*` 代理） |
| Ark 入口 | `https://ark.10.10.10.20.nip.io:30743/`（Traefik NodePort 30743，自签证书由 cert-manager 签发） |
| Zeus issuer | `https://zeus.10.10.10.20.nip.io:30743`，两应用都使用 `hostAliases` 和 `SSL_CERT_FILE`。配置见[单点登录手册](20-zeus-sso.md) |
| 镜像仓库 | Harbor `10.10.10.253:50080/tuxbuddy/*`（HTTP；daemon 已配 insecure-registries） |
| 数据 | manage: SQLite `/data/app.db`（PVC `manage-data-64gi`，2026-12-25 时库 8.4 GB；旧 `manage-data` 20Gi 仍在但未挂载）；Ark: SQLite `/app/data/ark.db`（PVC `ark-data` 2Gi，单副本 Recreate） |
| 部门 / 环境 / 主机 | 平台运维部（id 1）下的 `k3s20`（id 1）有 7 台实机。应用研发部（id 3）下的研发联调（id 4）无主机 |
| 节点 Agent | 7 台 `0.5.0`。宿主机使用 `/opt/manage-agent-20`，指标只监听 `127.0.0.1:19720`。见[隔离配置与复查](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/agent-20/README.md) |
| Ark 同步 | `ARK_MANAGE_SOURCE=prod-home`、`ARK_SYNC_INTERVAL=5m`、`ARK_CONTEXT_PROJECTS=1` |
| 归属摘要开关 | manage-service `ARK_CONTEXT_URL=http://ark.ark.svc.cluster.local`、`ARK_CONTEXT_SOURCE=prod-home`；两端 `ARK_CONTEXT_TOKEN` 分别引用各自命名空间的 Secret `ark-context-v1`（键 `token`） |
| Ark 部门授权与退出 | `ARK_AUTHORIZATION=manage`，两侧分别引用所在命名空间的 `ark-access-v1`，键为 `access-token` 和 `logout-key` |
| Manage OIDC 客户端 | `tuxbuddy-manage`，`manage/manage-oidc` ↔ `zeus/manage-oidc-client` |
| Ark OIDC 客户端 | `tuxbuddy-ark`，`ark/ark-oidc` ↔ `zeus/ark-oidc-client` |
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

## 2026-12-22 manage-service 启动迁移超 liveness 窗口（已恢复）

- 现象：manage-service Pod `CrashLoopBackOff`（restart 130+，持续约 9 小时）；日志 `startup migration failed ... acquire migration lock: timeout waiting for migration lock (held by another instance; waited 1m0s, lease TTL 10m0s)`，事件 `liveness probe failed ... connection refused`。
- 根因：manage DB（`/data/app.db`）已涨到约 12.3 GB（`metric_samples` 1559 万行、`instance_plugin_data` 1505 万行）。`MIGRATION_MODE=auto` 每次启动都跑 `RepairData`：`backfillMetricTSUnix` 的 `WHERE ts_unix = 0` COUNT 全表扫描约 48s，`cleanOrphanAgentAssets` 对 `instance_plugin_data` 的 `NOT IN` 清理约 59s，合计超 liveness 窗口（`initialDelaySeconds: 30` + `periodSeconds: 30` × `failureThreshold: 5`，约 2–3 分钟）；进程被 kubelet 杀死后未释放迁移锁（租约 10m），后续实例等 60s 超时退出，形成循环。
- 临时恢复：`kubectl --context prod-home -n manage set env deploy/manage-service MIGRATION_MODE=skip`。该库 schema 已由第二轮部署迁移完成，skip 模式只读 `VerifySchema` 通过，Pod 立即 1/1 Running（当前 20 环境为 `MIGRATION_MODE=skip`）。
- 代码修复（待随镜像发布）：manage-service 将一次性旧数据修复（`cleanOrphanAgentAssets` / `backfillMetricTSUnix`）完成状态记入 `schema_data_repairs`，后续启动直接跳过（当前删除路径已级联清理、新采样行由 `BeforeCreate` 填 `ts_unix`）；deploy 模板（Helm `service-deployment.yaml` 与 `k8s/base/manage-service.yaml`）为 manage-service 增加 `startupProbe`（30×10s），慢迁移期间不被 liveness 杀死。
- 后续：构建并升级 manage-service 镜像后，可保持 `MIGRATION_MODE=skip`（改 schema 时显式迁移）或恢复 `auto`（新版本首次启动会执行一次存量修复并记账）。另需关注 `instance_plugin_data` 长期增长（当前 168h retention 内约 1500 万行，issue #98 已改分批清理）。

## 2026-12-22 启动迁移修复部署（manage-service `4ab1721`）

- 镜像：`tuxbuddy/manage-service:fix-4ab1721` → `sha256:664d1b2d6aad032e555fd9e5e8dd4220ab97b5c3c7523de728564a88afe0da3c`（基于旧镜像 `4c89f962…` 运行时层仅替换 `/app/server`，二进制来自 `4ab1721`）。
- 升级前快照：本机 `.deploy-20/context-20261222/`（manage-service.json 为带 `MIGRATION_MODE=skip` 的旧 Deployment、pods-before.txt）。
- 部署：一次 strategic patch 同时替换镜像、增加 `startupProbe`（30×10s）并把 `MIGRATION_MODE` 由 `skip` 恢复 `auto`；`rollout status` 2m16s 成功（Recreate 期间服务不可用约 2 分钟，01:13:34 Ark 同步记一条 `host sync failed`，下一周期自动恢复）。
- 验证：
  - 首次 auto 启动：`database connected 01:12:50` → `server ready 01:14:50`（约 120s，完成一次性旧数据修复并记账 `schema_data_repairs`）；
  - 删除 Pod 二次启动：`01:15:25.014 database connected` → `01:15:25.541 server ready`（0.53s，Pod ready 7s），一次性修复已跳过；
  - `/health` 200；镜像 digest 与 `startupProbe` 已核对。
- 回滚：把镜像改回 `.deploy-20/context-20261222/manage-service.json` 里的旧 digest `4c89f962…`（当时 `MIGRATION_MODE=skip`）；新版本只新增 `schema_data_repairs` 表（加法）。

## 2026-12-22 首轮双向登录验收（已由下方部门授权与统一退出版本替代）

- 在 `zeus/sso-bootstrap` 和 `zeus/sso` 保留 Ark 客户端，增加 Manage 客户端和 Secret 引用。两个应用共用 HTTPS issuer，各自使用授权码、PKCE S256、回调地址与本站 Cookie。未改动外部 Zeus 源仓。配置与回退步骤见[单点登录手册](20-zeus-sso.md)。
- Manage 增加 `manage-tls`、`manage-console` Ingress 与 `zeus-trust`。保留现有 manage-service `4ab1721`、`MIGRATION_MODE=auto`、启动探针及 PVC。Nginx 保留原始 Host 端口，访问日志去掉查询串和来源页。
- Manage 前端 `zeus-3eedc0f` 以 `sha256:6afec7e2daeb6f306892ccd4e675cab77c5785aad3129e6ae5f629a907481b2b` 上线，上一版本为 `sha256:68e60224826f121922c4ac51310e447813c444f50c0ef0d34541738a19c5a182`。
- Ark `zeus-c15748c` 以 `sha256:f35660e07c56cf54f4c1ac38a7bb940bf7b5dad93e72714abe2d570512edcf6b` 上线，上一版本为 `sha256:755b68a7e7b406e640df902cd880a3b36fe82765811b03ead0745a0d8f6e499c`。启用控制台入口，沿用原有同步与归属配置。
- 浏览器分别从两站开始，每轮一次 Zeus 口令登录，两站身份接口均返回 200。复核了深链、移动端、无部门提示和本地退出。统一退出后发起站返回 401，Zeus 再次要求登录，另一站已建立会话仍有效。内网未登记后端登出通知。
- 本地管理员进入「业务归属」，接口返回 7 台主机，7 台都有环境关系，页面显示 `k3s20`。本地登录不会建立 Zeus 会话。临时身份与自动创建的 Manage 账号已清理。
- 该轮尚未启用 Ark 的部门授权，准入用户可以维护全库。下方版本已改为按 Manage 账号及部门校验。

## 2026-12-22 业务归属页面与分页修正

- 只更新 manage-frontend 到 `zeus-d36b82f`，部署摘要 `sha256:13d4b8d17ed7ad6b03ca9a73f5d9e26724cc07c4933651dd2d7bd5f77a5a6016`。上一版为 `zeus-3eedc0f`，摘要见上节。后端、Ark、Zeus 和数据卷保持原状。
- 业务归属按当前页区分资料待确认、同步待处理和受限或不可用。翻页后向 Manage 查询新页，避免分页器显示第二页却重复加载第一页。通过 51 台模拟主机检查批量归属请求分别只有 50 和 1 个编号。手机端按主机展示明细。
- 本轮验收时共 7 台，均关联环境 `k3s20`。7 台均待确认应用和主机负责人，同步待处理 0 台，受限或不可用 0 台。已在桌面和手机宽度验证筛选、刷新和打开资产摘要。
- 切换时曾短时出现静态文件 404。待入口稳定后，分别通过 HTTP/1.1 和 HTTP/2 逐一核对 128 个控制台文件和 5 个 Ark 文件，均与构建一致。匿名登录检查和 `nginx -t` 通过。

## 2026-12-22 部门授权与统一退出

以下为本次 `linux/arm64` 镜像和 Deployment 修订号。保留存量 PVC、采集、反向摘要、Zeus 客户端及证书配置。密钥准备和回退边界见[接入说明](20-zeus-sso.md)。

| 服务 | Harbor 标签 | 修订号 | 上线摘要 | 上一版摘要 |
| --- | --- | --- | --- | --- |
| manage-service | `access-1cb3342` | 17 | `sha256:9d2ce60382fe24610910c72653d3a07c7fedfcd1f092839813f040eeaac1a551` | `sha256:664d1b2d6aad032e555fd9e5e8dd4220ab97b5c3c7523de728564a88afe0da3c` |
| ark | `access-78d0065` | 12 | `sha256:8d075b6f628271763cc5107e55d0f5dfb58227cde5a08fe68c1cf2578c4c4f0c` | `sha256:f35660e07c56cf54f4c1ac38a7bb940bf7b5dad93e72714abe2d570512edcf6b` |
| manage-frontend | `access-c9448c1` | 11 | `sha256:3b7efb1652cb2b1082e9f696f1824e6926d4dc002d0a85b73eeee17724d2d09a` | `sha256:13d4b8d17ed7ad6b03ca9a73f5d9e26724cc07c4933651dd2d7bd5f77a5a6016` |

- 按表中顺序发布，三个 Deployment 均为 1/1。检查 `nginx -t`，通过 HTTP/1.1 和 HTTP/2 分别比对 215 个控制台文件和 5 个 Ark 文件，与构建一致。
- 临时账号从 Ark 进入，未绑定和已登录但无部门时均不能查阅资产。授予部门 1 成员后可读取 7 台主机，跨部门列表 403、详情 404。部门管理员可打开编辑器，空更新成功，不能操作全库同步。降级、撤销和停用在下一次请求生效。
- 从两站分别统一退出，双方旧 Cookie 访问身份接口均返回 401，Zeus 再次要求登录。独立浏览器和本地口令会话保持有效。临时身份及授权已删除。前后两次 Ark SQLite 完整性校验均通过，11 条资产、7 条关系、115 条变更保持不变。

## 2026-12-22 运行时升级与双部门验收

Manage 后端继续使用 `1cb3342`（修订 17）。Ark 和 Manage 前端按下表依次升级，使用 Harbor `linux/arm64` 镜像摘要。保留已有采集、Zeus 客户端、本地管理员、持久卷和审计历史。

| 服务 | Harbor 标签 | 修订号 | 上线摘要 | 上一版摘要 |
| --- | --- | --- | --- | --- |
| ark | `release-cec2049` | 13 | `sha256:a0e4db331b431016a99ceeaf67df6b4e58e0743b303ff25fac077a4e5b77055e` | `sha256:8d075b6f628271763cc5107e55d0f5dfb58227cde5a08fe68c1cf2578c4c4f0c` |
| manage-frontend | `release-e45a095` | 12 | `sha256:ce2be973773ab0cc03c23b550e9d013d51635ad0c41ed29cc45da6b691bf48a8` | `sha256:3b7efb1652cb2b1082e9f696f1824e6926d4dc002d0a85b73eeee17724d2d09a` |
| manage-frontend | `release-0a7775f` | 13 | `sha256:95dd7c9634e758b1c4567f95693e76a35f8f5456831bacd6cadca9f5773416b1` | `sha256:ce2be973773ab0cc03c23b550e9d013d51635ad0c41ed29cc45da6b691bf48a8` |
| manage-frontend | `release-0ff15c1` | 14 | `sha256:053e1a9db6d3aee3ed9af27ee7774e2d9de8be64b693bd6349865fe910b1978f` | `sha256:95dd7c9634e758b1c4567f95693e76a35f8f5456831bacd6cadca9f5773416b1` |
| manage-frontend | `release-a5b328c` | 15 | `sha256:6e6e4702c1320be97c12b7e16fec8b469c87640431b2ca12371474487843602f` | `sha256:053e1a9db6d3aee3ed9af27ee7774e2d9de8be64b693bd6349865fe910b1978f` |

### 控制台与镜像

- Ark 使用 Alpine 3.25.1，继续以 UID 10001 运行。控制台使用 deploy `0a65219` 中的 Nginx 1.31.11 镜像配方与配置。`manage-nginx` 挂载的 `nginx.conf` 与仓库一致，SHA-256 为 `6e37700a61d49750dfa2d012c56833716e573a290344600d5c338c1d76756074`。
- 前端拆分登录依赖，优化大文件分片准备与聊天历史合并，恢复两个组件测试文件。Chrome 从统一登录切换到本地登录时，所请求的 JS 和 CSS 逐文件 gzip 后合计由 476,641 降至 211,767 字节，减少 55.6%。这是同机对构建产物的比较，未计网络延迟。
- 干净安装后 98 个文件的 769 个前端单测及 15 个浏览器用例通过。镜像中 154 组预压缩文件与原文一致。入口通过 HTTP/1.1 与 HTTP/2 分别比对 212 个控制台文件及 5 个 Ark 文件。抽查 gzip 响应、成功资源长期缓存、缺失资源 404 且 `no-store`，`nginx -t` 和回退补丁的服务端预检通过。
- 修订 14 中，TDesign 与聊天提示组件的循环引用导致生产包打开 AI 页后刷新并留白。修订 15 去掉强制分包，图标本地加载，仓库详情仅在需要时加载分析面板。新增 `npm run test:release`，用真实 `dist` 和离线接口验证诊断、切换部门及仓库详情。修订 14 可稳定复现该错误，修订 15 通过。回退时应避开存在此问题的版本。

### 可复核的业务结果

- 保留原部门编号 1 和 7 台实机，部门改名为平台运维部。新增应用研发部及研发联调环境，不复制主机。`ARK_CONTEXT_PROJECTS=1` 仅允许已有实机的部门使用反向摘要，Ark 部门授权独立生效。
- 新增或复用 3 个演示应用与 3 个演示负责人。平台运维部的 3 台主机关联集群监控，另 4 台关联边缘采集。应用研发部的发布验证关联研发联调环境。应用与负责人均标注「演示」，仅供试用。定时同步后 15 条在用资产、7 条托管关系、20 条人工关系。历史退役资产继续保留。
- 使用四个非全局管理员的 Zeus 身份完成实测。运维管理员在研发部只读。研发管理员不能查询运维主机。运维成员只读，无部门账号查询被拒绝。Manage 桌面和手机均为 7 台已关联，资料待确认、同步待处理、受限或不可用均为 0。
- 从两站分别发起统一退出，另一标签页刷新身份后退出，旧 Cookie 均返回 401，重新进入需在 Zeus 登录。四个演示账号保留供试用，口令仅在本机受限文件中交付。
- 从真实主机进入「带入 AI 诊断」，登录后读取 `/api/v2/ai/models` 返回 200，模型列表为空。用浏览器拦截模型请求并在本机返回模拟流，确认发送前重新读取 Ark 归属，摘要包含环境和应用名，不含联系人。切换到应用研发部后，新消息不携带原主机、告警或会话标识。未调用外部推理服务。

## 2026-12-23 逐台隔离 20 的 Agent

本次保留 Agent `0.5.0`（`639e9c2`）和原有镜像摘要，只调整 20 的工作目录与指标监听。原先 6 台节点同时运行另一套 systemd Agent，写入同一个宿主目录。其中一台已由宿主服务占用 `127.0.0.1:19714`。

- 将各节点自己的身份、插件、清单和运行配置放入 `/opt/manage-agent-20`。每台校验 31 个文件，未复用数据库、队列、缓存和套接字。保留原目录、原配置 Secret 与宿主服务。
- 在 `manage-agent-config-env20` 增加 `metrics.listen`。主容器和 `prepare` 内仍使用 `/opt/manage-agent`，去掉旧目录迁移步骤。部署参数和只读检查见[20 专用示例](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/agent-20/README.md)。
- 使用 `OnDelete` 依次替换 7 个 Pod。每台核对新心跳、核心指标、插件上报、主机身份、归属和原服务后再继续。最后恢复 `RollingUpdate`，`maxUnavailable` 为 1。7 台全部就绪，无新容器重启。
- Manage 的 Agent ID、UUID、注册时间和 Ark 的 CI 主键、应用归属全部保留。Ark 自动同步后，使用只读账号从 Manage 进入 Ark 再返回，确认同一主机、一次登录与统一退出。
- 6 个宿主服务均保留原 PID 和启动时间。原先误连 20 的 4 条插件连接随旧 Pod 退出而断开。旧目录下的套接字路径此前已被 20 占用，宿主服务如需恢复新插件接入，应另行安排维护并先核对该环境身份。未重启宿主服务。

## 2026-12-23 全组件升级最新 main + 标准 OIDC/Back-Channel 退出

- 升级内容：TuxBuddy 五个组件全部升至最新 main（manage-service `705a90a`、manage-frontend `49b5504`、ai-service `85f1157`、ark `18df447`、manage-agent `740eb31`），zeus `sso` 升至 auth-edge `286a968`（`v0.58.0-id-286a968`）以启用标准 RP-Initiated Logout 与内网 back-channel 投递。
- 镜像（linux/arm64，Harbor tag → digest）：
  - `tuxbuddy/manage-service:release-705a90a` → `sha256:9a81c88d47c1e4607a72fe78c60e5eb6c7314ca86aaf127c1d69f02db33ae94c`（config `sha256:e045ff68…`）
  - `tuxbuddy/manage-frontend:release-49b5504` → `sha256:6f967883b384cbe19a5bb5ec27098e5d7b14ed6c6c5d6222b8d1f428235e65e3`（入口 `assets/index-5f5078a5.js`）
  - `tuxbuddy/ai-service:release-85f1157` → `sha256:a8b74291b3c4fcc0141499234991ce246d83a29e3d2ff499d4c4a0418067667c`
  - `tuxbuddy/ark:release-18df447` → `sha256:7c9328aeabd87c621f69cb3189f5f7e0d63be36274cde70645dfab2e984a7c2d`（config `sha256:1f632adc…`）
  - `tuxbuddy/manage-agent:release-740eb31` → `sha256:0713e4838cc3fb87c6785e7c92e0d9e6a260727cd15a75882e7b473ca83dabfe`（config `sha256:f5c37f3c…`，主容器与 prepare 同一摘要）
  - `enjoydream-dev/sso:v0.58.0-id-286a968` → `sha256:5a80b560484422e26687c4e2bb059c0362fab3d80570e217668c901238948e43`
- 配置变更：
  - `zeus/sso-bootstrap`（config-prod.yaml）：`sso.oidc.backchannel_allow_private: true`；`tuxbuddy-manage` / `tuxbuddy-ark` 各增加 `backchannel_logout_uris` → `https://<app>.10.10.10.20.nip.io:30743/api/v1/auth/oidc/backchannel-logout`。
  - 新建 `zeus/apps-trust` ConfigMap（`manage-tls` + `ark-tls` 的 `tls.crt` 合并为 `apps.crt`）；`zeus/sso` Deployment 增加 hostAliases（`manage.10.10.10.20.nip.io`、`ark.10.10.10.20.nip.io` → `10.10.10.20`）、挂载 `/app/apps-trust/apps.crt` 与 `SSL_CERT_FILE`。
  - `manage-service` 移除 `ARK_LOGOUT_KEY`、`ARK_CONSOLE_ORIGIN`；`ark` 移除 `ARK_LOGOUT_KEY`（自研 peer 退出票据已从代码移除，改走标准 back-channel）。
- 升级前快照：本机 `.deploy-20/upgrade-20261223/`（各 Deployment/CM JSON、`ark-before.db` 184320 字节，`PRAGMA integrity_check`=ok）；旧镜像摘要见各 JSON（manage-service `6c1c131e…`、manage-frontend `6e6e4702…`、ai-service `38223795…`、ark `a0e4db33…`、manage-agent `ed1d1ac2…`、sso `eba1a98a…`）。
- 过程：先更新 `sso-bootstrap`/`apps-trust` 并滚动 `zeus/sso`（2/2 就绪）；再依次 `manage-service`（Recreate，约 18s）、`ark`（1/1，`host sync complete unchanged=7`）、`manage-frontend`、`ai-service`、`manage-agent` DaemonSet（7/7）。
  - 注意：`rpi5-021` 上 kubelet 拉取新 agent 镜像卡在 containerd 传输层（节点到 Harbor 的 curl/直连正常、其他 6 节点 5s 内拉取成功）。处理：在故障节点 `docker save` 镜像经 `ctr -n k8s.io images import` 导入后强制删除卡住 Pod，Pod 从本地镜像启动成功，DaemonSet 随后完成其余节点滚动；节点本身健康（Ready，etcd voter），未重启 k3s。后续若该节点再遇拉取卡顿优先按此方式预热镜像。
- 验证：
  - `manage-service /version` = `705a90a`；`/health` ok；`manage-agent -v` = `740eb31`（7 Pod 同 imageID）；前端入口 `assets/index-5f5078a5.js`；`/api/v1/auth/oidc/status` enabled=true。
  - 浏览器 E2E（Chrome，账号 `tux20-ops`）：Manage 统一身份登录成功（新服务端严格 discovery 校验 + UserInfo sub 核对）；Ark 经 SSO 复用免二次口令；Manage 发起统一退出 → 自动提交 POST 表单（`id_token_hint` 不进 URL）→ Zeus endsession → back-channel 投递 → 两站 `/api/v1/auth/me` 均 401；重新登录后从 Ark 发起退出 → `/api/v1/auth/oidc/logout/start` 表单页 → 两站均 401。
  - `zeus/sso` 日志无 back-channel 投递失败；`manage-service` 仅有既有 slow SQL WARN（DB 体积），无 ERROR/panic。

## 2026-12-23 zeus 其余六服务升级最新 + manage-service 跟进 c19af1c

- zeus 栈补齐到各子仓最新 main：user/iam `f1a1895`、passport `286a968`、media `45aae22`、task `710763a`、fe `0b5cc40`（此前 20 现网分别为 `b090c467` / `2c5b7337` / `514c2328` / `be32bb1c` / `6e5b0f8e`）。镜像（linux/arm64，Harbor tag → digest）：
  - `enjoydream-dev/user:v0.59.0-id-f1a1895` → `sha256:8a19dbd1b737bd6d26bb239027988526c3107df805d3dc339c1223ec27a3abc7`
  - `enjoydream-dev/iam:v0.59.0-id-f1a1895` → `sha256:c604d760cbda4b4446788144b06da5818a4c2acdf7642cc9887c0524c9606f37`
  - `enjoydream-dev/passport:v0.59.0-id-286a968` → `sha256:ec075bce3b03be33b8f5846a2f700810d762184079f99e0c3414282d4e383266`
  - `enjoydream-dev/media:v0.59.0-id-45aae22` → `sha256:34adbdbe3e5011c76ed0d04915e9bd3622d0b029d9306290cb7e96f3d5627073`
  - `enjoydream-dev/task:v0.59.0-id-710763a` → `sha256:10a5c55e0654fad5fff89416f5e6b44dfad27cb0efafc2a3987810dbc0132cd7`
  - `enjoydream-dev/fe:v0.59.0-id-0b5cc40` → `sha256:d4e4558f2fe483bed239c0606fc807c64994fc26dc673e229fc90d592416bf06`
- 配置：新 user 版本把身份功能从 env 迁到 YAML（不再读取 `ZEUS_IDENTITY_EVENTS`）。`zeus/user-bootstrap` 的 `config-prod.yaml` 追加 `identity: { events: true }`，user Deployment 移除 `ZEUS_IDENTITY_EVENTS`；其余服务配置兼容（新版配置校验放行现网 config-prod.yaml，冒烟至 DB 连接阶段；各仓无新增迁移文件）。
- 顺序：user → iam → passport → media → task → fe，均按 digest 滚动；media 首次 `rollout status` 超时后补查已 1/1 就绪，全部 Pod READY、0 重启。
- manage-service（并行会话提交的 `c19af1c` upstream 超限修复）：20 环境同步升级 `release-c19af1c` → `sha256:542cf354aabbcd9f7f27290080b5233c076aa34f8c8132f35bccaeaebb3e82de`，`/version=c19af1c`。
- 验收：浏览器 E2E（`tux20-ops`）复跑通过：Manage OIDC 登录（UserInfo 核对）、Ark SSO 复用、Manage/Ark 两方向统一退出后两站均 401；`GET /api/v1/user/info` 返回 `identity.events=true`（其余身份功能保持关闭）；各服务近 5 分钟无 ERROR/panic（task 启动首拨 DB refused 为既有瞬时重试）；升级前 Deployment/CM 快照在 `.deploy-20/upgrade-20261223/zeus/`。

## 2026-12-23 移除 OIDC/SSO 兼容回退 + 五轮深度优化上线

- 代码（均已推送远端 main）：manage-service `1eb4930`、ark `a74ecbc`、auth-edge `e0dbce1`（zeus sso）、TuxBuddy 文档 `d8307b1`。
- 移除的兼容逻辑：登录/登出 state Cookie 的旧固定名读取与清理；state 缺少 redirect_uri 回落静态配置；OIDC 会话无 id_token 时向 Zeus 回退提交 `client_id`（改为仅本地登出回登录页，Manage/Ark 一致）；back-channel 裸 body 回退（只收 RFC 表单字段）；`Service.OIDCCallback` 旧包装（测试改调 `OIDCCallbackResult`）。
- 优化轮次：
  1. state Cookie / 会话 id_token 的 AES-256-GCM 在 NewService 构造期派生一次并缓存（不再每次 SHA-256+AES 初始化），AAD 预计算。
  2. `oidcStack` discovery 单飞合并（并发首次登录只拉一次，等待方可按 ctx 取消，单方取消不毒化其他等待者）+ 独立超时上下文。
  3. 统一 OIDC HTTP 客户端连接池（HTTP/2、MaxIdleConnsPerHost=8）；discovery 端点校验改有序切片确定性报错。
  4. UserInfo 响应硬上限（1MiB+1 判超限）；`OIDCEnabled` 的 openid scope 检查零分配；back-channel 过期 jti 清理按分钟节流。
  5. back-channel token 的 `typ` 改为验签后从 header 读取（去掉验签前重复 base64/JSON 解析）；OIDC JIT 建户改用非 bcrypt 哨兵占位哈希（省去每次建户 bcrypt 成本，且本地口令登录快速拒绝该账号）。
  6. ark：登出会话吊销由 SELECT+IN DELETE 合并为单条 DELETE；OIDC HTTP 客户端连接池调优。
  7. zeus：`fanoutBackchannelLogout` 整段准备（RPC 查询 client）移出请求协程到后台，并行查询（限并发 4）、顺序签名（避免并发 RSA 私钥惰性预计算竞争），显著降低登出响应延迟。
- 验证：manage-service `go test ./...`、`go vet ./...`、auth/parity `-race` 通过；新增 discovery 单飞并发测试、无兼容回归测试（旧固定 Cookie 拒绝 / 裸 body 400）；基准：OIDC state seal+open 1597 ns/op（10 allocs）、会话 id_token seal+open 590 ns/op（10 allocs）。ark/zeus 相关包 `go test`、`-race`、`go vet` 通过。
- 镜像（linux/arm64，Harbor → digest）：
  - `tuxbuddy/manage-service:release-1eb4930` → `sha256:fb85fa58e766244a4dd3a09f4485d2e157fc41e53d2ac3393c68a0656035cd89`（`/version=1eb4930`）
  - `tuxbuddy/ark:release-a74ecbc` → `sha256:860918d629fe8e096eec156ba6dc22254802d73d3502c73d5373d241451e8f5f`
  - `enjoydream-dev/sso:v0.59.0-id-e0dbce1` → `sha256:769b88fa19641f643e37ef8ccfd7624fa49c502e7e1ebad1610516d6d98cd1c5`
- 部署与验收：三个 Deployment 按 digest 滚动升级并全部就绪（manage-service 1/1、ark 1/1、sso 2/2）；浏览器 E2E（`tux20-ops`）通过：Manage OIDC 登录、Ark SSO 复用、Manage 发起统一退出与 Ark 发起统一退出后两站均 401；升级前快照 `.deploy-20/optimize-20261223/`。

## 2026-12-24 旧 OIDC 会话统一退出验证 + 登出表单 CSP 修复

- 验证场景：Chrome 以 `tux20-ops` 登录后，在 manage-service Pod 内用临时 sqlite 探测工具清空该会话的 `oidc_id_token`（模拟升级前旧 OIDC 会话，source=oidc / id_token 空），随后逐项验证。
  1. 旧会话访问 `/api/v1/auth/oidc/logout`：返回 302 `Location: /#/manage/login`，全程未请求 Zeus endsession，会话行删除，`/api/v1/auth/me` 401。
  2. 再点统一身份登录：不经 Zeus 密码页直接回控制台（Zeus SSO 会话保留），新会话重新写入加密 id_token。
  3. 新会话统一退出：返回 200 自动提交 POST 表单（`id_token_hint`/`post_logout_redirect_uri`/`state`，无 `client_id`），浏览器 POST Zeus endsession → 302 回 `/api/v1/auth/oidc/logout/callback` → 302 回 `/#/manage/login`，`/me` 401；随后再点统一身份登录出现 Zeus 密码页（endsession 已销毁 SSO 会话）。
- 验证中发现并修复：自动提交表单页的 CSP `form-action` 只写了 Zeus endsession 源，Chrome 按 CSP 规范会校验表单提交重定向链的每一跳，endsession 302 回本站 callback 时被拦截（POST 已到 Zeus 并销毁会话，但浏览器停在表单页）。修复为 `form-action 'self' <IdP origin>`（含回归测试），manage-service `c863e20` 已推送并上线。
- 修复镜像：`tuxbuddy/manage-service:release-c863e20` → `sha256:084030681c934be76838fc52b10b455ce4f2854d1064d123fe234d4d43515c44`；20 环境 manage-service 1/1 就绪，`/version=c863e20`。

## 2026-12-25 manage 套件升级最新 main + 严格配置解码前置整理

- 升级内容：manage-service `b199e12`（配置严格解码 #147、YAML 键面对齐 #148、告警行为开关入配置面 #149、验证窗锚定 #117）、ai-service `de160c9`、manage-frontend `c3ec964`（Element Plus 迁移批次）。manage-agent 保持 `release-740eb31`：其后只有 CI / 文档 / 插件仓拆分提交，无运行时变更。
- **升级前实测到两处阻断**。新版对配置文件严格解码，未知键直接拒绝启动（旧版静默忽略，所以一直没暴露）：
  - `manage-service-config` 的 `config.yaml` 仍带历史死键段 `agent_tcp:` → `config: 未知配置键 "agent_tcp"`；
  - `ai-service-config` 的 `config.yaml` 仍带 `auth.token_ttl_hours`。

  处理：两个 ConfigMap 只删除对应键段（其余内容逐字节不变），对运行中的旧 Pod 无影响，然后再滚动镜像。预检命令已入库：`LIVE_YAML_PATH=<现网 yaml> GOWORK=off go test ./internal/conf -run TestLiveYAMLStrict`（manage-service 与 ai-service 同名，默认跳过）。
- 镜像（linux/arm64，Harbor tag → digest）。本机当日 Docker 与 HTTP Harbor 不通、Docker Hub 不可达、ghcr 只有发版 tag，没有走 Docker 构建推送：纯 Go 服务本机交叉编译后经 Registry v2 API 在现网镜像上追加「二进制层」；前端用 `git archive` 导出后隔离构建 dist，追加覆盖层。上线前均在本地容器冒烟（新二进制 + 去死键后的现网配置）。
  - `tuxbuddy/manage-service:release-b199e12` → `sha256:e7cde2c308acaa989aed71108094d0befd761810b3369c648b5acbc4237a161c`（`/version=v0.6.0-19-gb199e12`）
  - `tuxbuddy/ai-service:release-de160c9` → `sha256:bccf905c54b5505083b373a04e84c5510a574af8981a64bc42802c247c89a463`
  - `tuxbuddy/manage-frontend:release-c3ec964` → `sha256:fc238189e82a0fc48424a27cf8f81120bcfdc3eea7b1401957e70c4902ac5634`（入口 `assets/index-d9fea9ee.js`）
- 升级前快照：本机 `deploy/.deploy-state/20-upgrade-20261225/`（Deployment / DaemonSet / ConfigMap / Service / PVC / Secret 的 JSON 与 Pod 列表）。旧 digest：manage-service `c9bb2ee1…`（`v0.6.0-dev.1af722d`）、ai-service `a8b74291…`、manage-frontend `6f967883…`。
- SQLite 在线备份：`VACUUM INTO /data/backups/app-pre-b199e12-20261225.db`（源库 8.4 GB + 0.5 GB WAL；写入 6 分 10 秒，7 807 213 568 字节）。在独立临时 Pod 里只读挂载 PVC 校验，`integrity_check=ok`（15 分钟）。文件留在 PVC 上，确认不需要回退后删除以释放 7.8 GB。本次升级没有 schema 迁移。
- 过程：`manage-service`（Recreate，17 秒就绪，启动迁移不足 1 秒）→ `ai-service`（16 秒）→ `manage-frontend`（14 秒）。前端第一个镜像用 `.wh.<dir>` 目录 whiteout，containerd 不识别，旧哈希资源残留在 Pod 里；改为不透明 whiteout（新目录内 `.wh..wh..opq`）重做层并重滚。`manage-nginx` ConfigMap 与仓库 `nginx/manage-console.conf` 一致，未改动。
- 验证：
  - `/version`、`/health`、登录、`/api/v1/auth/me`、部门列表正常；7 台 Agent（`740eb31`）全部在线、心跳更新。manage-service 日志 0 条 ERROR，6 条 WARN 均为既有配置提示（CORS_ALLOW_ORIGINS / METRICS_TOKEN / AGENT_ONETIME_TOKEN_ONLY / REPOSITORY_SIGNING_KEY_FILE / AGENT_HTTP_LISTEN_ADDR 各 1 条，slow SQL 1 条）。
  - 控制台交付：首页 200；HTML 不缓存；哈希资源 `immutable` 长缓存且 gzip_static 生效（215 KB → 73 KB）；旧哈希资源 404；SPA 路由回退 200；`https://manage.10.10.10.20.nip.io:30743/` 200。
  - 浏览器（Chrome headless，admin 本地登录）遍历 22 个页面：无 console 错误、页面异常、失败请求或业务错误码。
  - 默认关的开关以 YAML 打开实测：临时在 `config.yaml` 追加 `alert.auto_resolve: true`（严格解码接受该键），deploy#33 演示里 D 组「告警自行恢复」成立；演示结束后已移除并重启还原。
  - deploy#33「第一次诊断」演示在该环境全流程通过（A `succeeded` / B `failed` / C `inconclusive` / D 非 `succeeded`，ID 关联核对全过），记录见 tuxbuddy/deploy#33；由此发现 manage-service#150（自动恢复把缺测当作恢复）。
- 踩坑记录：
  - manage-service 是 Recreate：在其 Pod 里跑的长任务会随滚动被杀（本轮 8 GB 库的 `integrity_check` 被杀了两次）。长任务改用独立临时 Pod：`nodeName: rpi4-011`、只读挂载 `manage-data-64gi`、带 `imagePullSecrets: [regcred]`（Harbor 项目私有，漏了会 ImagePullBackOff）。
  - 注入版本串时 `git describe --tags` 会抓到 `sdk/v…` 这类非主版本 tag，要加 `--match 'v[0-9]*'`。
  - first-diagnosis 演示的默认状态目录全机共享，同机并行跑要给 `FIRST_DIAG_STATE_DIR` 私有目录（脚本修复跟踪在 deploy#33）。

## 2026-12-26/27 manage-service v0.7.0 与主干四个修复（原始样本清理生效、缺测不当作恢复、rollup 不再全索引扫描、清理让出写锁）

- 2026-12-26 v0.7.0：manage-service 由 `b199e12` 滚到发版镜像 `tuxbuddy/manage-service:v0.7.0`（按 tag 引用，`sha256:4a375c3ddd145c07decf38583236b9aab6a63c868f112809778aef772d3be014`，`/version=v0.7.0`）。与 `740eb31` agent 的组合验证登记在 `release.yaml` 的 `verified_pairs`。之后四次滚动改回按 digest 钉版。
- 2026-12-27 连滚四个主干修复版本。前两个已随 `v0.8.0`（`acc959b`）发版，第三个已随 `v0.8.1`（`64dffd1`）发版，后两个提交排在 `v0.8.1` 之后：
  - `8e18ec2` / `8561033`（[manage-service#152](https://github.com/tuxbuddy/manage-service/issues/152)）：`raw_retention_hours` 此前只决定查询何时改读 rollup，不参与周期清理，原始样本一直留到 `retention_hours`——本环境 168h / 48h 配置下库文件每天涨约 2 GB（12-26 实测 9.3 GiB，最老样本 71.8 小时）。修复后清理截止点取两个窗口中较短者，并以 5m rollup 游标为上界。
  - `cf359f2`（[manage-service#150](https://github.com/tuxbuddy/manage-service/issues/150)）：告警自动恢复不再把「评估窗口内无样本」计为未命中；缺测时告警保持告警中并在摘要末尾标注「数据缺失」。
  - `83e49b7`（[manage-service#156](https://github.com/tuxbuddy/manage-service/issues/156)）：rollup 聚合只按 `ts_unix` 过滤，而它位于覆盖索引第三列，SQLite 上每出一个 5 分钟桶就把整个覆盖索引扫一遍（1480 万行 16–17 秒，磁盘争用时一次 94 秒）；长读钉住 WAL，随后的 checkpoint 持写锁 7.6 秒，两笔 agent 上报等满 `busy_timeout` 后 500（`SQLITE_BUSY`）。修法是把只有 MySQL 分支才有的 `ts` 范围条件提到所有方言。
  - `8fa26c3`（[manage-service#157](https://github.com/tuxbuddy/manage-service/issues/157)）：rollup 巡检每分钟的过期清理 `DELETE FROM metric_rollups WHERE step_sec = ? AND bucket < ?` 用不上唯一索引的前缀，是全表扫描（152 万行约 1 秒）且一进入就持写锁，每分钟两次；撞上 checkpoint 时 3–5 秒，同一分钟的后台语句各等 1.8–4.3 秒，并出现一次 `health check failed`。新增索引 `idx_metric_rollup_step_bucket(step_sec, bucket)`。
  - `786b120`（#152 后续）：`8561033` 的分批清理在本环境首轮实测暴露缺陷——批间只让 20ms，清理占写锁 95% 以上（agent 上报 500）；清理自己撞锁即放弃本轮（27 秒退场）；与同一秒触发的其它小时级清理互相撞锁。现在批间至少让出与上一批等长的时间、撞锁退避重试、首次触发错开整点 5 分钟、批量从 250 行起步。后续 `5955289` 给批量加了本轮上限（排在 v0.9.0 之后）：完整一轮里批量在 2000↔1000 之间振荡，刷了 46 条 `batch shrunk` 告警。
- 镜像（linux/arm64，Harbor tag → digest；本机交叉编译后经 Registry v2 API 在 v0.7.0 镜像上追加二进制层，做法见 [20-env-image-build.md](20-env-image-build.md)）：
  - `tuxbuddy/manage-service:release-8561033` → `sha256:cae4fe9d3c7ef0587b3fafb31a1ae66e78a5b45f03a12405cfbde034b3638225`（`/version=v0.7.0-2-g8561033`）
  - `tuxbuddy/manage-service:release-cf359f2` → `sha256:683cd4f0ecd43637a88da33900ffd09f16b5ccc93f6c8a023790848a02909afd`（`/version=v0.7.0-3-gcf359f2`）
  - `tuxbuddy/manage-service:release-83e49b7` → `sha256:7d22174375adac880bb029be2d449df9c58476524b5d9f28c8ba75a76ef22945`（`/version=v0.8.0-1-g83e49b7`）
  - `tuxbuddy/manage-service:release-786b120` → `sha256:9dab7e3e40e34476b8459bf8bd34fb0430f6482c9805412d5c566f9d361d1e39`（`/version=v0.8.1-2-g786b120`）
- 升级前：现网 `config.yaml` 未改动（新版本严格解码通过即启动）。唯一的 schema 变更是 `release-786b120` 首次启动在 `metric_rollups` 上建索引。Deployment 与 ConfigMap 快照在本机 `deploy/.deploy-state/20-upgrade-20261227-rawretention/`。12-25 的升级前备份 `/data/backups/app-pre-b199e12-20261225.db`（7.4 GiB）在确认不需要回退后已从 PVC 删除。回退：把镜像改回 v0.7.0 的 digest `4a375c3d…`（回退后原始样本清理停止，已删掉的旧样本不可恢复；回退到不含 #157 的版本无碍，旧版不认识那个索引但不会删它）。
- 过程（UTC+8）：09:59 滚到 `release-8561033`；10:12 滚到 `release-cf359f2`，并临时在 ConfigMap 追加 `alert.auto_resolve: true` 跑 deploy#33 演示（约 13 分钟，测后还原，与演示前逐字节一致）；10:55 滚到 `release-83e49b7`；11:55 首轮清理触发，暴露 `8561033` 的节流问题；12:08 滚到 `release-786b120`（启动迁移 7.5 秒，其中在 152 万行的 `metric_rollups` 上建索引 6.9 秒）。四次均为 Recreate，单次中断约 20 秒，7 台 agent 全部在线。
- 验证：
  - #150：演示 C 组节点停报后，其告警在 7 分钟内多轮评估保持告警中并带「数据缺失」标注（12-25 同一演示在 `b199e12` 上约 2.5 分钟即被误判为已恢复）；四组结论与 ID 关联核对全过。
  - #156：升级后 12 分钟内 5m rollup 聚合低于 200ms 的 slow SQL 记录阈值（升级前每桶 16–17.5 秒），1h 桶 3.0 秒；ERROR 与 `database is locked` 均为 0，游标正常推进。
  - #157：升级后 11 分钟内 `DELETE FROM metric_rollups` 的 slow SQL 为 0（升级前 49 分钟 14 条，0.77–5.2 秒）；slow SQL 总量从每 2 分钟 20–50 条降到 11 分钟共 52 条（基本只剩约 230ms 的批量 INSERT）；ERROR 与 `database is locked` 均为 0。
  - #152：旧节流的首轮（11:55）删了约 1.4 万行后放弃。节流版在 v0.9.0 的 Pod（14:15 启动）上于 15:20:58–16:07:53 完整跑完一轮：删除 11,098,462 行（约 3,980 行/秒），清理后最老样本 `2026-12-25 07:21:01Z`，落在本轮截止点上；清理期间 4,330 个请求最大 648ms、没有一个超过 1 秒，`SQLITE_BUSY` 与 ERROR 均为 0。库文件 11.5 GiB，其中空闲页约 3.45 GiB 待后续写入复用（文件不会自动变小）；「日增归零」需再观察一两天。

## 2026-12-27 Manage v0.8.2 正式镜像与 SDK v0.2.0 验收

- 13:10（UTC+8）将 `manage/manage-service` 从上一节的 `release-786b120` 切换到 [v0.8.2](https://github.com/tuxbuddy/manage-service/releases/tag/v0.8.2)（`214b7d4`）。两个提交只差变更记录和版本号。保留已有的指标清理、聚合索引和告警缺测修复。
- 本次使用 GitHub Release 的 Linux arm64 程序和标签对应的 `etc`，校验和与发行清单一致。镜像设置 `APP_VERSION=v0.8.2` 并声明 HTTP 18080 与 RPC 9090。Harbor `tuxbuddy/manage-service:v0.8.2` 的部署摘要为 `sha256:7c7bda75f2866a94e0dcf0a2e96a9583c34cfb0a06a7ff7be3958924343c778a`。
- 切换前完成两次 SQLite 在线备份与完整性检查。原配置通过严格解析。在原节点预拉并核对新旧程序，服务端预演后只替换镜像引用。保持 `Recreate` 单副本，原 ConfigMap、PVC、HTTP 和 RPC Service 均未变。升级期间的 364 次集群内探测有 11 次失败，首个失败在 13:10:16，13:10:33 恢复。切换后 1/1 就绪，重启 0 次。
- `/health`、`/version` 和 Kitex 探活正常。线上 OpenAPI 与 [SDK v0.2.0 附件](https://github.com/tuxbuddy/manage-service/releases/tag/sdk/v0.2.0) 的 SHA-256 相同。匿名资产请求和未知 RPC 密钥均被拒绝。用升级后的 AI Agent 客户端通过用户登录态验证列表、按项目和集群诊断、单机详情，7 台全部在线，身份和归属未变。
- 现有 Ark 在 13:12:23 的正常同步返回 7 台均未变化。此次只切换 Manage，未替换 Ark、AI Agent 或 Fuxi 的线上实例及业务凭据。SDK 权限、兼容范围与消费端代码见[发行与接入说明](release.md)。
- 若需要回退至切换前版本，先核对部署代次及当前镜像，再恢复上述 `release-786b120` 对应的摘要。两版共用当前数据库结构。切换镜像不需要还原数据库，恢复快照会覆盖其后的写入。

## 2026-12-27 告警中心前后端升级

14:15（UTC+8）先将控制面从 v0.8.2 升至 [v0.9.0](https://github.com/tuxbuddy/manage-service/releases/tag/v0.9.0)（`2ba7429`）。迁移与历史数据核对通过后，14:20 切换至[控制台 v0.7.0](https://github.com/tuxbuddy/manage-frontend/releases/tag/v0.7.0)（`99c951d`）。保留原有配置、数据卷和自动诊断、自动恢复开关。两个 Deployment 仅替换了镜像摘要。

| 检查项 | 实测结果 |
| --- | --- |
| 升级前备份 | SQLite 一致性快照 12,255,428,608 字节，完整性检查通过。恢复副本 SHA-256 与备份一致。连续执行两次迁移，表结构相同。 |
| 线上迁移 | 启动迁移后表结构与演练一致。历史告警状态、恢复时间、诊断关联及复测任务状态和案例引用的校验值保持一致。 |
| 可用性 | 单副本重建期间，集群内 179 次探测有 6 次失败。首次失败在 14:15:51，14:16:09 恢复。前后端新 Pod 重启次数均为 0，7 个节点均重新上报心跳。 |
| 前后端 | 运行中的后端程序与正式版 Linux arm64 附件一致，216 个前端文件与按 20 环境配置生成的发布包一致。HTTPS 登录、会话退出、项目规则覆盖率、历史告警详情和 Ark 业务归属查询通过。 |
| 隔离回放 | 在集群内用同一后端镜像和独立 SQLite 库，通过 Agent API 投递模拟样本和诊断回执。升级后 9 轮均覆盖 502 条规则，第 501 条只触发一次。诊断成功时越界告警仍打开，A 未改善、B 观测恢复、C 缺测，人工关闭与恢复分开记录。 |

Chrome 直接打开线上 HTTPS 登录页并校验入口脚本和 SSO 入口。告警页面的交互回归使用相同前端文件和正式版源码编译的隔离后端。批量规则、模拟节点和诊断任务均保留在测试环境内，未向业务项目写入测试告警。SQLite 原始快照保留在源数据卷，另一份压缩备份保存在同集群其他节点的独立数据卷。完整解压后的 SHA-256 与原始快照一致。

## 2026-12-27 Ark 与 AI Agent 接入 SDK v0.2.0

本轮联调时 20 的 Manage 已是 [v0.9.0](https://github.com/tuxbuddy/manage-service/releases/tag/v0.9.0)（`2ba7429`）。两端使用正式 SDK v0.2.0。以下记录只涉及消费端，未更新 Manage、受管节点 Agent 或已有的 ai-service。

### Ark

- `ark/ark` 单副本由 `release-a74ecbc@sha256:860918d629fe8e096eec156ba6dc22254802d73d3502c73d5373d241451e8f5f` 更新到 [`release-b46690f`](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/sdk-20/ark.patch.yaml)。使用项目 1 的 `agents:read` 目录挂载，移除旧的共享凭据引用，保留原来的同步间隔、数据卷和登录配置。
- 切换前用隔离实例比对 7 台主机，备份并检查 SQLite。15:07:47 至 15:07:53（UTC+8）从提交变更到就绪共 6 秒。启动和下一次定时同步都返回 7 台未变化，无新增、更新、跳过或重启。复核 21 项资产、27 条关系、11 条绑定与 194 条既有审计记录。7 台主机的负责人和应用关联保持一致，匿名与跨项目访问分别被拒绝。
- [授权、轮换及恢复](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/sdk-20/README.md)需与镜像一起核对。凭据与数据库备份不进入本仓库。

### AI Agent

- [个人终端](https://github.com/tuxbuddy/deploy/blob/main/ai-agent/README.md)使用 `release-bdc3e21`，镜像、二进制、公开证书和启动配置的 SHA-256 见[启动器](https://github.com/tuxbuddy/deploy/blob/main/ai-agent/terminal.py)。该版本配置对象为 `ai-agent-runtime-bdc3e21-a376d271`。每人使用自己的 Manage 登录令牌，未设置常驻副本或共享模型凭据。
- 用真实终端复核 `--check`、`:hosts`、`:hosts 1 1` 和空项目。测试账号的可见结果为 7、7、7、0，其他账号按个人权限返回。无效会话被拒绝。普通 shell 不继承 Manage 令牌或 Kubernetes 服务账号令牌。测试终端退出后未留存 Job 或 Pod。
- 请在 2027 年 3 月 21 日前完成终端证书更新，在 3 月 27 日前轮换 Ark 项目凭据与终端专用镜像拉取凭据。提前轮换时先更新实际有效期记录。

## 2026-12-28 全组件升级最新 main（service e09a880 / frontend 9f238b4 / ai-service 48b1883 / ark c5567dd）

- 合并：manage-service、manage-frontend、ai-service、deploy 四仓把 `feat/p1-incident-duty`（manage-service 另含 `feat/zeus-sdk-v020`）合并进 `main` 并推送；20 环境四个工作负载切到对应最新 main 的 arm64 镜像。
- 镜像（Harbor `10.10.10.253:50080/tuxbuddy`，arm64；在升级前现网 digest 上追加新程序层，Entrypoint/Cmd/Env 其他字段保持不变）：
  - manage-service：`manage-service:release-e09a880@sha256:4c9672b7f35fd06b6604f6c1632738210ca790c844f20c0da5a9cb406aa43d10`，`/version` = `v0.9.0+e09a880`（commit `e09a880`）。Recreate，启动期迁移 SQLite 成功，滚动后重启 0 次。
  - manage-frontend：`manage-frontend:release-9f238b4@sha256:7f7a902545fb127f41ca2a7caf92b6e7e0949f59f32041d8321e49d23cde103f`，线上入口 `assets/index-4dfe9b59.js`（与发布包一致）。
  - ai-service：`ai-service:release-48b1883@sha256:e4803d2b39983b1d8e5ab85f1cc8e7d6f5f2cdb791b0dff834ae982a6c3aa788`，`/api/v2/ai/health` 报 `commit=48b1883`。
  - ark：`ark:release-c5567dd@sha256:be690984c2baa43090f6de6f0966d30db16fcf115eb0353edd3fb73d9d7e421d`，启动后 `host sync complete total=7 created=0 updated=0 unchanged=7`。
- 快照：`.deploy-20/20-upgrade-20261228/`（manage 三个 Deployment 与 ark JSON、Pod 列表、manage-nginx ConfigMap）。
- 未改动：manage-agent DaemonSet 仍 `release-740eb31`（0.6.0 之后只有文档/CI/插件兼容测试；本地无 arm64 cgo 工具链）；ai-agent 终端运行时仍 `ai-agent-runtime-bdc3e21-a376d271`。
- 回滚：把镜像改回快照里的 digest（manage-service `a8d306ae…`、manage-frontend `576a3430…`、ai-service `bccf905c…`、ark `dcaca3d6…`）。

## 回滚与排查

回退 Agent 镜像时保持 20 的隔离挂载、专用 Secret 和容器内路径。不要直接恢复分离之前的 DaemonSet 或套用 43 环境的默认清单。

回退控制台时同时核对对应的 `manage-nginx` 配置，`subPath` 挂载需重建 Pod。回退到独立授权旧镜像前，先收紧 Zeus 客户端准入或暂停 Ark 对外入口，避免开放全库访问。

- 回滚镜像：把对应 Deployment 的镜像改回升级前快照里的 digest（`kubectl set image deploy/<name> <container>=<repo>@sha256:<旧 digest> -n <ns>`）；第二轮升级前的三份 Deployment JSON 在 `.deploy-20/context-20261221-2/`。
- Ark 数据回滚：恢复 `ark-before.db` 前先缩容停同步（`kubectl scale deploy/ark -n ark --replicas=0`），恢复后确认人工编辑未丢失；第二轮新增的 `sync_batch` / `sync_batch_relation` 属加法迁移。
- manage-service 为 `Recreate` 策略，滚动期间短暂不可用；若恰逢 Ark 同步周期会打一条 `host sync failed error=manage request failed`，下一轮 5 分钟同步恢复。
- 排查命令：`kubectl --context prod-home -n ark get pod,pvc,ingress`、`kubectl --context prod-home -n ark logs deploy/ark --tail=50`、`kubectl --context prod-home -n manage logs deploy/manage-service --tail=50`。
