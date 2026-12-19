# 单机面板部署设计（Deploy Panel Single Host）

> 日期：2026-12-19 · 状态：已确认（设计阶段）
> 范围：`manage` 仓（脚本 / compose 模板 / nginx 配置 / 文档），少量扩展 `install-agent.sh`。
> 目标：用一条命令在单台 Linux 主机上部署「面板（manage-service + manage-frontend）+ 本机 manage-agent」，
> 完成自动初始化、本机 agent 自动接入默认项目，提供 1Panel 式的单机面板开箱体验。

## 1. 背景与目标

现状：`manage` 已支持 Docker Compose（service + frontend，agent 走 `observability` profile 且需手工准备配置）、
Helm、systemd 文档手工安装，但没有“一条命令装好单机面板”的入口；首次部署后还需要手工建项目、绑定节点、
开启命令执行。

目标：

1. 单机 Linux 主机上提供统一入口脚本 `scripts/install-panel.sh`，支持两种模式：
   - `--mode systemd`：systemd 直装（service + frontend dist + nginx + 本机 agent）；
   - `--mode docker`：Docker Compose 单机包（service + frontend + 本机 agent）。
2. 自动完成初始化：生成密钥、启动面板、创建默认项目、签发一次性注册令牌、
   启动本机 agent 并绑定默认项目；本机 agent 默认 `execute_commands: true`、`enable_metrics: true`。
3. 幂等可重跑：保留已有密钥、数据与 agent 身份。
4. 不影响现有 Compose / Helm / systemd 多节点部署路径。

非目标：

- 不做前端内嵌进 manage-service（确认继续由 nginx / 独立前端容器托管）。
- 不改控制面协议与数据库结构。
- 不做多机面板集群编排；多机仍由控制面 + 外部 agent 接入完成。
- 不自动安装 Docker / systemd 以外的依赖（nginx 缺失时按包管理器尝试安装，可用 `--no-install-deps` 关闭）。

## 2. 关键约束（探查结论）

- **release 模式一次性令牌**：`SERVER_MODE=release` 时 `AGENT_ONETIME_TOKEN_ONLY` 默认 `true`，
  共享 `AGENT_REGISTER_TOKEN` 不作为注册凭证；bootstrap 必须先登录 admin，再调
  `POST /api/v1/agent-register-tokens` 签发一次性令牌写入本机 agent 配置。
- **release 模式校验**：要求非默认 `AUTH_JWT_SECRET`、`ADMIN_INITIAL_PASSWORD`，且若配置
  `AGENT_HTTP_LISTEN_ADDR` 必须同时配置 TLS。单机面板不启用独立 agent 监听，agent 走主监听器
  `http://127.0.0.1:18080`（回环明文，nginx 只对控制台端口暴露）。
- **绑定接口**：节点绑定项目用 `PATCH /api/v1/agents/:agent_id/assignment`，
  body `{project_id, cluster_id}`；`POST /api/v1/projects/:project_id/agents` 是手工导入资产。
- **登录接口**：`POST /api/v1/auth/login` 返回 `data.token`（JWT），bootstrap 仅内存使用，不落盘。
- **agent 路径约定**：`/opt/manage-agent`、systemd 单元 `manage-agent.service`、配置
  `/opt/manage-agent/config.yaml`、数据目录 `/opt/manage-agent/data`。
- **部署路径约定**：service 二进制 `/usr/local/bin/manage-service`、env
  `/etc/manage-service/manage-service.env`、数据 `/var/lib/manage-service`、前端静态
  `/usr/share/manage-console`。

## 3. 总体方案

采用「统一入口脚本 + 共享 bootstrap」：

```
scripts/install-panel.sh
├── 解析参数 / 校验环境
├── 准备产物（--package-dir 本地目录；或发布包/镜像）
├── 渲染密钥与配置（幂等）
├── 分支 mode:
│   ├── systemd: 安装 service/frontend/nginx，写 systemd unit，systemctl enable --now
│   └── docker : 生成 .env + agent-config.yaml，docker compose -f compose.panel.yaml up -d service frontend
├── 共享 bootstrap（curl）：/health → login → 默认项目 → 一次性注册令牌
├── 启动本机 agent（systemd: 复用 install-agent.sh；docker: compose up agent）
└── 等待 agent 注册 → 绑定默认项目 → 打印访问信息
```

### 3.1 目录与文件

| 文件 | 说明 |
| --- | --- |
| `scripts/install-panel.sh` | 新增，唯一入口；含 `install`（默认）/`status` / `uninstall [--purge]` |
| `scripts/install-agent.sh` | 扩展：支持 `EXECUTE_COMMANDS` 环境变量（默认保持 `false`，面板安装时传 `true`）；其余行为不变 |
| `docker/compose.panel.yaml` | 新增，独立 compose 项目 `manage-panel`，不污染现有 `compose.yaml` |
| `nginx/manage-console.conf` | 现有容器 nginx 全量配置，保持不动 |
| `nginx/manage-panel.conf.tmpl` | 新增，单机面板专用 `server` 块模板（占位 `__LISTEN_PORT__` / `__SERVICE_ADDR__` / `__CONSOLE_ROOT__`；不含依赖 `ai-service` 主机的 `/ai/` location），systemd 模式渲染到 `/etc/nginx/conf.d/manage-panel.conf` |
| `scripts/ci/panel-selftest.sh` | 新增，脚本单元/自测 |
| `docs/deploy-panel.md` | 新增，单机面板安装/升级/卸载/排障文档 |
| `README.md`、`docs/quickstart.md` | 更新文档索引，补充单机面板入口 |

### 3.2 脚本参数

```
install-panel.sh [options]
  --mode systemd|docker     部署形态，默认 systemd
  --port N                  控制台端口，默认 80
  --service-port N          manage-service 端口，默认 18080（仅绑定 127.0.0.1）
  --package-dir DIR         本地产物目录（离线/源码构建产物）；缺省自动探测兄弟仓/本仓构建产物
  --admin-password PASS     admin 初始密码；缺省随机生成
  --no-install-deps         不自动安装 nginx（systemd 模式）
  --status                  查看面板运行状态
  --uninstall [--purge]     卸载；--purge 同时删除数据（默认保留数据）
```

`--package-dir` 期望布局（与现有 `service-dist/`、`agent-dist/`、`manage-frontend/dist/` 产物对齐；
脚本缺文件时给出明确报错）：

```
<package-dir>/
  server                    # manage-service 二进制（同 service-dist/server；兼容命名为 manage-service）
  manage-agent              # manage-agent 二进制（同 agent-dist/manage-agent）
  frontend/                 # manage-frontend 构建产物 dist/*（index.html、assets/）
  compose.panel.yaml        # 可选；缺省使用仓库内 docker/compose.panel.yaml
```

docker 模式镜像默认 `ghcr.io/tuxbuddy/<name>:${TAG:-latest}`（离线环境先 `docker load` 并设置 `TAG`，
或用 `--package-dir` 中自带的 compose 文件与本地镜像）。

未传 `--package-dir` 时按以下顺序自动探测（找到即用，全部缺失时报错并提示先构建/准备产物）：
`service` 取 `./service-dist/server` 或 `../manage-service/bin/manage-service`；`manage-agent` 取
`./agent-dist/manage-agent` 或 `../manage-agent/bin/manage-agent`；`frontend/` 取
`./frontend-context/dist` 或 `../manage-frontend/dist`。

### 3.3 systemd 模式

1. 检查 root、Linux、`systemctl`、`nginx`（缺失时按 `apt-get` / `dnf` / `yum` 尝试安装，失败给出提示；
   `--no-install-deps` 跳过）。
2. 安装 `manage-service` 到 `/usr/local/bin/manage-service`，创建系统用户 `manage-service` 与
   `/var/lib/manage-service`、`/var/log/manage-service`。
3. 写入 `/etc/manage-service/manage-service.env`（0600，root:root）：
   ```
   SERVER_MODE=release
   SERVER_HOST=127.0.0.1
   SERVER_PORT=<service-port>
   DB_DRIVER=sqlite
   DB_NAME=/var/lib/manage-service/app.db
   ARTIFACT_ROOT=/var/lib/manage-service/artifacts
   REPOSITORY_PUBLISH_ROOT=/var/lib/manage-service/publish
   AI_ATTACHMENT_DIR=/var/lib/manage-service/ai-attachments
   AUTH_JWT_SECRET=<随机 hex>
   ADMIN_INITIAL_PASSWORD=<用户指定或随机>
   AGENT_REGISTER_TOKEN=<随机 hex>
   ```
   已存在 env 时读取并复用 `AUTH_JWT_SECRET` / `ADMIN_INITIAL_PASSWORD` / `AGENT_REGISTER_TOKEN`，不覆盖。
4. 安装 `manage/systemd/manage-service.service`，`systemctl daemon-reload && systemctl enable --now manage-service`。
5. 复制前端 `dist/` 到 `/usr/share/manage-console`；用 `nginx/manage-panel.conf.tmpl` 渲染
   `server` 块（`__LISTEN_PORT__` → `<port>`，`__SERVICE_ADDR__` → `http://127.0.0.1:<service-port>`，
   `__CONSOLE_ROOT__` → `/usr/share/manage-console`），写入
   `/etc/nginx/conf.d/manage-panel.conf`（不覆盖发行版 `/etc/nginx/nginx.conf`），
   `nginx -t` 后 `systemctl enable nginx && systemctl reload-or-restart nginx`。
6. bootstrap 完成后，以 `CONTROL_PLANE_URL=http://127.0.0.1:<service-port>`、
   `REGISTER_TOKEN=<一次性令牌>`、`EXECUTE_COMMANDS=true` 调用 `scripts/install-agent.sh <agent二进制>`
   安装并启动本机 agent（状态目录 `/opt/manage-agent/data` 持久化）。

### 3.4 docker 模式

`docker/compose.panel.yaml`（`name: manage-panel`）：

| 服务 | 镜像/构建 | 关键配置 |
| --- | --- | --- |
| `manage-service` | `ghcr.io/tuxbuddy/manage-service:${TAG:-latest}` 或本地构建 | `SERVER_MODE=release`、SQLite、卷 `panel-data:/data`；端口 `127.0.0.1:${SERVICE_PORT:-18080}:18080`；healthcheck `/health` |
| `manage-frontend` | `ghcr.io/tuxbuddy/manage-frontend:${TAG:-latest}` 或本地构建 | 挂载 `../nginx/manage-console.conf`；端口 `${CONSOLE_PORT:-80}:80`；`depends_on` service healthy |
| `manage-agent` | `ghcr.io/tuxbuddy/manage-agent:${TAG:-latest}` 或本地构建 | 挂载生成的 `agent-config.yaml`；卷 `panel-agent-state:/opt/manage-agent/data`；`pid: host`、`/sys:/sys:ro`（沿用 observability 档能力）；`depends_on` service healthy |

脚本：

1. 创建数据目录（默认 `/opt/manage-panel` 或 `--data-dir` 可配），生成 `.env`（0600）与初始
   `agent-config.yaml`（占位注册令牌）。
2. `docker compose -f compose.panel.yaml up -d manage-service manage-frontend`，等待 `/health`。
3. bootstrap 拿到一次性注册令牌后渲染 `agent-config.yaml`（`base_url=http://manage-service:18080`、
   `execute_commands: true`、`enable_metrics: true`、`register_token=<一次性令牌>`），
   `docker compose up -d manage-agent`。
4. 轮询本机 agent 注册并绑定默认项目。
5. 容器内 agent 采集口径：与现有 observability 档一致（`pid: host` + `/sys` 只读），
   磁盘等部分指标可能反映容器命名空间；文档中如实标注，不伪造数据。

### 3.5 共享 bootstrap

两种模式统一调用（shell + curl，依赖 `python3` 或 `jq` 解析 JSON；脚本探测可用工具）：

1. 轮询 `GET /health`（超时约 60s）；
2. `POST /api/v1/auth/login` `{username:"admin", password:<初始密码>}` 获取 `data.token`（仅内存变量）；
   若登录失败且 env 中已有配置（可能是已改密的重跑场景），打印提示并跳过后续 bootstrap（不视为安装失败）。
3. `GET /api/v1/projects` 查找名为 `默认项目` 的项目；不存在则 `POST /api/v1/projects` 创建；
4. `POST /api/v1/agent-register-tokens` 签发一次性注册令牌（记录 id/令牌，仅写入 agent 配置，权限 0600）；
5. 启动 agent；轮询 `GET /api/v1/agents` 找到本机节点（hostname/ip/mac/uuid 任一匹配；
   实现阶段以 agent 上报的 uuid/mac/hostname 为准）；
6. `PATCH /api/v1/agents/:agent_id/assignment` `{project_id:<默认项目id>, cluster_id:0}`；
7. 输出：控制台 URL、admin 用户名/初始密码（随机生成时）、数据目录、查看日志与卸载命令。

### 3.6 幂等与错误处理

- 重跑 `install-panel.sh`：复已存在的 env `.env` / 数据卷 / agent state；不重新生成密钥、不覆盖 admin 密码、
  不重复建项目（按名称查询幂等）；一次性令牌每次签发新令牌并更新 agent 配置（旧令牌自然失效）。
- 步骤失败（health 超时、登录失败、agent 未注册、绑定失败）给出明确错误与排障命令（`journalctl -u ...` /
  `docker compose logs ...`），不回滚已安装的数据文件，允许重跑修复。
- 卸载：systemd 停止并禁用 unit（`manage-service`、`manage-agent`）、移除 nginx 配置；docker 模式
  `docker compose down`；`--purge` 时删除数据目录与 `/var/lib/manage-service`、`/opt/manage-agent/data`。

## 4. 安全约束

- service 端口只监听/发布在 `127.0.0.1`，对外仅暴露控制台端口（nginx/前端容器）。
- 密钥文件权限 0600；bootstrap 登录 token 不落盘、不打印。
- release 模式启动校验全部通过：随机 `AUTH_JWT_SECRET`、强 `ADMIN_INITIAL_PASSWORD`，不启用独立
  agent 监听（不需要 TLS 证书）。
- 本机 agent 默认 `execute_commands: true`（与 1Panel 式面板开箱可用对齐，面板访问受登录鉴权控制，
  命令执行有审计与超时清理）；`enable_ops` 等高风险开关保持默认关闭。
- 一次性注册令牌只写入 agent 配置（`0600`），不出现在 stdout 日志。

## 5. 测试与验收

### 5.1 脚本自测（`scripts/ci/panel-selftest.sh`）

- 参数解析与非法参数报错（未知 mode、非 root、缺 `--package-dir` 产物）；
- 密钥生成与 env 渲染（0600 权限、重跑复用已有值）；
- nginx 配置渲染（上游改写为 `127.0.0.1:<service-port>`、listen 端口替换）；
- docker 模式 `compose.panel.yaml` 渲染（`docker compose config` 校验）；
- 使用临时目录 + 桩命令（fake `systemctl`/`curl`/`nginx`）验证 bootstrap 调用顺序与幂等跳过逻辑。

### 5.2 端到端验收

在 Linux 环境分别执行：

1. `--mode systemd`（systemd 主机/容器，本地构建产物或离线包）
2. `--mode docker`（Docker + Compose v2）

验收项：

- 控制台登录成功（admin / 初始密码）；
- 本机 agent 自动注册、在线，且已绑定到“默认项目”；
- `GET /api/v1/agents/:id/metrics` / 监控页出现 CPU/内存/磁盘/网络数据；
- 内置命令“主机信息”批量下发执行成功、输出可见；
- 重跑安装脚本幂等（数据与 agent 身份保留）；
- `--uninstall` 停服干净，`--purge` 清理数据。

### 5.3 文档

- 新增 `docs/deploy-panel.md`：单机面板 systemd / Docker 两种模式安装、升级、卸载、排障、默认凭证与安全说明；
- `README.md` 文档索引与 `docs/quickstart.md` 增加单机面板入口。

## 6. 与其它子项目的关系

本子项目只做「单机面板部署」。后续子项目：
- ① 监控 + 告警（告警管理前端、通知渠道、基础监控总览）；
- ③ 远程执行终端/脚本（交互式 Web 终端、脚本库）；
- ② 多机主机管理完善。
单机面板会成为前三个子项目最方便的本地验证载体。
