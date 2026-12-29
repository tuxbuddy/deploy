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
- 验收：`/health` ok；`/version` = `v0.9.0+e09a880`（commit `e09a880`）；前端首页入口 `assets/index-9309ddd4.js`；`ai-service` `/api/v2/ai/health` `commit=48b1883`、`version=0.3.0`；三个 Deployment 均 1/1。
- 回滚：manage-service 把 command 与 `CONFIG_PATH` 指回 `/artifacts/releases/v0.6.0-zeus-binding-20261225/manage-service/…`；manage-frontend 把 subPath 改回 `releases/v0.6.0-zeus-binding-20261225/frontend`；ai-service command 改回 `/artifacts/releases/v0.4.0/ai-service/server`。注意 `manage` 库已执行加法迁移（新增列/表），回退二进制前需确认旧版本对多做列的兼容性。
