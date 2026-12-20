# 单机面板部署（install-panel.sh）

在单台 Linux 主机上用一条命令部署「面板（manage-service + manage-frontend）+ 本机 manage-agent」：
自动生成密钥、创建默认项目、签发一次性注册令牌、启动本机 agent 并绑定默认项目。
开箱即可登录控制台、看到本机主机并执行内置命令。

支持两种模式：

| 模式 | 适用场景 | 前置要求 |
| --- | --- | --- |
| `systemd`（默认） | 不用 Docker 的内网/离线单机 | Linux + systemd + root；nginx（缺失时脚本尝试按 `apt-get`/`dnf`/`yum` 自动安装） |
| `docker` | 已有 Docker 的单机 | Docker + Docker Compose v2；可拉取镜像（或离线预加载镜像） |

> 本页是**单机面板**的快速入口。多节点/生产集群部署见
> [Docker Compose](deploy-docker.md)、[Kubernetes](deploy-k8s.md)、[systemd 手工部署](deploy-systemd.md)。

## 1. 准备产物

脚本支持 `--package-dir DIR` 指定本地产物目录：

```
<package-dir>/
  server                    # manage-service 二进制（同 service-dist/server；兼容命名为 manage-service）
  manage-agent              # manage-agent 二进制（同 agent-dist/manage-agent）
  frontend/                 # manage-frontend 构建产物 dist/*（index.html、assets/）
  compose.panel.yaml        # 可选；docker 模式缺省使用仓库内 docker/compose.panel.yaml
```

未传 `--package-dir` 时按以下顺序自动探测（找到即用）：

| 产物 | 探测路径 |
| --- | --- |
| `service` | `./service-dist/server` → `../manage-service/bin/manage-service` |
| `manage-agent` | `./agent-dist/manage-agent` → `../manage-agent/bin/manage-agent` |
| `frontend/` | `./frontend-context/dist` → `../manage-frontend/dist` |

产物获取参考：

- service：`make build`（manage-service 仓，Linux 产物 `bin/manage-service`）或 `scripts/release-service.sh`（产物 `service-dist/server`）
- agent：`make build STATIC=1`（manage-agent 仓，产物 `bin/manage-agent`）或 `scripts/release-selfupdate.sh`（产物 `agent-dist/manage-agent`）
- frontend：`npm ci && npm run build`（manage-frontend 仓，产物 `dist/`）

docker 模式镜像默认 `ghcr.io/tuxbuddy/manage-service|manage-frontend|manage-agent:${TAG:-latest}`；
离线环境先 `docker load` 对应镜像并设置 `TAG`（如 `TAG=k3s43`）。

## 2. 参数

```
install-panel.sh [选项]
  --mode systemd|docker     部署形态（默认 systemd）
  --port N                  控制台端口（默认 80）
  --service-port N          manage-service 端口（默认 18080，仅绑定 127.0.0.1）
  --data-dir DIR            docker 模式数据目录（默认 /opt/manage-panel）
  --package-dir DIR         本地产物目录（server、manage-agent、frontend/、compose.panel.yaml）
  --admin-password PASS     admin 初始密码（8+ 位字母数字._@%+-；缺省随机生成）
  --no-install-deps         不自动安装 nginx
  --status                  查看运行状态
  --uninstall [--purge]     卸载（--purge 同时删除数据）
  -h|--help                 显示本帮助
```

脚本需 root/sudo 执行（`--status` 除外）。

## 3. systemd 模式

```bash
sudo bash scripts/install-panel.sh --mode systemd \
  --port 80 --package-dir /path/to/artifacts \
  --admin-password 'YourStrongPassword1'
```

安装内容：

| 项 | 路径 |
| --- | --- |
| service 二进制 | `/usr/local/bin/manage-service` |
| service 环境文件（0600） | `/etc/manage-service/manage-service.env` |
| service 数据（SQLite/制品/仓库） | `/var/lib/manage-service` |
| 前端静态资源 | `/usr/share/manage-console` |
| nginx server 配置 | `/etc/nginx/conf.d/manage-panel.conf` |
| 本机 agent | `/opt/manage-agent`（配置 `/opt/manage-agent/config.yaml`，数据 `/opt/manage-agent/data`） |
| systemd 单元 | `manage-service.service` / `manage-agent.service` |

要点：

- `manage-service` 以 `SERVER_MODE=release`、`SERVER_HOST=127.0.0.1` 运行，仅回环监听；
  对外只暴露 nginx 控制台端口。
- 本机 agent 走 `http://127.0.0.1:<service-port>`，`execute_commands: true`、`enable_metrics: true`；
  其余高风险开关（`enable_ops` 等）保持默认关闭。
- nginx 使用单机专用模板 `nginx/manage-panel.conf.tmpl`（不含依赖独立 `ai-service` 的 `/ai/` 上游），
  写入 `/etc/nginx/conf.d/manage-panel.conf`，不覆盖发行版 `/etc/nginx/nginx.conf`。
- 安装脚本通过 `scripts/install-agent.sh` 安装本机 agent（传 `EXECUTE_COMMANDS=true`）。

## 4. docker 模式

```bash
sudo TAG=latest bash scripts/install-panel.sh --mode docker \
  --port 80 --admin-password 'YourStrongPassword1'
```

数据目录默认 `/opt/manage-panel`（`--data-dir` 可改），生成文件：

| 文件 | 说明 |
| --- | --- |
| `.env`（0600） | `TAG` / `SERVICE_PORT` / `CONSOLE_PORT` / `PANEL_HOSTNAME` / 三个密钥 |
| `compose.panel.yaml` | 单机面板 compose（项目名 `manage-panel`，来自 `docker/compose.panel.yaml`） |
| `manage-panel-container.conf` | 前端容器 nginx 主配置 |
| `manage-panel-server.conf` | 渲染后的 nginx 片段（`$upstream_proto` map + `upstream manage_service`（keepalive）+ server 块，上游 `manage-service:18080`） |
| `agent-config.yaml`（0600） | 本机 agent 配置（一次性注册令牌、`execute_commands: true`） |

容器职责：

- `manage-service`：`SERVER_MODE=release`、SQLite 卷 `panel-data`、端口只发布到 `127.0.0.1:<service-port>`；
- `manage-frontend`：nginx 托管前端并反代 `/api`、`/repo` 到 `manage-service`；
- `manage-agent`：`pid: host` + `/sys:/sys:ro`（沿用 observability 档能力），状态卷 `panel-agent-state`
  持久化 agent 身份。

常用命令（在数据目录执行）：

```bash
docker compose --project-name manage-panel --env-file .env -f compose.panel.yaml ps
docker compose --project-name manage-panel --env-file .env -f compose.panel.yaml logs -f manage-service
```

> **采集口径说明**：docker 模式 agent 以 `pid: host` + 只读挂载宿主根（`/:/host:ro`）运行，
> 并配置 `metrics_host_root: /host`——CPU/内存/磁盘/负载/网络等主机指标为**宿主机口径**
> （与 systemd 模式一致）；`/sys` 只读供内核观测探针按需启用。
> 注意：该语义针对**真实 Linux 宿主机**（`/host` 即宿主根，`statfs` 为宿主文件系统）。
> macOS 上的 Docker Desktop 是开发环境特例——`/` bind 经 virtiofs 指向 mac 文件系统
>（`/host` 下可见 `/Users` 等），磁盘数字反映 Docker Desktop 配额而非 VM/真实服务器，
> 不作为口径判据。

## 5. 自动初始化流程（两种模式共用）

1. 生成（或复用已有）`AUTH_JWT_SECRET` / `ADMIN_INITIAL_PASSWORD` / `AGENT_REGISTER_TOKEN`，写入 0600 文件；
2. 等待 `GET /health` 就绪；
3. `POST /api/v1/auth/login` 用 admin 初始密码登录（token 仅内存使用，不落盘）；
4. 查找名为 `默认项目` 的项目，不存在则 `POST /api/v1/projects` 创建；
5. `POST /api/v1/agent-register-tokens` 签发一次性注册令牌（release 模式默认 `AGENT_ONETIME_TOKEN_ONLY=true`，
   本机 agent 必须使用一次性令牌注册，不使用共享令牌）；
6. 启动本机 agent → 轮询 `GET /api/v1/agents` 找到本机节点（按 hostname 匹配）→
   `PATCH /api/v1/agents/:agent_id/assignment` 绑定到默认项目；
7. 打印控制台 URL、admin 初始密码（仅首次安装）、数据目录与排障命令。

bootstrap 登录使用 `ADMIN_INITIAL_PASSWORD`；若环境已改密导致登录失败，脚本会告警并跳过默认项目/本机 agent 绑定
（不视为安装失败），已有面板配置与数据不受影响。

## 6. 幂等与升级

- **重跑安装脚本**：复用已有 env/.env、密钥、admin 密码、数据卷与 agent 身份；不会重新生成密钥或覆盖密码，
  不会重复创建默认项目（按名称查询幂等）。
- **升级**：
  - systemd：更新 `--package-dir` 产物后重跑 `install-panel.sh --mode systemd`（覆盖二进制，重启 unit）；
  - docker：`docker load` 新镜像 / 调 `TAG` 后重跑 `install-panel.sh --mode docker`
    （`compose up -d` 滚动更新容器）。
- **状态**：

  ```bash
  bash scripts/install-panel.sh --status --mode systemd
  bash scripts/install-panel.sh --status --mode docker
  ```

- **卸载**：

  ```bash
  # 停服务/容器并移除单元与 nginx 配置，保留数据
  sudo bash scripts/install-panel.sh --mode systemd --uninstall
  sudo bash scripts/install-panel.sh --mode docker --uninstall

  # 同时删除数据（SQLite、agent 数据、静态资源、数据目录/数据卷）
  sudo bash scripts/install-panel.sh --mode systemd --uninstall --purge
  sudo bash scripts/install-panel.sh --mode docker --uninstall --purge
  ```

## 7. 安全边界

- service 端口只绑定/发布在 `127.0.0.1`；对外只暴露控制台端口（nginx / frontend 容器）。
- 环境文件与 agent 配置权限 `0600`；bootstrap 登录 token 不落盘、不打印；一次性注册令牌不输出到 stdout。
- release 模式校验全部满足：随机 `AUTH_JWT_SECRET`、`ADMIN_INITIAL_PASSWORD` 非 `admin123`、
  未启用独立 agent 监听（不需要 TLS 证书）。
- 控制台前端 release 构建依赖 Cookie 会话，env 固定设置 `AUTH_COOKIE_ENABLED=true`。
- 本机 agent 默认 `execute_commands: true`、`enable_terminal: true`（命令执行有审计与超时清理，
  远程终端为会话式 shell、输入/输出落库审计、会话有项目权限校验；面板登录受鉴权控制），
  `enable_ops` / `allow_upgrade` / `allow_restart` / `allow_package_install` 保持默认关闭。
- 首次安装打印的随机初始密码仅显示一次，请登录后立即改密。

## 8. 排障

| 现象 | 排查 |
| --- | --- |
| 等待健康检查超时 | `journalctl -u manage-service -n 100`（systemd）或 `docker compose ... logs manage-service`（docker）；确认 `--service-port` 未被占用 |
| nginx 校验失败 | `nginx -t`；检查 `/etc/nginx/conf.d/manage-panel.conf`；端口冲突时用 `--port` 换端口 |
| 本机 agent 未注册 | `journalctl -u manage-agent -n 100` / `docker compose ... logs manage-agent`；确认 hostname 与 `hostname` 命令一致（docker 模式由 `.env` 的 `PANEL_HOSTNAME` 设置容器 hostname） |
| 重跑提示 admin 登录失败 | 说明已修改 admin 密码；如需重新 bootstrap，使用当前密码手动登录控制台完成项目/节点绑定 |
| release 校验失败 | 确认未残留 `SERVER_MODE=debug`/`admin123` 等旧 env；重跑脚本会复用已有密钥 |
| 缺 nginx | 脚本会尝试用 `apt-get` / `dnf` / `yum` 安装；离线环境先安装 nginx，或加 `--no-install-deps` 前先手动装好 |

自测：`bash scripts/ci/panel-selftest.sh`（无 root/无 docker/无网络，stub 系统命令并模拟 API）。
