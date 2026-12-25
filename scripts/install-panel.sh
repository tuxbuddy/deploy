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
        if [ -z "$SERVICE_BIN" ] || [ ! -f "$SERVICE_BIN" ]; then
            die "未找到 manage-service 二进制；请用 --package-dir 指定或先构建产物"
        fi
        if [ -z "$AGENT_BIN" ] || [ ! -f "$AGENT_BIN" ]; then
            die "未找到 manage-agent 二进制；请用 --package-dir 指定或先构建产物"
        fi
        if [ -z "$FRONTEND_DIR" ] || [ ! -f "$FRONTEND_DIR/index.html" ]; then
            die "未找到 frontend 构建产物（index.html）；请用 --package-dir 指定或先构建产物"
        fi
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

render_panel_nginx() { # listen_port service_hostport console_root
    # service_hostport 为不含 scheme 的 host:port（模板里渲染进 upstream manage_service
    # 的 server 指令；各 location 的 proxy_pass 走上游名 http://manage_service）。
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

wait_health() {
    local i=0 max="$WAIT_SECONDS" hint="${LOG_HINT:-}"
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
    EXECUTE_TERMINAL=true \
    CONTROL_PLANE_URL="http://127.0.0.1:${SERVICE_PORT}" \
    REGISTER_TOKEN="$ONE_TIME_TOKEN" \
    bash "$INSTALL_AGENT_SCRIPT" "$AGENT_BIN" >/dev/null || die "本机 manage-agent 安装失败"
    log "本机 manage-agent 已安装并启动"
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
        if [ -f "$NGINX_SITE_CONF" ]; then
            echo "nginx 配置: $NGINX_SITE_CONF"
        else
            echo "nginx 配置: 未安装"
        fi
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
        if [ "$PURGE" = 1 ]; then
            rm -rf "$dir"
            log "docker 面板已卸载并清理数据"
        else
            log "docker 面板已卸载（数据保留在 ${dir}）"
        fi
        return 0
    fi
    systemctl disable --now manage-agent manage-service 2>/dev/null || true
    rm -f "$SYSTEMD_DIR/manage-agent.service" "$SYSTEMD_DIR/manage-service.service"
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$NGINX_SITE_CONF"
    if command -v nginx >/dev/null 2>&1; then
        if nginx -t >/dev/null 2>&1; then
            systemctl reload-or-restart nginx 2>/dev/null || true
        fi
    fi
    if [ "$PURGE" = 1 ]; then
        rm -rf "$SERVICE_ETC_DIR" "$SERVICE_DATA_DIR" "$SERVICE_LOG_DIR" "$CONSOLE_ROOT" "$AGENT_DIR"
        log "systemd 面板已卸载并清理数据"
    else
        log "systemd 面板已卸载（数据保留在 $SERVICE_DATA_DIR 与 ${AGENT_DIR}）"
    fi
}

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
        printf 'MIGRATION_MODE=auto\n'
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
    render_panel_nginx "$CONSOLE_PORT" "127.0.0.1:${SERVICE_PORT}" "$CONSOLE_ROOT" \
        | write_file_mode "$NGINX_SITE_CONF" 0644
    nginx -t >/dev/null || die "nginx 配置校验失败（${NGINX_SITE_CONF}）"
    systemctl enable nginx
    systemctl reload-or-restart nginx

    log "manage-service 与前端已安装（控制台端口 ${CONSOLE_PORT}）"
    LOG_HINT="journalctl -u manage-service -n 100"
    bootstrap_console
    install_local_agent_systemd
    LOG_HINT="journalctl -u manage-agent -n 100"
    wait_and_assign_agent
    print_summary "$first_install" "journalctl -u manage-service -n 100"
}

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
        printf '  enable_terminal: true\n'
        printf '  terminal_poll_interval_ms: 300\n'
        printf '  command_host_root: ""\n'
        printf '  enable_ops: false\n'
        printf '  allow_plugin_management: false\n'
        printf '  allow_upgrade: false\n'
        printf '  allow_restart: false\n'
        printf '  allow_package_install: false\n'
        printf '  enable_metrics: true\n'
        printf '  metrics_interval_sec: 60\n'
        printf '  # 宿主根只读挂载（compose.panel.yaml 的 /:/host:ro）：主机指标为宿主机口径\n'
        printf '  metrics_host_root: "/host"\n'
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
    render_panel_nginx 80 "manage-service:18080" "/usr/share/nginx/html" \
        | write_file_mode "$DATA_DIR/manage-panel-server.conf" 0644

    compose() { docker compose --project-name manage-panel --env-file "$env_file" \
        -f "$DATA_DIR/compose.panel.yaml" "$@"; }
    compose up -d manage-service manage-frontend || die "docker compose 启动 manage-service/manage-frontend 失败"
    log "manage-service 与前端容器已启动（控制台端口 ${CONSOLE_PORT}）"

    LOG_HINT="docker compose --project-name manage-panel --env-file $env_file -f $DATA_DIR/compose.panel.yaml logs manage-service"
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

if [ "$ACTION" = status ]; then do_status; exit 0; fi
if [ "$(id -u)" != 0 ]; then
    # docker 模式写的是用户指定的数据目录 + docker compose，非 root 可运行
    # （macOS Docker Desktop / 免 sudo 开发机场景）；systemd 模式必须 root。
    if [ "${PANEL_ALLOW_NONROOT:-0}" != 1 ] || [ "$MODE" != docker ]; then
        die "请用 root/sudo 执行"
    fi
    warn "非 root 运行 docker 模式（PANEL_ALLOW_NONROOT=1）：仅建议本机 Docker Desktop/开发环境使用"
fi
if [ "$ACTION" = uninstall ]; then do_uninstall; exit 0; fi

case "$MODE" in
    systemd) install_systemd ;;
    docker) install_docker ;;
esac
