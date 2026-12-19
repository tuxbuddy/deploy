# 单机面板部署 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 一条命令在单台 Linux 主机上部署 manage 单机面板（manage-service + manage-frontend + 本机 manage-agent），支持 systemd 直装与 Docker Compose 两种模式，自动初始化并绑定默认项目。

**Architecture:** 新增统一入口 `scripts/install-panel.sh`：按 `--mode systemd|docker` 安装面板组件，再走共享 bootstrap（`/health` → admin 登录 → 默认项目 → 一次性注册令牌），启动本机 agent 并 `PATCH /api/v1/agents/:id/assignment` 绑定项目。systemd 模式复用现有 systemd unit / `install-agent.sh` / nginx；docker 模式新增独立 `docker/compose.panel.yaml` 与单机专用 nginx 配置模板。不改控制面协议与数据模型。

**Tech Stack:** Bash 3.2 兼容脚本、nginx、systemd、Docker Compose v2、manage-service REST API（`/api/v1`）。

**Spec:** `docs/superpowers/specs/2026-12-19-panel-single-host-deploy-design.md`

## Global Constraints

- 脚本必须 bash 3.2 兼容（macOS 基线），通过 `bash -n` 与 `shellcheck`（`scripts/ci/selftest.sh` 门禁）。
- 错误只写 stderr；stdout 只输出进度/结果；错误文案使用中文，便于 `expect_fail` 断言。
- 所有 `PANEL_*` 路径环境变量仅用于自测覆盖，生产默认值见 spec §3.3/§3.4。
- `SERVER_MODE=release`：必须随机 `AUTH_JWT_SECRET`、非 `admin123` 的 `ADMIN_INITIAL_PASSWORD`、非空 `AGENT_REGISTER_TOKEN`；不设置 `AGENT_HTTP_LISTEN_ADDR`（避免 release 强制 TLS 校验）。
- release 模式默认 `AGENT_ONETIME_TOKEN_ONLY=true`：本机 agent 注册必须使用 `POST /api/v1/agent-register-tokens` 签发的一次性令牌，不能用共享令牌。
- 绑定项目接口：`PATCH /api/v1/agents/:agent_id/assignment`，body `{"project_id":<id>,"cluster_id":0}`。
- 控制台前端 release 构建依赖 Cookie 会话：env 必须带 `AUTH_COOKIE_ENABLED=true`。
- service 端口仅绑定/发布在 `127.0.0.1`，对外只暴露控制台端口。
- 不修改现有 `docker/compose.yaml`、`nginx/manage-console.conf`、Helm chart 与 `docs/deploy-systemd.md` 行为。
- 文件权限：env / agent 配置 0600；前端静态 0644 目录 0755；systemd unit 0644。

---

### Task 1: install-agent.sh 支持 EXECUTE_COMMANDS

**Files:**
- Modify: `scripts/install-agent.sh:57-58`
- Test: `scripts/ci/install-agent-e2e.sh`

**Interfaces:**
- Produces: 环境变量 `EXECUTE_COMMANDS`（默认 `false`）写入 agent 配置 `control_plane.execute_commands`。

- [ ] **Step 1: 在 install-agent-e2e.sh 末尾追加断言**

在 `scripts/ci/install-agent-e2e.sh` 的 “正常安装” 段（`grep -q 'insecure_skip_verify: false' ...` 之后）加：

```bash
grep -q 'execute_commands: false' /opt/manage-agent/config.yaml \
    && ok "config.execute_commands 默认 false" || fail "execute_commands 默认值错误"
```

并在该段末尾（`systemctl reload+enable 已调用` 断言之后）追加：

```bash
echo "== EXECUTE_COMMANDS=true 覆盖 =="
rm -rf /opt/manage-agent
CONTROL_PLANE_URL="https://manage.example.com" \
REGISTER_TOKEN="tok123" \
EXECUTE_COMMANDS="true" \
DOWNLOAD_URL="file:///tmp/manage-agent" \
SHA256="$SUM" \
bash "$ROOT/scripts/install-agent.sh" >/tmp/install-exec.log 2>&1 \
    && ok "EXECUTE_COMMANDS 安装退出 0" || fail "EXECUTE_COMMANDS 安装失败（见 /tmp/install-exec.log）"
grep -q 'execute_commands: true' /opt/manage-agent/config.yaml \
    && ok "config.execute_commands 已开启" || fail "execute_commands 未按 EXECUTE_COMMANDS=true 渲染"
```

- [ ] **Step 2: 运行测试确认失败**

Run: `bash scripts/ci/install-agent-e2e.sh`（Linux 容器内；本机 macOS 可跑 `bash -n scripts/ci/install-agent-e2e.sh` 先确认语法）
Expected: `execute_commands: true` 断言 FAIL（当前脚本硬编码 false）。

- [ ] **Step 3: 修改 install-agent.sh**

把 `scripts/install-agent.sh` 中：

```yaml
  execute_commands: false      # 允许控制台下发自定义命令后改为 true
```

改为：

```yaml
  execute_commands: ${EXECUTE_COMMANDS:-false}      # 默认 false；单机面板安装脚本传 true
```

- [ ] **Step 4: 重新运行测试确认通过**

Run: `bash scripts/ci/install-agent-e2e.sh`
Expected: 全部 ok，包括新增两条断言。

- [ ] **Step 5: Commit**

```bash
git add scripts/install-agent.sh scripts/ci/install-agent-e2e.sh
git commit -m "feat(panel): install-agent 支持 EXECUTE_COMMANDS 环境变量"
```

---

### Task 2: 单机面板 nginx 模板与 compose 模板

**Files:**
- Create: `nginx/manage-panel.conf.tmpl`
- Create: `nginx/manage-panel-container.conf`
- Create: `docker/compose.panel.yaml`
- Test: `scripts/ci/selftest.sh`（YAML 解析列表加入 compose.panel.yaml）

**Interfaces:**
- Produces: 模板占位符 `__LISTEN_PORT__` / `__SERVICE_ADDR__` / `__CONSOLE_ROOT__`；compose 文件依赖 `.env` 中的 `TAG` / `SERVICE_PORT` / `CONSOLE_PORT` / `PANEL_HOSTNAME` / `AUTH_JWT_SECRET` / `ADMIN_INITIAL_PASSWORD` / `AGENT_REGISTER_TOKEN`，以及同目录 `manage-panel-container.conf` / `manage-panel-server.conf` / `agent-config.yaml`。

- [ ] **Step 1: 写 nginx server 块模板 `nginx/manage-panel.conf.tmpl`**

```nginx
# manage 单机面板 nginx server 块模板（systemd 模式渲染到 /etc/nginx/conf.d/manage-panel.conf；
# docker 模式渲染为 manage-panel-server.conf 由 manage-panel-container.conf include）。
# 占位符由 scripts/install-panel.sh 替换：
#   __LISTEN_PORT__    对外控制台端口（systemd: --port；docker: 80）
#   __SERVICE_ADDR__   manage-service 上游地址（如 http://127.0.0.1:18080）
#   __CONSOLE_ROOT__   前端静态目录（systemd: /usr/share/manage-console；docker: /usr/share/nginx/html）
server {
    listen __LISTEN_PORT__ default_server;
    listen [::]:__LISTEN_PORT__ default_server;
    server_name _;
    root __CONSOLE_ROOT__;
    index index.html;

    gzip on;
    gzip_comp_level 5;
    gzip_min_length 1024;
    gzip_vary on;
    gzip_types text/css application/javascript application/json image/svg+xml;

    client_max_body_size 2200m;
    client_body_timeout 300s;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location /api/ {
        proxy_pass __SERVICE_ADDR__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 300s;
    }

    # AI 助手 BFF（/api/v2/ai/*，SSE 流式，不缓冲）
    location /api/v2/ai/ {
        proxy_pass __SERVICE_ADDR__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding on;
        proxy_read_timeout 600s;
    }

    # 公开镜像源（无 JWT；包体已压缩，关闭 gzip）
    location /repo/ {
        gzip off;
        proxy_pass __SERVICE_ADDR__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_read_timeout 600s;
    }

    location = /index.html {
        add_header Cache-Control "no-store, must-revalidate" always;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        expires -1;
        try_files $uri =404;
    }

    location /assets/ {
        add_header Cache-Control "public, max-age=31536000, immutable" always;
        add_header X-Content-Type-Options "nosniff" always;
        expires 1y;
        try_files $uri =404;
    }

    location / {
        add_header Cache-Control "no-store, must-revalidate" always;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        try_files $uri $uri/ /index.html;
    }
}
```

- [ ] **Step 2: 写容器 nginx 主配置 `nginx/manage-panel-container.conf`**

```nginx
# 单机面板 docker 模式前端容器 nginx 主配置（不 include /etc/nginx/conf.d/*.conf，
# 只 include 由 install-panel.sh 渲染的 manage-panel-server.conf，避免与镜像默认 default.conf 端口冲突）。
user nginx;
worker_processes auto;
error_log /var/log/nginx/error.log warn;
pid /run/nginx.pid;

events {
    worker_connections 1024;
}

http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                    '$status $body_bytes_sent "$http_referer" "$http_user_agent"';
    access_log /var/log/nginx/access.log main;

    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;

    include /etc/nginx/conf.d/manage-panel-server.conf;
}
```

- [ ] **Step 3: 写 `docker/compose.panel.yaml`**

```yaml
# 单机面板部署（service + frontend + 本机 agent），由 scripts/install-panel.sh --mode docker 调度。
# 同目录需要脚本生成的：.env、manage-panel-container.conf、manage-panel-server.conf、agent-config.yaml。
name: manage-panel

services:
  manage-service:
    image: ghcr.io/tuxbuddy/manage-service:${TAG:-latest}
    environment:
      SERVER_MODE: release
      SERVER_HOST: 0.0.0.0
      SERVER_PORT: "18080"
      MIGRATION_MODE: ${MIGRATION_MODE:-auto}
      DB_DRIVER: sqlite
      DB_NAME: /data/app.db
      ARTIFACT_ROOT: /data/artifacts
      REPOSITORY_PUBLISH_ROOT: /data/publish
      AI_ATTACHMENT_DIR: /data/ai-attachments
      AUTH_COOKIE_ENABLED: "true"
      AUTH_COOKIE_SECURE: auto
      AUTH_COOKIE_SAMESITE: lax
      AUTH_JWT_SECRET: ${AUTH_JWT_SECRET:?set AUTH_JWT_SECRET in .env}
      ADMIN_INITIAL_PASSWORD: ${ADMIN_INITIAL_PASSWORD:?set ADMIN_INITIAL_PASSWORD in .env}
      AGENT_REGISTER_TOKEN: ${AGENT_REGISTER_TOKEN:?set AGENT_REGISTER_TOKEN in .env}
    volumes:
      - panel-data:/data
    ports:
      - "127.0.0.1:${SERVICE_PORT:-18080}:18080"
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://127.0.0.1:18080/health"]
      interval: 30s
      timeout: 5s
      retries: 5
      start_period: 10s

  manage-frontend:
    image: ghcr.io/tuxbuddy/manage-frontend:${TAG:-latest}
    volumes:
      - ./manage-panel-container.conf:/etc/nginx/nginx.conf:ro
      - ./manage-panel-server.conf:/etc/nginx/conf.d/manage-panel-server.conf:ro
    ports:
      - "${CONSOLE_PORT:-80}:80"
    depends_on:
      manage-service:
        condition: service_healthy
    restart: unless-stopped

  manage-agent:
    image: ghcr.io/tuxbuddy/manage-agent:${TAG:-latest}
    hostname: "${PANEL_HOSTNAME:?set PANEL_HOSTNAME in .env}"
    pid: "host"
    volumes:
      - ./agent-config.yaml:/opt/manage-agent/config.yaml:ro
      - panel-agent-state:/opt/manage-agent/data
      - /sys:/sys:ro
    depends_on:
      manage-service:
        condition: service_healthy
    restart: unless-stopped

volumes:
  panel-data:
  panel-agent-state:
```

- [ ] **Step 4: selftest.sh 的 YAML 解析列表加入 compose.panel.yaml**

把 `scripts/ci/selftest.sh` 中的：

```python
for f in ["docker/compose.yaml", "docker/compose.relay.yaml"]:
```

改为：

```python
for f in ["docker/compose.yaml", "docker/compose.relay.yaml", "docker/compose.panel.yaml"]:
```

- [ ] **Step 5: 运行校验**

Run: `bash scripts/ci/selftest.sh`
Expected: 语法/shellcheck/YAML 解析全部 ok。

- [ ] **Step 6: Commit**

```bash
git add nginx/manage-panel.conf.tmpl nginx/manage-panel-container.conf docker/compose.panel.yaml scripts/ci/selftest.sh
git commit -m "feat(panel): 单机面板 nginx 模板与 compose 模板"
```

---

### Task 3: install-panel.sh 骨架 + systemd 安装（参数/密钥/nginx/status/uninstall）

**Files:**
- Create: `scripts/install-panel.sh`
- Create: `scripts/ci/panel-selftest.sh`
- Modify: `scripts/ci/selftest.sh`（末尾调用 panel-selftest.sh）
- Test: `scripts/ci/panel-selftest.sh`

**Interfaces:**
- Consumes: `nginx/manage-panel.conf.tmpl`、`systemd/manage-service.service`、`scripts/install-agent.sh`（Task 1）。
- Produces: 环境变量钩子（测试可覆盖）：`PANEL_SERVICE_ETC_DIR`、`PANEL_SERVICE_DATA_DIR`、`PANEL_SERVICE_LOG_DIR`、`PANEL_SERVICE_BIN_PATH`、`PANEL_CONSOLE_ROOT`、`PANEL_NGINX_CONF_DIR`、`PANEL_NGINX_SITE_CONF`、`PANEL_SYSTEMD_DIR`、`PANEL_AGENT_DIR`、`PANEL_DOCKER_DIR`、`PANEL_INSTALL_AGENT_SCRIPT`、`PANEL_DEFAULT_PROJECT_NAME`、`PANEL_WAIT_SECONDS`。

- [ ] **Step 1: 写 `scripts/ci/panel-selftest.sh`（本任务阶段的基础用例）**

```bash
#!/usr/bin/env bash
# install-panel.sh 自测（无 root / 无 docker / 无网络；stub 全部系统命令）。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（全文件禁用 SC2015）
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
FAILURES=0
ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

expect_fail() {
    local desc="$1" want="$2"; shift 2
    local out rc=0 stdout
    out="$("$@" 2>&1 1>/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then fail "${desc}（应失败但退出 0）"; return; fi
    case "$out" in
        *"$want"*) ok "$desc";;
        *) fail "${desc}（stderr 不含「${want}」）：$out";;
    esac
    stdout="$("$@" 2>/dev/null)" && rc=0 || rc=$?
    [ -z "$stdout" ] && ok "${desc}，stdout 干净" || fail "${desc}，错误泄漏到 stdout"
}

echo "== install-panel.sh 参数/错误路径 =="
expect_fail "未知参数被拒" "用法" bash scripts/install-panel.sh --bogus
expect_fail "非法 mode 被拒" "--mode 只能是" bash scripts/install-panel.sh --mode bogus
if [ "$(id -u)" != 0 ]; then
    expect_fail "非 root 拒绝" "root/sudo" bash scripts/install-panel.sh --mode systemd
else
    echo "skip: 当前为 root"
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "== panel 自测失败：$FAILURES 项 =="
    exit 1
fi
echo "== panel 自测通过 =="
```

- [ ] **Step 2: 运行确认失败**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: FAIL（`scripts/install-panel.sh` 不存在 / 退出非 0）。

- [ ] **Step 3: 写 `scripts/install-panel.sh` 第一版（含参数解析、产物解析、密钥/env、nginx 渲染、systemd 安装、status/uninstall；bootstrap/agent/docker 在后续任务补齐）**

```bash
#!/usr/bin/env bash
# 单机面板一键部署：manage-service + manage-frontend + 本机 manage-agent。
# systemd 模式：复用现有 unit / nginx / install-agent.sh；docker 模式：docker/compose.panel.yaml。
# 纪律：错误只走 stderr；bash 3.2 兼容。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

MODE=systemd
CONSOLE_PORT=80
SERVICE_PORT=18080
PACKAGE_DIR=""
ADMIN_PASSWORD_ARG=""
DATA_DIR=""
INSTALL_DEPS=1
ACTION=install
PURGE=0

# 路径（PANEL_* 仅用于自测覆盖，生产保持默认）
SERVICE_ETC_DIR="${PANEL_SERVICE_ETC_DIR:-/etc/manage-service}"
SERVICE_DATA_DIR="${PANEL_SERVICE_DATA_DIR:-/var/lib/manage-service}"
SERVICE_LOG_DIR="${PANEL_SERVICE_LOG_DIR:-/var/log/manage-service}"
SERVICE_BIN_PATH="${PANEL_SERVICE_BIN_PATH:-/usr/local/bin/manage-service}"
CONSOLE_ROOT="${PANEL_CONSOLE_ROOT:-/usr/share/manage-console}"
NGINX_CONF_DIR="${PANEL_NGINX_CONF_DIR:-/etc/nginx/conf.d}"
NGINX_SITE_CONF="${PANEL_NGINX_SITE_CONF:-$NGINX_CONF_DIR/manage-panel.conf}"
SYSTEMD_DIR="${PANEL_SYSTEMD_DIR:-/etc/systemd/system}"
AGENT_DIR="${PANEL_AGENT_DIR:-/opt/manage-agent}"
PANEL_DOCKER_DIR="${PANEL_DOCKER_DIR:-/opt/manage-panel}"
DEFAULT_PROJECT_NAME="${PANEL_DEFAULT_PROJECT_NAME:-默认项目}"
INSTALL_AGENT_SCRIPT="${PANEL_INSTALL_AGENT_SCRIPT:-$ROOT/scripts/install-agent.sh}"
WAIT_SECONDS="${PANEL_WAIT_SECONDS:-60}"

SERVICE_BIN=""
AGENT_BIN=""
FRONTEND_DIR=""
COMPOSE_PANEL_FILE="$ROOT/docker/compose.panel.yaml"

log()  { echo "[panel] $*"; }
warn() { echo "[panel] 警告: $*" >&2; }
die()  { echo "[panel] 错误: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
用法: install-panel.sh [选项]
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
EOF
}

need_value() { [ "$2" -ge 2 ] || { usage >&2; exit 2; }; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --mode) need_value "$1" $#; MODE="$2"; shift 2 ;;
        --port) need_value "$1" $#; CONSOLE_PORT="$2"; shift 2 ;;
        --service-port) need_value "$1" $#; SERVICE_PORT="$2"; shift 2 ;;
        --data-dir) need_value "$1" $#; DATA_DIR="$2"; shift 2 ;;
        --package-dir) need_value "$1" $#; PACKAGE_DIR="$2"; shift 2 ;;
        --admin-password) need_value "$1" $#; ADMIN_PASSWORD_ARG="$2"; shift 2 ;;
        --no-install-deps) INSTALL_DEPS=0; shift ;;
        --status) ACTION=status; shift ;;
        --uninstall) ACTION=uninstall; shift ;;
        --purge) PURGE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

case "$MODE" in
    systemd|docker) ;;
    *) die "--mode 只能是 systemd 或 docker" ;;
esac
case "$CONSOLE_PORT" in ''|*[!0-9]*) die "--port 必须是数字" ;; esac
case "$SERVICE_PORT" in ''|*[!0-9]*) die "--service-port 必须是数字" ;; esac
if [ -n "$ADMIN_PASSWORD_ARG" ]; then
    case "$ADMIN_PASSWORD_ARG" in
        *[!A-Za-z0-9._@%+-]*) die "--admin-password 只能包含字母数字和 ._@%+-" ;;
    esac
    [ "${#ADMIN_PASSWORD_ARG}" -ge 8 ] || die "--admin-password 至少 8 位"
fi

rand_hex() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$1"
    else
        od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
    fi
}

env_get() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | tail -n 1
}

write_file_mode() {
    local path="$1" mode="$2" tmp
    tmp="${path}.tmp.$$"
    mkdir -p "$(dirname "$path")"
    cat > "$tmp"
    chmod "$mode" "$tmp"
    mv "$tmp" "$path"
}

resolve_artifacts() {
    if [ -n "$PACKAGE_DIR" ]; then
        [ -d "$PACKAGE_DIR" ] || die "--package-dir 目录不存在: $PACKAGE_DIR"
        if [ -f "$PACKAGE_DIR/server" ]; then SERVICE_BIN="$PACKAGE_DIR/server"
        elif [ -f "$PACKAGE_DIR/manage-service" ]; then SERVICE_BIN="$PACKAGE_DIR/manage-service"; fi
        [ -f "$PACKAGE_DIR/manage-agent" ] && AGENT_BIN="$PACKAGE_DIR/manage-agent"
        [ -d "$PACKAGE_DIR/frontend" ] && FRONTEND_DIR="$PACKAGE_DIR/frontend"
        [ -f "$PACKAGE_DIR/compose.panel.yaml" ] && COMPOSE_PANEL_FILE="$PACKAGE_DIR/compose.panel.yaml"
    else
        for c in "$ROOT/service-dist/server" "$ROOT/../manage-service/bin/manage-service"; do
            if [ -f "$c" ]; then SERVICE_BIN="$c"; break; fi
        done
        for c in "$ROOT/agent-dist/manage-agent" "$ROOT/../manage-agent/bin/manage-agent"; do
            if [ -f "$c" ]; then AGENT_BIN="$c"; break; fi
        done
        for c in "$ROOT/frontend-context/dist" "$ROOT/../manage-frontend/dist"; do
            if [ -d "$c" ]; then FRONTEND_DIR="$c"; break; fi
        done
    fi
    if [ "$MODE" = systemd ]; then
        [ -n "$SERVICE_BIN" ] && [ -f "$SERVICE_BIN" ] || die "未找到 manage-service 二进制；请用 --package-dir 指定或先构建产物"
        [ -n "$AGENT_BIN" ] && [ -f "$AGENT_BIN" ] || die "未找到 manage-agent 二进制；请用 --package-dir 指定或先构建产物"
        [ -n "$FRONTEND_DIR" ] && [ -f "$FRONTEND_DIR/index.html" ] || die "未找到 frontend 构建产物（index.html）；请用 --package-dir 指定或先构建产物"
    else
        [ -f "$COMPOSE_PANEL_FILE" ] || die "未找到 compose.panel.yaml"
    fi
}

# 读取已有 env / .env，缺失的密钥补随机值。设置 AUTH_JWT_SECRET / ADMIN_PASSWORD / AGENT_REGISTER_TOKEN。
load_or_init_secrets() {
    local env_file="$1" old_pass
    AUTH_JWT_SECRET="$(env_get "$env_file" AUTH_JWT_SECRET)"
    old_pass="$(env_get "$env_file" ADMIN_INITIAL_PASSWORD)"
    AGENT_REGISTER_TOKEN="$(env_get "$env_file" AGENT_REGISTER_TOKEN)"
    [ -n "$AUTH_JWT_SECRET" ] || AUTH_JWT_SECRET="$(rand_hex 32)"
    if [ -n "$old_pass" ]; then
        ADMIN_PASSWORD="$old_pass"
    elif [ -n "$ADMIN_PASSWORD_ARG" ]; then
        ADMIN_PASSWORD="$ADMIN_PASSWORD_ARG"
    else
        ADMIN_PASSWORD="$(rand_hex 16)"
    fi
    [ -n "$AGENT_REGISTER_TOKEN" ] || AGENT_REGISTER_TOKEN="$(rand_hex 16)"
}

render_panel_nginx() { # listen_port service_addr console_root
    local tmpl="$ROOT/nginx/manage-panel.conf.tmpl"
    [ -f "$tmpl" ] || die "缺少 nginx 模板: $tmpl"
    sed -e "s|__LISTEN_PORT__|$1|g" \
        -e "s|__SERVICE_ADDR__|$2|g" \
        -e "s|__CONSOLE_ROOT__|$3|g" "$tmpl"
}

ensure_nginx() {
    if command -v nginx >/dev/null 2>&1; then return 0; fi
    if [ "$INSTALL_DEPS" != 1 ]; then
        die "未安装 nginx（已指定 --no-install-deps）；请先安装 nginx"
    fi
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq nginx >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q nginx >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q nginx >/dev/null
    else
        die "未安装 nginx 且无法自动安装（缺少 apt-get/dnf/yum）；请手动安装 nginx"
    fi
    command -v nginx >/dev/null 2>&1 || die "nginx 安装失败"
}

do_status() {
    if [ "$MODE" = docker ]; then
        local dir="${DATA_DIR:-$PANEL_DOCKER_DIR}"
        if [ -f "$dir/compose.panel.yaml" ] && command -v docker >/dev/null 2>&1; then
            docker compose --project-name manage-panel --env-file "$dir/.env" \
                -f "$dir/compose.panel.yaml" ps || true
        else
            echo "docker 面板未安装（$dir/compose.panel.yaml 不存在）"
        fi
    else
        local unit state
        for unit in manage-service manage-agent nginx; do
            state="$(systemctl is-active "$unit" 2>/dev/null || true)"
            printf '%s: %s\n' "$unit" "${state:-unknown}"
        done
        [ -f "$NGINX_SITE_CONF" ] && echo "nginx 配置: $NGINX_SITE_CONF" || echo "nginx 配置: 未安装"
    fi
}

do_uninstall() {
    if [ "$MODE" = docker ]; then
        local dir="${DATA_DIR:-$PANEL_DOCKER_DIR}"
        if [ -f "$dir/compose.panel.yaml" ] && command -v docker >/dev/null 2>&1; then
            if [ "$PURGE" = 1 ]; then
                docker compose --project-name manage-panel --env-file "$dir/.env" \
                    -f "$dir/compose.panel.yaml" down -v || true
            else
                docker compose --project-name manage-panel --env-file "$dir/.env" \
                    -f "$dir/compose.panel.yaml" down || true
            fi
        fi
        if [ "$PURGE" = 1 ]; then rm -rf "$dir"; fi
        log "docker 面板已卸载${PURGE:+（purge 已清理数据）}"
        return 0
    fi
    systemctl disable --now manage-agent manage-service 2>/dev/null || true
    rm -f "$SYSTEMD_DIR/manage-agent.service" "$SYSTEMD_DIR/manage-service.service"
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$NGINX_SITE_CONF"
    if command -v nginx >/dev/null 2>&1; then
        nginx -t >/dev/null 2>&1 && systemctl reload-or-restart nginx 2>/dev/null || true
    fi
    if [ "$PURGE" = 1 ]; then
        rm -rf "$SERVICE_ETC_DIR" "$SERVICE_DATA_DIR" "$SERVICE_LOG_DIR" "$CONSOLE_ROOT" "$AGENT_DIR"
        log "systemd 面板已卸载并清理数据"
    else
        log "systemd 面板已卸载（数据保留在 $SERVICE_DATA_DIR 与 $AGENT_DIR）"
    fi
}

install_systemd() {
    resolve_artifacts
    need_cmd systemctl
    ensure_nginx
    mkdir -p "$SERVICE_ETC_DIR" "$SERVICE_DATA_DIR" "$SERVICE_LOG_DIR" "$SYSTEMD_DIR" "$CONSOLE_ROOT" "$NGINX_CONF_DIR"
    if ! id manage-service >/dev/null 2>&1; then
        useradd -r -s /usr/sbin/nologin manage-service || die "创建 manage-service 用户失败"
    fi
    mkdir -p "$(dirname "$SERVICE_BIN_PATH")"
    install -m 0755 "$SERVICE_BIN" "$SERVICE_BIN_PATH" || die "安装 manage-service 二进制失败"
    chown -R manage-service: "$SERVICE_DATA_DIR" "$SERVICE_LOG_DIR" 2>/dev/null || true

    local env_file="$SERVICE_ETC_DIR/manage-service.env"
    local first_install=0
    [ -f "$env_file" ] || first_install=1
    load_or_init_secrets "$env_file"
    {
        printf 'SERVER_MODE=release\n'
        printf 'SERVER_HOST=127.0.0.1\n'
        printf 'SERVER_PORT=%s\n' "$SERVICE_PORT"
        printf 'DB_DRIVER=sqlite\n'
        printf 'DB_NAME=%s/app.db\n' "$SERVICE_DATA_DIR"
        printf 'ARTIFACT_ROOT=%s/artifacts\n' "$SERVICE_DATA_DIR"
        printf 'REPOSITORY_PUBLISH_ROOT=%s/publish\n' "$SERVICE_DATA_DIR"
        printf 'AI_ATTACHMENT_DIR=%s/ai-attachments\n' "$SERVICE_DATA_DIR"
        printf 'AUTH_COOKIE_ENABLED=true\n'
        printf 'AUTH_COOKIE_SECURE=auto\n'
        printf 'AUTH_COOKIE_SAMESITE=lax\n'
        printf 'AUTH_JWT_SECRET=%s\n' "$AUTH_JWT_SECRET"
        printf 'ADMIN_INITIAL_PASSWORD=%s\n' "$ADMIN_PASSWORD"
        printf 'AGENT_REGISTER_TOKEN=%s\n' "$AGENT_REGISTER_TOKEN"
    } | write_file_mode "$env_file" 0600

    install -m 0644 "$ROOT/systemd/manage-service.service" "$SYSTEMD_DIR/manage-service.service" \
        || die "安装 manage-service systemd unit 失败"
    systemctl daemon-reload
    systemctl enable --now manage-service

    install -d "$CONSOLE_ROOT"
    cp -R "$FRONTEND_DIR"/. "$CONSOLE_ROOT"/
    render_panel_nginx "$CONSOLE_PORT" "http://127.0.0.1:${SERVICE_PORT}" "$CONSOLE_ROOT" \
        | write_file_mode "$NGINX_SITE_CONF" 0644
    nginx -t >/dev/null || die "nginx 配置校验失败（$NGINX_SITE_CONF）"
    systemctl enable nginx
    systemctl reload-or-restart nginx

    log "manage-service 与前端已安装（控制台端口 ${CONSOLE_PORT}）"
    log "首次安装=${first_install}；下一步：启动本机 agent（Task 4 接入）"
}

if [ "$ACTION" = status ]; then do_status; exit 0; fi
[ "$(id -u)" = 0 ] || die "请用 root/sudo 执行"
if [ "$ACTION" = uninstall ]; then do_uninstall; exit 0; fi

case "$MODE" in
    systemd) install_systemd ;;
    docker) die "docker 模式待实现" ;;
esac
```

- [ ] **Step 4: 扩展 panel-selftest.sh 覆盖 systemd 基础安装（stub 系统命令）**

在 `panel-selftest.sh` 的错误路径之后、失败汇总之前加入：

```bash
echo "== systemd 基础安装（stub systemd/nginx/useradd + 临时路径）=="
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SHIM="$WORK/shim"
mkdir -p "$SHIM" "$WORK/pkg/frontend"
cat > "$SHIM/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ]; then echo 0; else exit 1; fi
EOF
cat > "$SHIM/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> "$WORK/systemctl.log"
exit 0
EOF
cat > "$SHIM/nginx" <<EOF
#!/usr/bin/env bash
echo "nginx \$*" >> "$WORK/nginx.log"
exit 0
EOF
cat > "$SHIM/useradd" <<EOF
#!/usr/bin/env bash
echo "useradd \$*" >> "$WORK/useradd.log"
exit 0
EOF
chmod +x "$SHIM"/*
printf '#!/bin/sh\necho service-fake\n' > "$WORK/pkg/server"
printf '#!/bin/sh\necho agent-fake\n' > "$WORK/pkg/manage-agent"
printf '<html>panel</html>\n' > "$WORK/pkg/frontend/index.html"
cat > "$WORK/fake-install-agent.sh" <<EOF
#!/usr/bin/env bash
echo "agent-script EXECUTE_COMMANDS=\${EXECUTE_COMMANDS:-} CONTROL_PLANE_URL=\${CONTROL_PLANE_URL:-} REGISTER_TOKEN=\${REGISTER_TOKEN:-} ARG=\${1:-}" >> "$WORK/install-agent.log"
exit 0
EOF
chmod +x "$WORK/fake-install-agent.sh"

BASE_ENV=(
  "PATH=$SHIM:$PATH"
  "PANEL_SERVICE_ETC_DIR=$WORK/etc/manage-service"
  "PANEL_SERVICE_DATA_DIR=$WORK/var/lib/manage-service"
  "PANEL_SERVICE_LOG_DIR=$WORK/var/log/manage-service"
  "PANEL_SERVICE_BIN_PATH=$WORK/usr/local/bin/manage-service"
  "PANEL_CONSOLE_ROOT=$WORK/usr/share/manage-console"
  "PANEL_NGINX_CONF_DIR=$WORK/etc/nginx/conf.d"
  "PANEL_NGINX_SITE_CONF=$WORK/etc/nginx/conf.d/manage-panel.conf"
  "PANEL_SYSTEMD_DIR=$WORK/etc/systemd/system"
  "PANEL_AGENT_DIR=$WORK/opt/manage-agent"
  "PANEL_DOCKER_DIR=$WORK/opt/manage-panel"
  "PANEL_INSTALL_AGENT_SCRIPT=$WORK/fake-install-agent.sh"
  "PANEL_WAIT_SECONDS=1"
)
if env "${BASE_ENV[@]}" bash scripts/install-panel.sh --mode systemd \
    --port 8080 --service-port 18081 --package-dir "$WORK/pkg" \
    --admin-password Passw0rdTest123 >"$WORK/install.out" 2>"$WORK/install.err"; then
    ok "systemd 安装退出 0"
else
    fail "systemd 安装失败：$(cat "$WORK/install.err")"
fi
ENV_FILE="$WORK/etc/manage-service/manage-service.env"
grep -q '^SERVER_PORT=18081$' "$ENV_FILE" && ok "env SERVER_PORT" || fail "env SERVER_PORT"
grep -q '^AUTH_COOKIE_ENABLED=true$' "$ENV_FILE" && ok "env AUTH_COOKIE_ENABLED" || fail "env AUTH_COOKIE_ENABLED"
grep -q '^ADMIN_INITIAL_PASSWORD=Passw0rdTest123$' "$ENV_FILE" && ok "env admin 密码" || fail "env admin 密码"
[ -x "$WORK/usr/local/bin/manage-service" ] && ok "service 二进制已安装" || fail "service 二进制缺失"
[ -f "$WORK/usr/share/manage-console/index.html" ] && ok "前端已复制" || fail "前端缺失"
[ -f "$WORK/etc/systemd/system/manage-service.service" ] && ok "systemd unit 已写入" || fail "systemd unit 缺失"
grep -q 'listen 8080 default_server;' "$WORK/etc/nginx/conf.d/manage-panel.conf" && ok "nginx listen 端口" || fail "nginx listen 端口"
grep -q 'proxy_pass http://127.0.0.1:18081;' "$WORK/etc/nginx/conf.d/manage-panel.conf" && ok "nginx 上游改写" || fail "nginx 上游"
grep -q 'root /.*manage-console;' "$WORK/etc/nginx/conf.d/manage-panel.conf" && ok "nginx root 渲染" || fail "nginx root"
grep -q 'enable --now manage-service' "$WORK/systemctl.log" && ok "systemctl 启动 service" || fail "systemctl 启动 service"
grep -q 'reload-or-restart nginx' "$WORK/systemctl.log" && ok "nginx 已 reload" || fail "nginx reload"

JWT_BEFORE="$(sed -n 's/^AUTH_JWT_SECRET=//p' "$ENV_FILE")"
PASS_BEFORE="$(sed -n 's/^ADMIN_INITIAL_PASSWORD=//p' "$ENV_FILE")"
env "${BASE_ENV[@]}" bash scripts/install-panel.sh --mode systemd \
    --port 8080 --service-port 18081 --package-dir "$WORK/pkg" \
    --admin-password OtherPass12345 >"$WORK/install2.out" 2>"$WORK/install2.err" \
    && ok "systemd 重跑退出 0" || fail "systemd 重跑失败：$(cat "$WORK/install2.err")"
[ "$(sed -n 's/^AUTH_JWT_SECRET=//p' "$ENV_FILE")" = "$JWT_BEFORE" ] && ok "重跑复用 JWT 密钥" || fail "重跑 JWT 密钥变化"
[ "$(sed -n 's/^ADMIN_INITIAL_PASSWORD=//p' "$ENV_FILE")" = "$PASS_BEFORE" ] && ok "重跑不覆盖 admin 密码" || fail "重跑覆盖 admin 密码"
```

- [ ] **Step 5: 运行 panel 自测**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: 全部 ok（错误路径 + systemd 基础安装 + 幂等复用）。

- [ ] **Step 6: 在 selftest.sh 末尾接入 panel 自测**

在 `scripts/ci/selftest.sh` 的 `if [ "$FAILURES" -gt 0 ]; then` 之前插入：

```bash
echo "== panel 自测（scripts/ci/panel-selftest.sh）=="
if bash scripts/ci/panel-selftest.sh; then ok "panel 自测"; else fail "panel 自测"; fi
```

- [ ] **Step 7: 运行完整 selftest**

Run: `bash scripts/ci/selftest.sh`
Expected: 全部 ok（shellcheck 若本机有则执行）。

- [ ] **Step 8: Commit**

```bash
git add scripts/install-panel.sh scripts/ci/panel-selftest.sh scripts/ci/selftest.sh
git commit -m "feat(panel): install-panel 骨架与 systemd 基础安装"
```

---

### Task 4: bootstrap 与本机 agent 接入（systemd）

**Files:**
- Modify: `scripts/install-panel.sh`
- Test: `scripts/ci/panel-selftest.sh`

**Interfaces:**
- Consumes: Task 3 的 `install_systemd`、`load_or_init_secrets`、`write_file_mode`。
- Produces: 函数 `wait_health`、`json_get`、`api_call`、`bootstrap_console`、`wait_and_assign_agent`、`install_local_agent_systemd`；全局变量 `TOKEN` / `PROJECT_ID` / `ONE_TIME_TOKEN` / `BOOTSTRAP_SKIPPED`。

- [ ] **Step 1: 在 panel-selftest.sh 的 systemd 基础用例前扩展 fake curl 桩与断言**

在 `panel-selftest.sh` 的 `cat > "$SHIM/useradd"` 之后追加 fake `hostname` 与 fake `curl` 桩：

```bash
cat > "$SHIM/hostname" <<'EOF'
#!/usr/bin/env bash
echo "panel-test-host"
EOF
export FAKE_API_STATE="$WORK/fake-api"
mkdir -p "$FAKE_API_STATE"
cat > "$SHIM/curl" <<'EOF'
#!/usr/bin/env bash
# fake curl：只识别 install-panel.sh 用到的 manage-service API 与 /health。
method="GET"; url=""; data=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -H) shift 2 ;;
    -d) data="$2"; shift 2 ;;
    -fsS|-s|-f|-S) shift ;;
    http://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
echo "$method $url" >> "$FAKE_API_STATE/requests.log"
case "$url" in
  */health)
    echo '{"code":0,"message":"success","data":{}}' ;;
  */api/v1/auth/login)
    echo '{"code":0,"message":"success","data":{"token":"jwt-test-token"}}' ;;
  */api/v1/projects*)
    if [ "$method" = "POST" ]; then
      touch "$FAKE_API_STATE/project-created"
      echo '{"code":0,"message":"success","data":{"project":{"id":1,"name":"默认项目"}}}'
    elif [ -f "$FAKE_API_STATE/project-created" ]; then
      echo '{"code":0,"message":"success","data":{"list":[{"id":1,"name":"默认项目"}],"total":1}}'
    else
      echo '{"code":0,"message":"success","data":{"list":[],"total":0}}'
    fi ;;
  */api/v1/agent-register-tokens)
    echo '{"code":0,"message":"success","data":{"token":{"id":1},"token_value":"mrt_test_token"}}' ;;
  */api/v1/agents/1/assignment)
    touch "$FAKE_API_STATE/assigned"
    echo '{"code":0,"message":"success","data":{}}' ;;
  */api/v1/agents*)
    if [ -f "$FAKE_API_STATE/assigned" ]; then p=1; else p=0; fi
    echo "{\"code\":0,\"message\":\"success\",\"data\":{\"list\":[{\"id\":1,\"hostname\":\"panel-test-host\",\"ip\":\"10.0.0.5\",\"project_id\":$p}],\"total\":1}}" ;;
  *)
    echo '{"code":0,"message":"success","data":{}}' ;;
esac
EOF
chmod +x "$SHIM/hostname" "$SHIM/curl"
```

并在 systemd 安装断言之后追加：

```bash
grep -q "agent-script EXECUTE_COMMANDS=true CONTROL_PLANE_URL=http://127.0.0.1:18081 REGISTER_TOKEN=mrt_test_token" "$WORK/install-agent.log" \
    && ok "本机 agent 安装参数（EXECUTE_COMMANDS/URL/一次性令牌）" || fail "agent 安装参数错误：$(cat "$WORK/install-agent.log" 2>/dev/null)"
grep -q 'PATCH http://127.0.0.1:18081/api/v1/agents/1/assignment' "$FAKE_API_STATE/requests.log" \
    && ok "已调用 agent assignment 绑定项目" || fail "未调用 assignment"
grep -q 'POST http://127.0.0.1:18081/api/v1/agent-register-tokens' "$FAKE_API_STATE/requests.log" \
    && ok "已签发一次性注册令牌" || fail "未签发一次性注册令牌"
grep -q '初始密码: Passw0rdTest123' "$WORK/install.out" && ok "首次安装打印初始密码" || fail "首次安装未打印初始密码"
```

- [ ] **Step 2: 运行 panel-selftest 确认失败**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: FAIL（bootstrap/agent 未实现，fetch health 等缺失）。

- [ ] **Step 3: 在 install-panel.sh 的 `ensure_nginx` 之后插入 bootstrap 与 agent 函数**

```bash
wait_health() {
    local i=0 max="$WAIT_SECONDS" hint="${1:-}"
    [ "$max" -ge 1 ] 2>/dev/null || max=1
    while [ "$i" -lt "$max" ]; do
        if curl -fsS "http://127.0.0.1:${SERVICE_PORT}/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        i=$((i+1))
    done
    die "等待 manage-service 健康检查超时（http://127.0.0.1:${SERVICE_PORT}/health）${hint:+；排障: $hint}"
}

json_get() {
    python3 -c '
import sys, json
try:
    obj = json.load(sys.stdin)
except Exception:
    sys.exit(2)
for key in sys.argv[1].split("."):
    if key == "":
        continue
    if isinstance(obj, list):
        try:
            obj = obj[int(key)]
        except Exception:
            sys.exit(2)
    elif isinstance(obj, dict):
        obj = obj.get(key)
    else:
        sys.exit(2)
    if obj is None:
        sys.exit(2)
if isinstance(obj, bool):
    print("true" if obj else "false")
elif isinstance(obj, (dict, list)):
    print(json.dumps(obj, ensure_ascii=False))
else:
    print(obj)
' "$1"
}

api_call() { # method path [json_body]
    local method="$1" path="$2" body="${3:-}" out
    if [ -n "$body" ]; then
        out="$(curl -fsS -X "$method" "http://127.0.0.1:${SERVICE_PORT}${path}" \
            -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d "$body" 2>/dev/null)" || return 1
    else
        out="$(curl -fsS -X "$method" "http://127.0.0.1:${SERVICE_PORT}${path}" \
            -H "Authorization: Bearer ${TOKEN}" 2>/dev/null)" || return 1
    fi
    printf '%s' "$out"
}

project_by_name() { # name, stdin JSON list response -> id or empty
    python3 -c '
import sys, json
name = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
lst = (d.get("data") or {}).get("list") or []
m = [p for p in lst if p.get("name") == name]
print(m[0].get("id", "") if m else "")
' "$1"
}

agent_by_hostname() { # hostname, field, stdin JSON list response -> value or empty
    python3 -c '
import sys, json
host, field = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
lst = (d.get("data") or {}).get("list") or []
m = [a for a in lst if (a.get("hostname") or "") == host]
print(m[0].get(field, "") if m else "")
' "$1" "$2"
}

bootstrap_console() {
    need_cmd curl
    need_cmd python3
    wait_health
    local login_body login_resp
    login_body="$(python3 -c 'import json,sys; print(json.dumps({"username":"admin","password":sys.argv[1]}))' "$ADMIN_PASSWORD")"
    if ! login_resp="$(curl -fsS -X POST "http://127.0.0.1:${SERVICE_PORT}/api/v1/auth/login" \
        -H 'Content-Type: application/json' -d "$login_body" 2>/dev/null)"; then
        warn "admin 登录失败（可能是已改密的环境重跑）；跳过默认项目与本机 agent 绑定"
        BOOTSTRAP_SKIPPED=1
        return 0
    fi
    TOKEN="$(printf '%s' "$login_resp" | json_get data.token)" || die "登录响应解析失败"
    local projects_resp create_body create_resp token_resp
    projects_resp="$(api_call GET '/api/v1/projects?page=1&page_size=100')" || die "查询项目失败"
    PROJECT_ID="$(printf '%s' "$projects_resp" | project_by_name "$DEFAULT_PROJECT_NAME")"
    if [ -z "$PROJECT_ID" ]; then
        create_body="$(python3 -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"description":"单机面板默认项目"}))' "$DEFAULT_PROJECT_NAME")"
        create_resp="$(api_call POST '/api/v1/projects' "$create_body")" || die "创建默认项目失败"
        PROJECT_ID="$(printf '%s' "$create_resp" | json_get data.project.id)" || die "创建默认项目响应解析失败"
    fi
    token_resp="$(api_call POST '/api/v1/agent-register-tokens' \
        '{"description":"单机面板本机 agent","ttl_hours":24}')" || die "签发一次性注册令牌失败"
    ONE_TIME_TOKEN="$(printf '%s' "$token_resp" | json_get data.token_value)" || die "注册令牌响应解析失败"
    log "默认项目就绪（id=${PROJECT_ID}），已签发本机 agent 一次性注册令牌"
}

wait_and_assign_agent() {
    if [ "${BOOTSTRAP_SKIPPED:-0}" = 1 ]; then return 0; fi
    local host i=0 max="$WAIT_SECONDS" resp agent_id agent_project hint="${LOG_HINT:-}"
    host="$(hostname 2>/dev/null || uname -n)"
    [ "$max" -ge 1 ] 2>/dev/null || max=1
    while [ "$i" -lt "$max" ]; do
        resp="$(api_call GET '/api/v1/agents?page=1&page_size=100')" || { sleep 1; i=$((i+1)); continue; }
        agent_id="$(printf '%s' "$resp" | agent_by_hostname "$host" id)"
        if [ -n "$agent_id" ]; then
            agent_project="$(printf '%s' "$resp" | agent_by_hostname "$host" project_id)"
            if [ "$agent_project" = "$PROJECT_ID" ]; then
                log "本机 agent 已绑定默认项目（id=${agent_id}）"
                return 0
            fi
            api_call PATCH "/api/v1/agents/${agent_id}/assignment" \
                "{\"project_id\":${PROJECT_ID},\"cluster_id\":0}" >/dev/null || die "绑定本机 agent 到默认项目失败"
            log "本机 agent（id=${agent_id}）已绑定默认项目"
            return 0
        fi
        sleep 1
        i=$((i+1))
    done
    die "等待本机 agent 注册超时（hostname=${host}）${hint:+；排障: $hint}"
}

install_local_agent_systemd() {
    if [ "${BOOTSTRAP_SKIPPED:-0}" = 1 ]; then
        warn "跳过本机 agent 安装（bootstrap 未完成）"
        return 0
    fi
    EXECUTE_COMMANDS=true \
    CONTROL_PLANE_URL="http://127.0.0.1:${SERVICE_PORT}" \
    REGISTER_TOKEN="$ONE_TIME_TOKEN" \
    bash "$INSTALL_AGENT_SCRIPT" "$AGENT_BIN" >/dev/null || die "本机 manage-agent 安装失败"
    log "本机 manage-agent 已安装并启动"
}
```

- [ ] **Step 4: 在 `install_systemd` 中接入 bootstrap/agent/summary**

把 `install_systemd` 末尾的：

```bash
    log "manage-service 与前端已安装（控制台端口 ${CONSOLE_PORT}）"
    log "首次安装=${first_install}；下一步：启动本机 agent（Task 4 接入）"
```

替换为：

```bash
    log "manage-service 与前端已安装（控制台端口 ${CONSOLE_PORT}）"
    bootstrap_console
    install_local_agent_systemd
    LOG_HINT="journalctl -u manage-agent -n 100"
    wait_and_assign_agent
    print_summary "$first_install" "journalctl -u manage-service -n 100"
```

并在 `install_systemd` 之前新增 `print_summary`：

```bash
print_summary() { # first_install log_hint
    local first="$1" hint="$2"
    log "=============================================="
    log "单机面板已就绪: http://<本机IP>:${CONSOLE_PORT}/"
    if [ "$first" = 1 ]; then
        log "  初始账号: admin"
        log "  初始密码: ${ADMIN_PASSWORD}（请登录后立即修改）"
    else
        log "  沿用已有配置（密钥与 admin 密码保存在环境文件，未重置）"
    fi
    log "  service 端口: 127.0.0.1:${SERVICE_PORT}（仅回环）"
    log "  排障: $hint"
    log "=============================================="
}
```

- [ ] **Step 5: 运行 panel 自测确认通过**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: 全部 ok，包括本机 agent 参数、注册令牌、assignment、首次打印密码。

- [ ] **Step 6: 运行完整 selftest**

Run: `bash scripts/ci/selftest.sh`
Expected: 全部 ok。

- [ ] **Step 7: Commit**

```bash
git add scripts/install-panel.sh scripts/ci/panel-selftest.sh
git commit -m "feat(panel): 单机面板 bootstrap 与本机 agent 自动接入（systemd）"
```

---

### Task 5: docker 模式

**Files:**
- Modify: `scripts/install-panel.sh`
- Test: `scripts/ci/panel-selftest.sh`

**Interfaces:**
- Consumes: Task 2 的 `docker/compose.panel.yaml`、`nginx/manage-panel-container.conf`、`nginx/manage-panel.conf.tmpl`；Task 4 的 `bootstrap_console` / `wait_and_assign_agent` / `print_summary`。
- Produces: `install_docker`；docker 模式数据目录默认 `/opt/manage-panel`，文件 `.env` / `compose.panel.yaml` / `manage-panel-container.conf` / `manage-panel-server.conf` / `agent-config.yaml`。

- [ ] **Step 1: 在 panel-selftest.sh 追加 docker fake 桩**

在 `panel-selftest.sh` 的 fake curl chmod 之后追加 fake docker：

```bash
cat > "$SHIM/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$WORK/docker.log"
case "\$1 \${2:-}" in
  "compose version") exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM/docker"
```

并在文件末尾（失败汇总之前）追加 docker 模式用例：

```bash
echo "== docker 模式安装（stub docker + fake API）=="
rm -rf "$FAKE_API_STATE"
mkdir -p "$FAKE_API_STATE"
DOCKER_DIR="$WORK/opt/manage-panel"
if env "${BASE_ENV[@]}" bash scripts/install-panel.sh --mode docker \
    --port 8080 --service-port 18081 --data-dir "$DOCKER_DIR" \
    --admin-password Passw0rdTest123 >"$WORK/docker.out" 2>"$WORK/docker.err"; then
    ok "docker 安装退出 0"
else
    fail "docker 安装失败：$(cat "$WORK/docker.err")"
fi
[ -f "$DOCKER_DIR/.env" ] && ok "docker .env 已生成" || fail "docker .env 缺失"
PERM="$(stat -c %a "$DOCKER_DIR/.env" 2>/dev/null || stat -f %Lp "$DOCKER_DIR/.env")"
[ "$PERM" = "600" ] && ok "docker .env 权限 600" || fail "docker .env 权限不是 600（$PERM）"
grep -q '^CONSOLE_PORT=8080$' "$DOCKER_DIR/.env" && ok ".env CONSOLE_PORT" || fail ".env CONSOLE_PORT"
grep -q '^SERVICE_PORT=18081$' "$DOCKER_DIR/.env" && ok ".env SERVICE_PORT" || fail ".env SERVICE_PORT"
grep -q '^PANEL_HOSTNAME=panel-test-host$' "$DOCKER_DIR/.env" && ok ".env PANEL_HOSTNAME" || fail ".env PANEL_HOSTNAME"
[ -f "$DOCKER_DIR/compose.panel.yaml" ] && ok "compose.panel.yaml 已复制" || fail "compose.panel.yaml 缺失"
[ -f "$DOCKER_DIR/manage-panel-container.conf" ] && ok "容器 nginx 配置已复制" || fail "容器 nginx 配置缺失"
grep -q 'proxy_pass http://manage-service:18080;' "$DOCKER_DIR/manage-panel-server.conf" \
    && ok "docker nginx 上游" || fail "docker nginx 上游"
grep -q 'register_token: "mrt_test_token"' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config 一次性令牌" || fail "agent-config 令牌"
grep -q 'execute_commands: true' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config execute_commands" || fail "agent-config execute_commands"
grep -q 'up -d manage-service manage-frontend' "$WORK/docker.log" \
    && ok "docker compose 先起 service/frontend" || fail "docker compose 起 service/frontend"
grep -q 'up -d manage-agent' "$WORK/docker.log" \
    && ok "docker compose 后起 agent" || fail "docker compose 起 agent"
grep -q 'PATCH http://127.0.0.1:18081/api/v1/agents/1/assignment' "$FAKE_API_STATE/requests.log" \
    && ok "docker 模式已绑定默认项目" || fail "docker 模式未绑定默认项目"
```

注意：docker 用例复用同一 `$FAKE_API_STATE`，若 systemd 用例已 touch `assigned`，仍可断言 PATCH 是否再次出现？为避免依赖顺序，docker 用例开始前执行 `rm -rf "$FAKE_API_STATE"; mkdir -p "$FAKE_API_STATE"`（保留原桩）。

- [ ] **Step 2: 运行 panel-selftest 确认失败**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: FAIL `docker 模式待实现`。

- [ ] **Step 3: 在 install-panel.sh 中实现 docker 模式**

在 `install_systemd` 之后加入：

```bash
write_docker_agent_config() { # path token
    local path="$1" token="$2"
    {
        printf 'gateway_addrs: []\n'
        printf 'heartbeat_interval_sec: 60\n'
        printf 'data_dir: /opt/manage-agent/data\n'
        printf 'plugins_conf_dir: /opt/manage-agent/plugin-conf\n'
        printf 'log:\n  level: info\n  output: stdout\n'
        printf 'control_plane:\n'
        printf '  enabled: true\n'
        printf '  base_url: "http://manage-service:18080"\n'
        printf '  register_token: "%s"\n' "$token"
        printf '  ca_file: ""\n'
        printf '  insecure_skip_verify: false\n'
        printf '  heartbeat_interval_sec: 60\n'
        printf '  apply_repositories: true\n'
        printf '  repo_apply_root: ""\n'
        printf '  state_file: "/opt/manage-agent/data/http-agent-state.json"\n'
        printf '  execute_commands: true\n'
        printf '  command_host_root: ""\n'
        printf '  enable_ops: false\n'
        printf '  allow_plugin_management: false\n'
        printf '  allow_upgrade: false\n'
        printf '  allow_restart: false\n'
        printf '  allow_package_install: false\n'
        printf '  enable_metrics: true\n'
        printf '  metrics_interval_sec: 60\n'
        printf '  enable_inventory: false\n'
    } | write_file_mode "$path" 0600
}

install_docker() {
    need_cmd docker
    docker compose version >/dev/null 2>&1 || die "需要 Docker Compose v2（docker compose）"
    need_cmd curl
    need_cmd python3
    resolve_artifacts
    [ -f "$COMPOSE_PANEL_FILE" ] || die "未找到 compose.panel.yaml"
    [ -n "$DATA_DIR" ] || DATA_DIR="$PANEL_DOCKER_DIR"
    mkdir -p "$DATA_DIR"

    local env_file="$DATA_DIR/.env" first_install=0 host tag
    [ -f "$env_file" ] || first_install=1
    load_or_init_secrets "$env_file"
    host="$(hostname 2>/dev/null || uname -n)"
    tag="${TAG:-latest}"
    {
        printf 'TAG=%s\n' "$tag"
        printf 'SERVICE_PORT=%s\n' "$SERVICE_PORT"
        printf 'CONSOLE_PORT=%s\n' "$CONSOLE_PORT"
        printf 'PANEL_HOSTNAME=%s\n' "$host"
        printf 'AUTH_JWT_SECRET=%s\n' "$AUTH_JWT_SECRET"
        printf 'ADMIN_INITIAL_PASSWORD=%s\n' "$ADMIN_PASSWORD"
        printf 'AGENT_REGISTER_TOKEN=%s\n' "$AGENT_REGISTER_TOKEN"
    } | write_file_mode "$env_file" 0600

    cp "$COMPOSE_PANEL_FILE" "$DATA_DIR/compose.panel.yaml"
    cp "$ROOT/nginx/manage-panel-container.conf" "$DATA_DIR/manage-panel-container.conf"
    render_panel_nginx 80 "http://manage-service:18080" "/usr/share/nginx/html" \
        | write_file_mode "$DATA_DIR/manage-panel-server.conf" 0644

    compose() { docker compose --project-name manage-panel --env-file "$env_file" \
        -f "$DATA_DIR/compose.panel.yaml" "$@"; }
    compose up -d manage-service manage-frontend || die "docker compose 启动 manage-service/manage-frontend 失败"
    log "manage-service 与前端容器已启动（控制台端口 ${CONSOLE_PORT}）"

    bootstrap_console
    if [ "${BOOTSTRAP_SKIPPED:-0}" = 1 ]; then
        if [ -f "$DATA_DIR/agent-config.yaml" ]; then
            compose up -d manage-agent || die "docker compose 启动 manage-agent 失败"
        else
            warn "跳过本机 agent（bootstrap 未完成且无已有 agent-config.yaml）"
        fi
    else
        write_docker_agent_config "$DATA_DIR/agent-config.yaml" "$ONE_TIME_TOKEN"
        compose up -d manage-agent || die "docker compose 启动 manage-agent 失败"
        log "本机 manage-agent 容器已启动"
    fi
    LOG_HINT="docker compose --project-name manage-panel --env-file $env_file -f $DATA_DIR/compose.panel.yaml logs manage-agent"
    wait_and_assign_agent
    print_summary "$first_install" "docker compose --project-name manage-panel --env-file $env_file -f $DATA_DIR/compose.panel.yaml logs manage-service"
}
```

并把文件末尾的分支改为：

```bash
case "$MODE" in
    systemd) install_systemd ;;
    docker) install_docker ;;
esac
```

- [ ] **Step 4: 运行 panel 自测确认通过**

Run: `bash scripts/ci/panel-selftest.sh`
Expected: 全部 ok（systemd + docker 两套用例）。

- [ ] **Step 5: 校验 compose 文件渲染（有 docker 时）**

Run: `docker compose -f docker/compose.panel.yaml config >/dev/null` 配合临时 `.env` 或
`python3 -c 'import yaml; yaml.safe_load(open("docker/compose.panel.yaml"))'`
Expected: 解析成功（CI 无 docker 时至少 python yaml 通过）。

- [ ] **Step 6: 运行完整 selftest**

Run: `bash scripts/ci/selftest.sh`
Expected: 全部 ok。

- [ ] **Step 7: Commit**

```bash
git add scripts/install-panel.sh scripts/ci/panel-selftest.sh
git commit -m "feat(panel): install-panel docker 模式（compose 单机面板 + 本机 agent）"
```

---

### Task 6: 文档与收尾

**Files:**
- Create: `docs/deploy-panel.md`
- Modify: `README.md`（文档索引）
- Modify: `docs/quickstart.md`（开头补充单机面板入口）
- Test: `bash scripts/ci/selftest.sh`

**Interfaces:**
- Produces: 用户文档 `docs/deploy-panel.md`。

- [ ] **Step 1: 写 `docs/deploy-panel.md`**

内容必须包含：
- 单机面板两种模式（systemd 默认 / docker）的适用场景与前置要求；
- 参数表（与 `scripts/install-panel.sh` 的 `usage()` 一致：`--mode/--port/--service-port/--data-dir/--package-dir/--admin-password/--no-install-deps/--status/--uninstall/--purge`）；
- `--package-dir` 布局（`server` / `manage-agent` / `frontend/` / `compose.panel.yaml`）与缺省自动探测路径；
- systemd 模式安装路径与文件（service `/usr/local/bin/manage-service`、env `/etc/manage-service/manage-service.env`、数据 `/var/lib/manage-service`、前端 `/usr/share/manage-console`、nginx `/etc/nginx/conf.d/manage-panel.conf`、agent `/opt/manage-agent`）；
- docker 模式数据目录 `/opt/manage-panel`（`.env` / `compose.panel.yaml` / `manage-panel-container.conf` / `manage-panel-server.conf` / `agent-config.yaml`）与 compose 项目名 `manage-panel`；
- 自动初始化流程：随机密钥 → admin 登录 → 默认项目 → 一次性注册令牌 → 本机 agent 自动注册并绑定；本机 agent 默认 `execute_commands: true`；重跑幂等、保留数据与密钥；已改密重跑会跳过 bootstrap；
- 安全边界：service 仅回环、控制台端口对外、env 0600、一次性令牌不落 stdout；docker 模式 agent 采集口径与 observability 档一致（磁盘等指标可能为容器命名空间口径）；
- 升级（重跑脚本覆盖二进制/镜像）、卸载（`--uninstall` / `--purge`）、排障（`--status`、日志命令）；
- 常见问题（nginx 缺失、端口占用、agent 未注册、release 校验失败）。

- [ ] **Step 2: 更新 README 文档索引**

在 `README.md` 文档索引表增加一行：

```markdown
| [docs/deploy-panel.md](docs/deploy-panel.md) | 单机面板一键部署（systemd / Docker，自动接入本机 agent） |
```

- [ ] **Step 3: 更新 quickstart 提及单机面板**

在 `docs/quickstart.md` 开头的目标段落之后加入一段：

```markdown
> **单机面板一键部署**：准备二进制/前端产物后，在单台 Linux 主机执行
> `sudo bash scripts/install-panel.sh --mode systemd`（或 `--mode docker`），
> 自动完成面板安装、默认项目创建与本机 agent 接入；详见 [单机面板部署](deploy-panel.md)。
```

- [ ] **Step 4: 最终验证**

Run: `bash scripts/ci/selftest.sh`
Expected: 全部 ok（含 `bash -n`、shellcheck、YAML 解析、panel-selftest）。

- [ ] **Step 5: Commit**

```bash
git add docs/deploy-panel.md README.md docs/quickstart.md
git commit -m "docs(panel): 单机面板部署文档与入口"
```

---

## 自检记录

- Spec 覆盖：§3.1 文件清单（Task 1-6）✓；§3.2 参数（Task 3 usage + 校验）✓；§3.3 systemd（Task 3 + 4）✓；
  §3.4 docker（Task 2 + 5）✓；§3.5 bootstrap（Task 4）✓；§3.6 幂等/错误（Task 3/4/5 测试）✓；
  §4 安全（env 0600、loopback、一次性令牌）✓；§5 测试与文档（Task 2/3/4/5/6）✓。
- 类型/名称一致：`PANEL_*` 环境变量、函数名、占位符在 Task 2/3/4/5 中一致。
- 已知实现边界：docker 模式 agent 采集口径与现有 observability 档一致，已在 spec 与文档中如实标注。
