# 30 环境（prod-studio）TuxBuddy 运行记录

> 30 环境（kubectl context `prod-studio`，API `https://10.10.30.31:6443`）上的 TuxBuddy 组件运行在 `buddy` 命名空间（node35）。20 环境记录见 [20-deploy-log.md](20-deploy-log.md)，43 环境见 [43-deploy-log.md](43-deploy-log.md)。

## 环境现状

| 项 | 值 |
| --- | --- |
| 命名空间 | `buddy`（node35，amd64） |
| 存储 | PVC `buddy-artifacts`（2Gi，所有应用只读挂载到 `/artifacts`，升级时用临时写入 Pod 读写）；`manage-data`（20Gi，manage-service SQLite/本地数据）；`ai-data`（2Gi） |
| manage-service | `alpine:3.20`，命令 `/artifacts/releases/<rel>/manage-service/server`，`CONFIG_PATH` 指向同目录 `configs/config.yaml`；MySQL：`10.10.10.253:50306` 库 `manage`（账号口令在 Secret `buddy-secrets`）；`MIGRATION_MODE=skip`，迁移期间临时改 `auto` |
| manage-frontend | `nginx:alpine`，PVC subPath `releases/<rel>/frontend` 挂到 `/usr/share/nginx/html`；nginx 配置来自 ConfigMap `manage-nginx-v040` |
| ai-service | `alpine:3.20`，命令 `/artifacts/releases/<rel>/ai-service/ai-service`；SQLite 在 `ai-data` PVC |
| 其他 | `kubuddy`（KuBuddy）、`ework`（导航站）由各自版本维护，不属于 TuxBuddy 控制面 |

## 2026-12-28 控制面三组件升级最新 main

- 新发布目录：`/artifacts/releases/20261228-v0.9.0-e09a880/`，由旧目录 `v0.6.0-zeus-binding-20261225` 复制而来（保留原 configs），再替换为最新 main 的 amd64 构建：
  - `manage-service/server` ← `manage-service` `e09a880`（`v0.9.0+e09a880`，含 `feat/p1-incident-duty`、`feat/zeus-sdk-v020`）；
  - `frontend/` ← `manage-frontend` `9f238b4` 的 `dist`（入口 `assets/index-9309ddd4.js`）；
  - `ai-service/{ai-service,diaglite,diagagent}` ← `ai-service` `48b1883`。
- 备份：迁移前用 `mysqldump --single-transaction --quick --routines --triggers --events --hex-blob manage` 导出 `manage` 库（99 张表，gzip 14.7 MB，含 `-- Dump completed`），存于操作机 `.deploy-20/30-upgrade-20261228/manage-before-migrate-20261228.sql.gz`；部署快照为同目录 `deployments.json`、`pods-before.txt`。
- 升级过程：先把目录放到 `buddy-artifacts` PVC（临时 Pod `buddy-artifacts-writer`，完成后删除）；依次切 manage-frontend（subPath）、ai-service（command）。manage-service 旧版带 `MIGRATION_MODE=skip`，新版启动报 11 处 schema 不一致（缺 `alert_channels`/`alert_rules`/`alert_instances` 列与 `alert_deliveries`/`alert_silences`/`duty_policies`/`edge_plan_runs`/`incident_events`/`incidents`/`verification_attempts` 等表），回滚到旧目录一次；备份完成后临时设 `MIGRATION_MODE=auto` 启动新版，迁移成功、Pod Ready，再改回 `skip`。
- 验收：`/readyz` ok；`/version` = `v0.9.0+e09a880`（commit `e09a880`）；前端首页入口 `assets/index-9309ddd4.js`；`ai-service` `/api/v2/ai/health` `commit=48b1883`、`version=0.3.0`；三个 Deployment 均 1/1。
- 回滚：manage-service 把 command 与 `CONFIG_PATH` 指回 `/artifacts/releases/v0.6.0-zeus-binding-20261225/manage-service/…`；manage-frontend 把 subPath 改回 `releases/v0.6.0-zeus-binding-20261225/frontend`；ai-service command 改回 `/artifacts/releases/v0.4.0/ai-service/server`。注意 `manage` 库已执行加法迁移（新增列/表），回退二进制前需确认旧版本对多做列的兼容性。

## 2026-12-31 腾讯云三节点内核升级（经 30 环境 manage 命令助手）

- 背景：腾讯云云安全中心「漏洞治理」CVE-2026-145930 影响三台主机（tnode8 `10.0.0.8` ins-otl134m9、tnode3 `10.0.24.3` lhins-6acck7i8、tnode10 `10.0.8.10` lhins-9gtsmqg4），影响组件 `linux-image-generic` 6.8.0-155.155，建议命令 `sudo apt-get -y install linux-image-generic --only-upgrade`。
- 通道：30 环境 manage-service 命令助手（project 1 homelab，agent 23/24/30）。在项目 1 新建命令 #12「腾讯云内核安全升级 linux-image-generic」，内容 `DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y install linux-image-generic --only-upgrade`，timeout 900。
- 节点 agent 的 `control_plane.execute_commands` 安装默认是 false（`execute_commands: false`），首次下发 3 条 action 停在 pending；节点 agent 侧没有 command-tasks 拉取请求。处理：在三台节点临时改 `/opt/manage-agent/config.yaml` 的 `execute_commands: true`（备份 `config.yaml.bak-20261231`）并重启 manage-agent；完成后已改回 false 并再次重启（`systemctl is-active` = active）。
- 执行记录（command_actions）：#1 tnode8 success（63s，6.8.0-163 装好）、#3 tnode10 success（61s）、#2 tnode3 timeout（10m，aliyun 源约 26KB/s，193MB 下载不完被 agent 杀掉）。
- tnode3 处理：`/etc/apt/sources.list.d/ubuntu.sources` 的 Ubuntu 源从 mirrors.aliyun.com 切到 mirrors.tencentyun.com（备份 `ubuntu.sources.bak-20261231`）。该机 systemd-resolved 异常（resolvectl query 解析失败，link index 22 不存在），`apt-get update` 解析不了新源，临时在 `/etc/hosts` 加 `169.254.0.3 mirrors.tencentyun.com`（备份 `hosts.bak-20261231`），重启 systemd-resolved 后仍未恢复一般域名解析。#4/#5 为换源后的空转 action（候选版本回退/解析失败，success 但 0 upgraded）。
- 最终：#6 tnode3 success（41s，apt-get update 后装上 6.8.0-163）。三台 `dpkg-query` 确认 `linux-image-generic 6.8.0-163.163` + `linux-image-6.8.0-163-generic 6.8.0-163.163`，`/boot/vmlinuz-6.8.0-163-generic` 存在，grub 已重新生成。
- 现状：**尚未重启**，三台 `uname -r` 仍为 6.8.0-155-generic；需在维护窗口重启才生效。

## 2026-12-31 对齐 20 环境的节点能力开关（30 管理台 32 个 agent）

- 30 管理台 32 个 agent 中 24 个在线。把在线 24 台的 `/opt/manage-agent/config.yaml` 改成 `execute_commands: true`、`enable_ops: true`、`allow_plugin_management: true`（与 20 环境一致，其余 allow_* 保持 false），备份 `config.yaml.bak-20261231-cap`，重启 manage-agent。
- 访问方式：studio 6 台 node27/28/31/32/33/35 root ssh；10.10.30.1/10.10.30.71/10.10.30.41/10.10.30.40/10.10.10.1 root ssh；10.10.30.36、10.10.10.3、10.10.10.100、10.10.30.26、10.10.30.37、10.10.30.2、10.10.30.50、10.10.30.20 zhangyi ssh（sudo）；10.10.30.10 zhangyi ssh 端口 2222；192.168.1.192 经 10.10.30.40 跳板；腾讯云 tnode3/8/10 经 kubectl hostPath Pod。8 个离线（home 的 rpi 集群，12-25 起最后心跳）在 20 环境已有同样开关。
- 21/24 已恢复拉取：manage-service 日志出现 `agents/<id>/command-tasks`（5s）与 `/ops-tasks`（10s）。
- 未恢复 3 台：agent 20 forgejo(10.10.10.100)、22 murphy-server(10.10.10.3)、25 studio(192.168.1.192)。重启后 register 请求 30s 超时（请求到达并更新 last_seen，但响应回不去）；`ping` 10.10.30.31 通、TCP 连接偶尔通、HTTP 无响应；重启前 12:31 起已有心跳超时。怀疑 10.10.10.0/24↔10.10.30.0/24 路径问题，未改网络配置。

## 2026-12-31 tnode3 systemd-resolved 修复

- 现象：`resolvectl query www.baidu.com` 失败（Failed to resolve interface name for index 22 = tailscale0；link data 报 Unknown object）。
- 修复：新增 `/etc/systemd/resolved.conf.d/99-static-dns.conf`：`[Resolve] DNS=183.60.82.98 183.60.83.19 / FallbackDNS=223.5.5.5 119.29.29.29 / Domains=~.`，重启 systemd-resolved。之后 host 网络命名空间内 `socket.gethostbyname` 的 www.baidu.com 和 mirrors.tencentyun.com 都能解析；已删掉之前加的 `/etc/hosts` 169.254.0.3 记录。
- tnode8/tnode10 的 DNS 本来就正常（Global 已配 183.60.82.98 等），未改。

## 2026-12-31 控制面三组件升级最新 main

- 新发布目录：`/artifacts/releases/20261231-v0.9.0-fc70e05/`，由本地 main 构建：
  - `manage-service/server` ← `fc70e05`（`v0.9.0+fc70e05`，含今日 P1 合入）；
  - `frontend/` ← `manage-frontend` `96ed207` 的 `dist`，入口 `assets/index-76242b61.js`；
  - `ai-service/{ai-service,diaglite,diagagent}` ← `ai-service` `e2cb6de`（`0.3.0`）。
- 备份：`.deploy-20/30-upgrade-20261231/manage-before-migrate-20261231.sql.gz`（gzip 11.6MB，含 `-- Dump completed`）；部署快照 `deployments.json`、`pods-before.txt`。
- 升级过程：临时 Pod `art-writer`（node35）写 `buddy-artifacts`；manage-service 切 command/CONFIG_PATH 并把 `MIGRATION_MODE` 临时设 `auto` → 迁移成功 /readyz ok → 改回 `skip`；manage-frontend 改 subPath，ai-service 改 command。都滚动成功。
- 验收：`/version` = `v0.9.0+fc70e05`（commit `fc70e05`），`/readyz` ok；前端入口 `assets/index-76242b61.js`；`ai-service` commit `e2cb6de`、`0.3.0`；三 Deployment 1/1；21 个在线 agent 继续拉取 command-tasks，2m 内无 ERROR。
- 另：清理 30 管理台 8 条陈旧 offline agent（2/19/21/26/27/28/29/31，home rpi 集群，最后心跳 12-25）→ 列表 32→24（21 在线 + 3 未恢复）。
- 回滚：把 Deployment 的 command / CONFIG_PATH / subPath 指回 `20261228-v0.9.0-e09a880` 对应路径；DB 已做增量迁移，回退旧版本前需确认兼容。

## 2026-12-31 告警规则：用内置模板建了 4 条

- 30 环境项目 1（homelab）原先 `alert_rules=0`，告警评估 cover`expected=0`。按控制台内置模板创建 4 条 metric 规则（enabled）：CPU 使用率>90%（critical）、内存>90%（critical）、磁盘>90%（critical）、1 分钟负载>8（warning），duration 300s。
- 验证：`alert evaluation coverage` 变为 `expected:4 attempted:4 evaluated:4 failed:0`；`alert_instances=0`（当前无触发）。通知渠道 `alert_channels=0`，未配置渠道，触发了也只在控制台里看。

## 2027-01-01 外置数据库 + Nacos 配置中心，卸载集群内中间件

- 数据面全部切到 prod-resources 外置服务：MySQL `10.10.30.219:3306`（账号 `app`，按服务分库）、Redis `10.10.30.221:6379`、ClickHouse `10.10.30.216:8123`（`tuxbuddy` 库，已有 metrics 2.4 万行）。
  - manage-service → `manage`：从 `.deploy-20/30-upgrade-20261231/manage-before-migrate-20261231.sql.gz` 恢复（24 agent / 6122 audit_logs），再 `MIGRATION_MODE=auto` 迁到当前 schema（111 表）。
  - kubuddy → `kubuddy`：集群内 `ku-mysql` 的 `ku_studio` 导出（26 张 `kb_*` 表）导入后 RENAME 成 `kubuddy` 库。
  - ai-service → `ai_service`：AutoMigrate 9 张表，旧 SQLite 的 2 会话 / 10 消息 / 5 条 agent_logs 已导入。
- Redis：manage-service DB0、ai-service DB1、kubuddy `cache.provider=redis` DB0。
- Nacos：`nacos.nacos.svc.cluster.local:8848`（gRPC 9848），namespace `tuxbuddy`，dataId `kubuddy-prod.yaml` / `manage-service-prod.yaml` / `ai-service-prod.yaml`（DEFAULT_GROUP），账号 `tuxbuddy-service`（角色 `tuxbuddy-services`，权限 `tuxbuddy:*:*` rw）。敏感值只在 K8s Secret：`tuxbuddy-db` / `tuxbuddy-nacos` / `tuxbuddy-redis` / `tuxbuddy-ch`。
- 部署：manage-service（main `0534859`，v0.9.0+0534859）与 ai-service（main `0ad6b6c`，0.3.0）从最新 main 重新构建，发布目录 `/artifacts/releases/20270101-v0.9.0-0534859/`；kubuddy 沿用镜像 `ghcr.io/tuxbuddy/kubuddy-service:v0.7.0`（含 Nacos 配置面）。旧二进制（fc70e05 / e2cb6de）不支持 Nacos 启动期整份配置（ai-service 完全没有 Nacos 代码）。
- 卸载：`ku-mysql` StatefulSet/Service/PVC（`ku-studio-mysql-data`）/Secret（`ku-database`、`ku-mysql-root`）、`clickhouse` 命名空间（StatefulSet、PVC、configmap、secret）、buddy 里的 `tuxbuddy-clickhouse`；另有 `buddy/ework` 的 Deployment / Service / 两个 Ingress / 4 个 ConfigMap / `ework-tls` Secret 已删除。
- 验证：4 个 Deployment 均 1/1；Nacos 三个 dataId 的 listener 均在（Pod IP 对应）；`manage-service /readyz` 200（database ok）、`ai-service /api/v2/ai/health` 200（commit 0ad6b6c）、`kubuddy /ping` 与 `/readyz` 200；MySQL 连接核对：manage-service→manage、kubuddy→kubuddy、ai-service→ai_service。
- 备份与快照：`.deploy-20/30-externaldb-20270101/`（buddy 资源前后快照、ku_studio-before.sql.gz、nacos-configs/）。回滚注意：集群内 ku-mysql / clickhouse 已删除，回滚需重建或改回旧地址并恢复数据。

## 2027-01-01 扩容 kubuddy 与 manage-service 到 3 副本

- kubuddy：replicas 1→3，strategy Recreate→RollingUpdate（maxSurge 1，maxUnavailable 0），加 preferred podAntiAffinity（kubernetes.io/hostname）。3 个 Pod 落在 node33 / node28 / node35，Deployment 3/3 Ready，Endpoints 3 个 IP，`/ping` 200。
- manage-service：replicas 1→3，strategy Recreate→RollingUpdate（maxSurge 1，maxUnavailable 0）。按用户要求继续用 local-path PVC（`buddy-artifacts`、`manage-data`，PV 绑 node35）并保留 nodeSelector node35，3 个 Pod 都在 node35，3/3 Ready，`/readyz` 200。
- 多副本安全性核对：周期任务用 DB 租约 `leader_leases`（repo-scheduler / alert-evaluator / node-task-reaper 各只有 1 个 holder），会话在 DB（user_sessions），OIDC state 走加密 Cookie 无进程内状态，kubuddy 缓存通道走 Redis（provider=redis）。
- 曾尝试把 manage-service 的存储换成 nfs-rwx 的 RWX PVC 以便跨节点，用户要求 manage-service 必须用 local-path，已撤回：删除 `buddy-artifacts-rwx`、`manage-data-rwx` 两个 PVC 和 `tb-pvc-copier` 拷贝 Pod，原 local-path PVC 与数据未动。

## 2027-01-01 清理 local-path PVC（评估与 ai-data 下线）

- `ai-data`（2Gi，原 ai-service SQLite）：数据库切 MySQL 后已无用途，ai-service 去掉该卷挂载后重启正常，PVC 已删；旧 sqlite 文件留档 `.deploy-20/30-externaldb-20270101/ai-service-sqlite-final.db`。
- `buddy-artifacts`（2Gi）：仍被 manage-service（`/artifacts` 只读，command 与 CONFIG_PATH 指这里）、ai-service（同上）、manage-frontend（nginx dist subPath）使用，里面是部署产物（二进制、config.yaml、前端 dist），不是数据库数据。要去掉得先做成镜像。
- `manage-data`（20Gi，/data）：manage-service 的文件型数据，不是 DB：`publish`（软件仓库，2.3M）、`releases`（agent 自升级包，58.7M）、`backups`（旧备份 404M），以及后续上传的 artifacts / ai-attachments。当前代码没有 S3 对象存储实现，只能挂 PV（local-path 或 NFS RWX）。
- 结论：数据库已全部外置，但 local-path 还有两块是文件/程序用途；只有 ai-data 能直接去掉。

## 2027-01-01 评估：manage-data 要不要接 S3

- 用量实测：30 的 `manage-data` 用了约 465MB（`backups` 404.6MB、`releases` 58.7MB、`publish` 2.3MB），`/data/artifacts` 与 `/data/ai-attachments` 目录还不存在，从未上传过制品和附件；20 的 `manage-data-64gi` 约 46GB，几乎全是 `app.db`（11.5GB）和三份旧 SQLite 备份（合计 34GB），其余目录没有。
- 把卷直接挂到 S3（s3fs / CSI-S3）不可行。20 的 SQLite 要 POSIX 锁与原子写，代码还依赖 `os.Rename` 原子替换、`os.Link` 硬链接去重、`current -> revisions/<key>` 软链、`filepath.Walk` 以及 repository-node 的逐文件拉取，对象存储没有这些语义。
- 应用层接 S3 可行，但要改代码。数据库里存的是本地绝对路径（`artifacts.storage_path`、`ai_attachments.storage_path`、`repository_node_artifacts.storage_path`），读写全是 `os.*`，没有存储抽象，go.mod 里也没有 S3 SDK。适合 S3 的是 artifact（sha256 CAS）、AI 附件、agent release 包与备份；仓库发布树依赖软链、硬链、Walk 与 staging rename，改造面最大，放最后。12-31 合入的 peerfs（#180）走的是「本地卷 + 副本复制」路线，制品接 S3 后这条线不再需要它。
- 集群里现成的 MinIO 都是单副本 local-path（20 是 `fuxi` 命名空间的 `minio`，30 是 `rbd-system/minio-0`，100Gi local-path），接过去也还是单点。
- 建议顺序：先把备份做进 S3（脚本级，顺带清掉 20 的 34GB 旧 SQLite 备份），再把 20 的 SQLite 外置 MySQL（同 30），然后给 manage-service 加 blob 抽象接 S3（artifacts → AI 附件 → releases），仓库发布树最后评估。在此之前 `manage-data` 仍要挂 PV，30 的 manage-service 也仍被 node35 锁着（Deployment 里还有 nodeSelector，`buddy-artifacts` 卷也钉在 node35）。

## 2027-01-01 manage-service 文件型数据 S3 后端（代码就绪；随后已切 30，见下文）

- `manage-service` 新增 `internal/pkg/blob`：`BLOB_DRIVER=local`（缺省，落本地目录）或 `s3`（S3 兼容对象存储）。覆盖 artifacts（CAS + 分片上传）、AI 附件、agent release 发布物；`storage_path` 存 `s3://bucket/key`，旧本地绝对路径引用仍按本地文件读（无自动迁移）。仓库发布树（`REPOSITORY_PUBLISH_ROOT`）与关系库不在范围。
- 配置（env）：`BLOB_DRIVER` / `BLOB_S3_ENDPOINT` / `BLOB_S3_BUCKET` / `BLOB_S3_ACCESS_KEY` / `BLOB_S3_SECRET_KEY` / `BLOB_S3_PREFIX` / `BLOB_S3_REGION` / `BLOB_S3_USE_PATH_STYLE` / `BLOB_S3_INSECURE_SKIP_VERIFY`。Helm：`service.blob.*` + `secrets.blobS3SecretKey`（或 existingSecret）；compose：`.env` 同名变量。文档 `manage-service/docs/OBJECT_STORAGE.md`、`deploy/docs/config.md`。
- 备份：`deploy/scripts/backup.sh` 支持 `BACKUP_S3_TARGET`（mc 目标路径 alias/bucket/prefix），本地校验发布成功后上传本轮 tgz/sql 与摘要；不设则行为不变。
- 验证：`go build ./...` 与 blob/conf/artifact/ai/agentrelease/bootstrap/parity 测试通过；本地 SeaweedFS S3 集成测试覆盖直传、分片、读取、Range 下载与删除。未对现网集群切换（30 仍是 local-path manage-data，20 仍是 SQLite）。

## 2027-01-01 命名统一：Nacos 与 K8s 前缀 tuxbuddy → buddy

- Nacos：新建 namespace `buddy`（desc 沿用 ``TuxBuddy 30 (prod-studio)``），从 `tuxbuddy` 复制 kubuddy-prod.yaml / manage-service-prod.yaml / ai-service-prod.yaml 三份配置。新建用户 `buddy-service`（沿用原密码）、角色 `buddy-services`、权限 `buddy:*:*` rw。删除旧 namespace `tuxbuddy` 及旧用户 `tuxbuddy-service`、角色 `tuxbuddy-services`、权限 `tuxbuddy:*:*`。
- K8s：5 个 Secret 复制为 `buddy-db` / `buddy-nacos` / `buddy-redis` / `buddy-ch` / `buddy-oidc`，kubuddy、manage-service、ai-service 三个 Deployment 的 secretKeyRef、`NACOS*_NAMESPACE(_ID)=buddy`、`NACOS*_USERNAME=buddy-service` 同步改掉，旧 `tuxbuddy-*` Secret 已删。
- 未改：`AUTH_OIDC_CLIENT_ID=tuxbuddy-manage`（Zeus 侧登记的 OIDC client id，改它要先在 Zeus 改注册）。
- 验证：3 个 Deployment 滚动完成、全部 Ready；Nacos `buddy` namespace 的 listener 3（kubuddy）+3（manage-service）+1（ai-service）；manage `/readyz`、ai `/api/v2/ai/health`、kubuddy `/ping` 均 200。

## 2027-01-01 Zeus OIDC client 改名 tuxbuddy-manage → buddy-manage

- Zeus 侧 DB（10.10.30.219 zeus_user / zeus_iam）：sso_client.id=4 与 app_client.id=4 的 client_id 改为 buddy-manage（app_id=4 不变，secret / redirect_uris 不变）。
- manage-service：Deployment env AUTH_OIDC_CLIENT_ID=buddy-manage，同时 Nacos buddy/manage-service-prod.yaml 的 auth.oidc.client_id 也改成 buddy-manage（Nacos 覆盖 env，改完滚动重启）。
- 验证：/api/v1/auth/oidc/login（带 Host: manage.infra.murphyyi.com + X-Forwarded-Proto: https）302 的 Location 里 client_id=buddy-manage，紧跟 Zeus authorize 返回 302 到 zeus 登录页（无 invalid_client）。
- 未改：zeus_iam.app.code=tuxbuddy 与显示名 TuxBuddy（IAM 应用 code/显示名）。

## 2027-01-01 继续统一：Zeus IAM 应用 code/名称改 Buddy

- zeus_iam.app id=4：code tuxbuddy → buddy，name TuxBuddy → Buddy。
- zeus_iam.app_role id=4：name TuxBuddy 登录 → Buddy 登录。
- zeus_user.sso_client id=4：name → Buddy 控制台（Studio），remark → Buddy Studio 控制台 OIDC 登录（zeus.infra.murphyyi.com）。
- 历史日志（app_authz_audit / op_log / login_log 里的旧文本）不改。

## 2027-01-01 旧域名 zeus.murphyyi.com 全量切到 zeus.infra.murphyyi.com

- infra 命名空间 21 个含旧域名的 ConfigMap 全改：4 个可变的原地 replace，17 个 immutable 旧快照 delete+recreate（data 与 last-applied 文本都替换）；它们都未被任何 Deployment 引用。
- enjoydream/release-admin：template annotation 键 `zeus.murphyyi.com/public-sso` → `zeus.infra.murphyyi.com/public-sso`，滚动 2/2 完成。
- 保留未动：user-domain Ingress `hg-zeus-fe`（host zeus.murphyyi.com，带 higress permanent-redirect 308 → zeus.infra.murphyyi.com）及其 TLS Secret `fe-tls`，是旧域跳转入口。
- 全集群复查：deploy/sts/ds/cm/ingress/svc/job/cronjob 与 secret 里，旧域名只剩 hg-zeus-fe 的 host + fe-tls 证书。Nacos fuxi 5 个配置里是 0。

## 2027-01-01 30 manage-service 切 S3 对象存储（文件型数据）

- 对象存储：用 rbd-system 的 MinIO（`minio-service.rbd-system.svc.cluster.local:9000`）新建桶 `buddy-manage`，建最小权限策略 `buddy-manage-rw`（仅该桶的 ListBucket / GetObject / PutObject / DeleteObject 等）与用户 `buddymanage`；凭据放 Secret `buddy-s3`（BLOB_S3_ACCESS_KEY / BLOB_S3_SECRET_KEY）。切前把本地 `/data/releases` 的 6 个文件（4 个 agent 包 + manifest-stable.json + m5-shape-probe.bin）拷到桶的 `releases/`，sha256 与 manifest 一致。
- 新二进制：`/artifacts/releases/20270101-v0.11.0-941e7af-blob-s3/manage-service/server`（当前工作树构建，`/version` = `v0.11.0+blob-s3`，含 blob/S3 代码及端口 8080、healthz/readyz 等当时未提交改动）；`configs/config.yaml` 从上个 release 目录复制。
- Deployment manage-service：command 与 CONFIG_PATH 指向新目录；新增 env `BLOB_DRIVER=s3`、`BLOB_S3_ENDPOINT=http://minio-service.rbd-system.svc.cluster.local:9000`、`BLOB_S3_BUCKET=buddy-manage`、`BLOB_S3_REGION=us-east-1`、`BLOB_S3_USE_PATH_STYLE=true`，凭据来自 Secret `buddy-s3`。滚动 3/3 Ready，日志出现 `blob storage backend enabled driver=s3 bucket=buddy-manage`。
- 验证（port-forward 到 svc，admin 密码登录）：artifact 上传后桶里出现 `artifacts/objects/83/83b8…`，下载 200 且字节一致，Range 请求 206；三个副本各自下载 sha256 一致；分片上传（3 片 / 5140B）合并落 CAS 并下载一致；删除后对象从桶里消失；`/api/v1/agent-releases/manifest?channel=stable` 200、`/api/v1/agent-releases/artifacts/manage-agent-0.3.3-arm64` 200、sha256 与 manifest 一致。测试 artifact 已删，桶里只剩 `releases/*` 6 个对象。
- 未动：`manage-data` PVC 仍在（`/data/publish` 发布树、`/data/backups` 旧备份还在本地），`buddy-artifacts` PVC 仍在，Deployment 仍 nodeSelector node35（3 副本都在 node35）。20 环境未切（仍是 SQLite + harbor 镜像部署）。临时 writer pod `blob-art-writer` 已删除。

## 2027-01-01 30 镜像化 + NFS：buddy-artifacts / manage-data 下线，manage-service 副本分散到三节点

- 部署产物改从 Harbor 镜像来（`harbor.infra.murphyyi.com/infra/…`，pullSecret `harbor-creds`）：manage-service `tuxbuddy-manage-service@sha256:4a5bc18f…`（tag `ops-std-20270101-amd64`，此前也从 PVC 二进制打过 `20270101-amd64@sha256:0f05bc8f…`）；ai-service `tuxbuddy-ai-service@sha256:c5617350…`（`ops-std-20270101-amd64`）；manage-frontend `tuxbuddy-manage-frontend:20270101-amd64@sha256:9b2b09cd…`（nginx:alpine + 现网 dist；nginx.conf 仍来自 ConfigMap `manage-nginx-v040`，`manage-vip-tls` 不变）。
- 三个 Deployment 去掉 `/artifacts` 挂载和 command 里的 PVC 路径，加 `imagePullSecrets: harbor-creds`；manage-service 的 `CONFIG_PATH` 改成镜像内 `/app/etc/config.yaml`。
- `buddy-artifacts` PVC 删除（先确认 Deployment 不再引用；旧 Completed pod `m5inspect` / `buddy-seed-lf569` 与 Job `buddy-seed` 持有 pvc-protection，已删）。
- `manage-data` → NFS：新建 `manage-data-nfs`（10Gi，RWX，`nfs-rwx`；NFS 10.10.30.253:/fs/1000/nfs/studio-rke2-data/gitlab/…）。临时 pod tar 复制 `/data`，文件清单 sha256 与源一致；node27 缺 `nfs-common` 首次 mount exit 32，apt 安装后正常。
- manage-service Deployment：`data` 卷换 `manage-data-nfs`，去掉 `nodeSelector: node35`，加 hostname 维度的 preferred podAntiAffinity。3/3 滚动完成，副本分到 node31 / node28 / node27；跨节点读验证通过（node31 写 `/data/.nfs-probe`，node27 读到并删）；`/readyz` ok，`blob storage backend enabled driver=s3 bucket=buddy-manage` 仍在，三副本都能看到 `/data/publish`。旧 `manage-data` PVC 已删；buddy 现在只剩 `manage-data-nfs` 一个 PVC。

## 2027-01-01 后续清理与 20 manage-frontend 升级

- 20（prod-home）manage-frontend：从旧 registry `10.10.10.253:50080/tuxbuddy/manage-frontend@sha256:7f7a902…` 升到 `harbor.infra.murphyyi.com/infra/tuxbuddy-manage-frontend@sha256:8a5d4d03…`（tag `ops-std-20270101-arm64`，与 30 同一份 dist 的 arm64 构建），`imagePullSecrets` 加 `harbor-creds`（保留 regcred）。
- 30 的 ai-service、manage-frontend 去掉 `nodeSelector: node35`（无 PVC，可任意调度）；两者重新调度后落在 node31。
- NFS 上 `/data/backups/pre-tuxbuddy-0.4.0-20261223/manage.sql.gz`（424MB，sha 与 SHA256SUMS 一致）已上传到 `buddy-manage/backups/pre-tuxbuddy-0.4.0-20261223/` 并删本地；`/data/releases`（S3 已有副本）也删本地。NFS 现在只剩 `/data/publish`（2.2MB）与 `/data/artifacts`（tmp）。
