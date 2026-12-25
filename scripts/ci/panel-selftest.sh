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
cat > "$SHIM/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$WORK/docker.log"
case "\$1 \${2:-}" in
  "compose version") exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM"/*
printf '#!/bin/sh\necho service-fake\n' > "$WORK/pkg/server"
printf '#!/bin/sh\necho agent-fake\n' > "$WORK/pkg/manage-agent"
printf '<html>panel</html>\n' > "$WORK/pkg/frontend/index.html"
cat > "$WORK/fake-install-agent.sh" <<EOF
#!/usr/bin/env bash
echo "agent-script EXECUTE_COMMANDS=\${EXECUTE_COMMANDS:-} EXECUTE_TERMINAL=\${EXECUTE_TERMINAL:-} CONTROL_PLANE_URL=\${CONTROL_PLANE_URL:-} REGISTER_TOKEN=\${REGISTER_TOKEN:-} ARG=\${1:-}" >> "$WORK/install-agent.log"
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
grep -q '^MIGRATION_MODE=auto$' "$ENV_FILE" && ok "env MIGRATION_MODE=auto（全新库自动建表）" || fail "env MIGRATION_MODE"
grep -q '^AUTH_COOKIE_ENABLED=true$' "$ENV_FILE" && ok "env AUTH_COOKIE_ENABLED" || fail "env AUTH_COOKIE_ENABLED"
grep -q '^ADMIN_INITIAL_PASSWORD=Passw0rdTest123$' "$ENV_FILE" && ok "env admin 密码" || fail "env admin 密码"
[ -x "$WORK/usr/local/bin/manage-service" ] && ok "service 二进制已安装" || fail "service 二进制缺失"
[ -f "$WORK/usr/share/manage-console/index.html" ] && ok "前端已复制" || fail "前端缺失"
[ -f "$WORK/etc/systemd/system/manage-service.service" ] && ok "systemd unit 已写入" || fail "systemd unit 缺失"
grep -q 'listen 8080 default_server;' "$WORK/etc/nginx/conf.d/manage-panel.conf" && ok "nginx listen 端口" || fail "nginx listen 端口"
grep -q 'server 127.0.0.1:18081;' "$WORK/etc/nginx/conf.d/manage-panel.conf" \
    && ok "nginx upstream 地址渲染" || fail "nginx upstream 地址渲染"
grep -q 'keepalive 32;' "$WORK/etc/nginx/conf.d/manage-panel.conf" \
    && ok "nginx upstream keepalive" || fail "nginx upstream keepalive"
grep -q 'proxy_pass http://manage_service;' "$WORK/etc/nginx/conf.d/manage-panel.conf" \
    && ok "nginx upstream 反代" || fail "nginx upstream 反代"
grep -q "proxy_set_header X-Forwarded-Proto \$upstream_proto;" "$WORK/etc/nginx/conf.d/manage-panel.conf" \
    && ok "nginx X-Forwarded-Proto 透传（upstream_proto map）" || fail "nginx X-Forwarded-Proto 透传"
grep -q 'proxy_request_buffering off;' "$WORK/etc/nginx/conf.d/manage-panel.conf" \
    && ok "nginx /api/ 请求体不缓冲" || fail "nginx /api/ 请求体不缓冲"
if grep -q '/api/v2/ai/' "$WORK/etc/nginx/conf.d/manage-panel.conf"; then
    fail "单机面板不应有 /api/v2/ai/ 死配置（不部署 ai-service）"
else
    ok "无 /api/v2/ai/ 死配置"
fi
grep -q 'root /.*manage-console;' "$WORK/etc/nginx/conf.d/manage-panel.conf" && ok "nginx root 渲染" || fail "nginx root"
grep -q 'enable --now manage-service' "$WORK/systemctl.log" && ok "systemctl 启动 service" || fail "systemctl 启动 service"
grep -q 'reload-or-restart nginx' "$WORK/systemctl.log" && ok "nginx 已 reload" || fail "nginx reload"
grep -q "agent-script EXECUTE_COMMANDS=true EXECUTE_TERMINAL=true CONTROL_PLANE_URL=http://127.0.0.1:18081 REGISTER_TOKEN=mrt_test_token" "$WORK/install-agent.log" \
    && ok "本机 agent 安装参数（EXECUTE_COMMANDS/EXECUTE_TERMINAL/URL/一次性令牌）" || fail "agent 安装参数错误：$(cat "$WORK/install-agent.log" 2>/dev/null)"
grep -q 'PATCH http://127.0.0.1:18081/api/v1/agents/1/assignment' "$FAKE_API_STATE/requests.log" \
    && ok "已调用 agent assignment 绑定项目" || fail "未调用 assignment"
grep -q 'POST http://127.0.0.1:18081/api/v1/agent-register-tokens' "$FAKE_API_STATE/requests.log" \
    && ok "已签发一次性注册令牌" || fail "未签发一次性注册令牌"
grep -q '初始密码: Passw0rdTest123' "$WORK/install.out" && ok "首次安装打印初始密码" || fail "首次安装未打印初始密码"

JWT_BEFORE="$(sed -n 's/^AUTH_JWT_SECRET=//p' "$ENV_FILE")"
PASS_BEFORE="$(sed -n 's/^ADMIN_INITIAL_PASSWORD=//p' "$ENV_FILE")"
env "${BASE_ENV[@]}" bash scripts/install-panel.sh --mode systemd \
    --port 8080 --service-port 18081 --package-dir "$WORK/pkg" \
    --admin-password OtherPass12345 >"$WORK/install2.out" 2>"$WORK/install2.err" \
    && ok "systemd 重跑退出 0" || fail "systemd 重跑失败：$(cat "$WORK/install2.err")"
[ "$(sed -n 's/^AUTH_JWT_SECRET=//p' "$ENV_FILE")" = "$JWT_BEFORE" ] && ok "重跑复用 JWT 密钥" || fail "重跑 JWT 密钥变化"
[ "$(sed -n 's/^ADMIN_INITIAL_PASSWORD=//p' "$ENV_FILE")" = "$PASS_BEFORE" ] && ok "重跑不覆盖 admin 密码" || fail "重跑覆盖 admin 密码"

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
PERM="$(stat -c %a "$DOCKER_DIR/.env" 2>/dev/null || stat -f %Lp "$DOCKER_DIR/.env" 2>/dev/null || echo unknown)"
[ "$PERM" = "600" ] && ok "docker .env 权限 600" || fail "docker .env 权限不是 600（${PERM}）"
grep -q '^CONSOLE_PORT=8080$' "$DOCKER_DIR/.env" && ok ".env CONSOLE_PORT" || fail ".env CONSOLE_PORT"
grep -q '^SERVICE_PORT=18081$' "$DOCKER_DIR/.env" && ok ".env SERVICE_PORT" || fail ".env SERVICE_PORT"
grep -q '^PANEL_HOSTNAME=panel-test-host$' "$DOCKER_DIR/.env" && ok ".env PANEL_HOSTNAME" || fail ".env PANEL_HOSTNAME"
[ -f "$DOCKER_DIR/compose.panel.yaml" ] && ok "compose.panel.yaml 已复制" || fail "compose.panel.yaml 缺失"
[ -f "$DOCKER_DIR/manage-panel-container.conf" ] && ok "容器 nginx 配置已复制" || fail "容器 nginx 配置缺失"
grep -q 'server manage-service:18080;' "$DOCKER_DIR/manage-panel-server.conf" \
    && ok "docker nginx upstream 地址" || fail "docker nginx upstream 地址"
grep -q 'proxy_pass http://manage_service;' "$DOCKER_DIR/manage-panel-server.conf" \
    && ok "docker nginx upstream 反代" || fail "docker nginx upstream 反代"
grep -q 'proxy_request_buffering off;' "$DOCKER_DIR/manage-panel-server.conf" \
    && ok "docker nginx /api/ 请求体不缓冲" || fail "docker nginx /api/ 请求体不缓冲"
grep -q 'register_token: "mrt_test_token"' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config 一次性令牌" || fail "agent-config 令牌"
grep -q 'execute_commands: true' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config execute_commands" || fail "agent-config execute_commands"
grep -q 'enable_terminal: true' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config enable_terminal" || fail "agent-config enable_terminal"
grep -q 'metrics_host_root: "/host"' "$DOCKER_DIR/agent-config.yaml" \
    && ok "agent-config metrics_host_root（宿主机口径）" || fail "agent-config metrics_host_root"
grep -q 'up -d manage-service manage-frontend' "$WORK/docker.log" \
    && ok "docker compose 先起 service/frontend" || fail "docker compose 起 service/frontend"
grep -q 'up -d manage-agent' "$WORK/docker.log" \
    && ok "docker compose 后起 agent" || fail "docker compose 起 agent"
grep -q 'PATCH http://127.0.0.1:18081/api/v1/agents/1/assignment' "$FAKE_API_STATE/requests.log" \
    && ok "docker 模式已绑定默认项目" || fail "docker 模式未绑定默认项目"

if [ "$FAILURES" -gt 0 ]; then
    echo "== panel 自测失败：$FAILURES 项 =="
    exit 1
fi
echo "== panel 自测通过 =="
