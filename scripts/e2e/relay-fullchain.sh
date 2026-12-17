#!/usr/bin/env bash
# 中继四节点全链路演练 e2e（tuxbuddy/manage#20）：
#   起栈（manage-service + 4 个独立 manage-agent 容器 A/B/C/D + HTTP echo 端点）
#   → 控制台 API 创建 4 个 relay 节点并 apply（真实 plugin_action configure）
#   → 等插件生效/入口 HTTP 200（smoke）
#   → 杀中间节点 C：入口明确失败（no_route/unreachable）→ 重启 C 自动恢复（failover）
#   → 单 yamux 会话 1000 并发流压测，记录吞吐/p99/内存（perf）
#
# 用法：
#   bash scripts/e2e/relay-fullchain.sh [--mode smoke|failover|perf|all] \
#     [--streams 1000] [--duration 10s] [--keep]
#
# 档位参数（对应 workflow_dispatch inputs）：
#   --mode smoke     仅验证四节点真实进程链 HTTP 200（目标 <3min）
#   --mode failover  额外验证杀 C → 明确错误码 → 恢复
#   --mode perf      额外验证 1 会话 streams 并发流压测（吞吐/p99/内存）
#   --mode all       依次执行以上三段
#   --streams N      并发流数（默认 1000）
#   --duration D     压测时长（Go duration，默认 10s）
#   --e2e            开启 A↔D 内层 TLS 加密（smoke 后自动跑两端不一致/错误 CA 负向验证）
#   --ha             开启 C→B 双上游主备（主链路经可杀 TCP 代理；smoke 后验证 <1s 故障切换与不回切）
#   --flow           开启流控演练：入口 A 限速/空闲超时（smoke 后验证限速公平、空闲关闭与活跃流不误杀）
#   --keep           保留栈与工作目录以便排查（打印清理命令）
#
# 组网（D1 选择 A：compose 多容器真实进程）：
#   relay-a(/chain/a) 监听 19443 + ingress 0.0.0.0:18090 → target /chain/a/b/c/d
#   relay-b(/chain/a/b) dial relay-a:19443
#   relay-c(/chain/a/b/c) dial relay-b:19443
#   relay-d(/chain/a/b/c/d) dial relay-c:19443，expose http → relay-echo:8080
#   节点均走同一测试 CA 的 mTLS + verify_identity（证书 CN/SAN 绑定 node_id）。
#   镜像：复用 docker/compose.yaml 与 docker/compose.relay.yaml（profile relay）；
#   从兄弟仓源码构建 manage-service / manage-agent，并构建 relay-echo 端点。
#   依赖：docker + compose v2 + curl + python3 + openssl；perf 额外需要 go。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（全文件禁用 SC2015）
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DOCKER_DIR="$ROOT/docker"
API_HELPER="$ROOT/scripts/e2e/relay-fullchain-api.py"
OUT_ROOT="$ROOT/scripts/e2e/relay-out"
MODE="smoke"
STREAMS=1000
DURATION="10s"
E2E=0
HA=0
FLOW=0
FLOW_BANDWIDTH_MBPS="${FLOW_BANDWIDTH_MBPS:-4}"
FLOW_IDLE_MS="${FLOW_IDLE_MS:-500}"
KEEP=0

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)     MODE="${2:?--mode 需要 smoke|failover|perf|all}"; shift 2 ;;
        --streams)  STREAMS="${2:?--streams 需要正整数}"; shift 2 ;;
        --duration) DURATION="${2:?--duration 需要时长（如 10s）}"; shift 2 ;;
        --e2e)      E2E=1; shift ;;
        --ha)       HA=1; shift ;;
        --flow)     FLOW=1; shift ;;
        --keep)     KEEP=1; shift ;;
        *) echo "未知参数：$1（支持 --mode smoke|failover|perf|all --streams N --duration 10s --e2e --ha --flow --keep）" >&2; exit 1 ;;
    esac
done
case "$MODE" in
    smoke|failover|perf|all) ;;
    *) echo "--mode 只支持 smoke|failover|perf|all" >&2; exit 1 ;;
esac
case "$STREAMS" in
    ''|*[!0-9]*) echo "--streams 需要正整数" >&2; exit 1 ;;
esac
[ "$STREAMS" -gt 0 ] || { echo "--streams 需要正整数" >&2; exit 1; }

PROJECT="${E2E_PROJECT:-relay-fullchain}"
[ "$PROJECT" != "manage" ] || { echo "E2E_PROJECT 不能用 manage（会动本地默认栈）" >&2; exit 1; }
SERVICE_PORT="${SERVICE_PORT:-18087}"
RELAY_ENTRY_PORT="${RELAY_ENTRY_PORT:-18090}"
CONSOLE_PORT="${CONSOLE_PORT:-18098}"
CP_URL="http://127.0.0.1:$SERVICE_PORT"
ENTRY_URL="http://127.0.0.1:$RELAY_ENTRY_PORT"

command -v docker >/dev/null || { echo "需要 docker" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "需要 docker compose v2" >&2; exit 1; }
command -v python3 >/dev/null || { echo "需要 python3" >&2; exit 1; }
command -v curl >/dev/null || { echo "需要 curl" >&2; exit 1; }
command -v openssl >/dev/null || { echo "需要 openssl" >&2; exit 1; }
[ -d "$ROOT/../manage-service" ] || { echo "缺少兄弟仓 ../manage-service（compose build 上下文）" >&2; exit 1; }
[ -d "$ROOT/../manage-agent" ] || { echo "缺少兄弟仓 ../manage-agent（compose build 上下文）" >&2; exit 1; }

pick_port() {
    python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'
}
RELAY_B_TUNNEL_PORT="${RELAY_B_TUNNEL_PORT:-$(pick_port)}"
export RELAY_B_TUNNEL_PORT
HA_PROXY_PORT="${RELAY_HA_PROXY_PORT:-$(pick_port)}"
HA_PROXY_ADDR="host.docker.internal:${HA_PROXY_PORT}"
HA_PROXY_PID=""
HA_FAILOVER_FILE=""
HA_METRICS_FILE=""
FLOW_CHECK_FILE=""
FLOW_METRICS_FILE=""

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="$OUT_ROOT/$TS-$MODE"
WORK="$(mktemp -d /tmp/manage-relay-fullchain.XXXXXX)"
mkdir -p "$OUT_DIR" "$WORK/runtime" "$WORK/tls" "$WORK/ca"

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
die()  { echo "中继演练中止：$1" >&2; exit 1; }
note() { printf '%s\n' "$1" >>"$OUT_DIR/trace.log"; }
FAILURES=0
SMOKE_OK=0
CHAIN_UP_SEC=0
FAILOVER_RAN=0
FAILOVER_FAILED=0
FAILOVER_RECOVERED=0
FAILURE_CODE=""
RECOVERY_SEC=0
PERF_RAN=0
PERF_OK=0

# 数据安全守卫（同 outage-drill / fullchain-e2e）：演练会清空项目卷，已有卷先拒绝。
VOLUME_NAME="${PROJECT}_manage-data"
if docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
    if [ "${E2E_WIPE_VOLUME:-0}" = 1 ]; then
        docker volume rm "$VOLUME_NAME" >/dev/null
    else
        echo "检测到已存在卷 ${VOLUME_NAME}（可能是真实数据）；确认后 E2E_WIPE_VOLUME=1 重跑，或换 E2E_PROJECT" >&2
        exit 1
    fi
fi

JWT_SECRET="$(head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
ADMIN_PASS="Relay-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cat > "$WORK/.env" <<EOF
AUTH_JWT_SECRET=$JWT_SECRET
ADMIN_INITIAL_PASSWORD=$ADMIN_PASS
AGENT_REGISTER_TOKEN=relay-unused-shared-token
CONSOLE_PORT=$CONSOLE_PORT
SERVICE_PORT=$SERVICE_PORT
MYSQL_ROOT_PASSWORD=relay-unused-mysql-pass
EOF

# 每轮随机 MAC（固定 02: 本地管理位，四节点末位 0a..0d 区分）；资产导入后真实
# agent 按 MAC 认领绑定演练项目。
MAC_PREFIX="$(head -c3 /dev/urandom | od -An -tx1 | tr -d ' \n')"
MAC_A="02:${MAC_PREFIX:0:2}:${MAC_PREFIX:2:2}:${MAC_PREFIX:4:2}:00:0a"
MAC_B="02:${MAC_PREFIX:0:2}:${MAC_PREFIX:2:2}:${MAC_PREFIX:4:2}:00:0b"
MAC_C="02:${MAC_PREFIX:0:2}:${MAC_PREFIX:2:2}:${MAC_PREFIX:4:2}:00:0c"
MAC_D="02:${MAC_PREFIX:0:2}:${MAC_PREFIX:2:2}:${MAC_PREFIX:4:2}:00:0d"
export RELAY_RUNTIME_DIR="$WORK/runtime"
export RELAY_TLS_DIR="$WORK/tls"
export RELAY_A_MAC="$MAC_A" RELAY_B_MAC="$MAC_B" RELAY_C_MAC="$MAC_C" RELAY_D_MAC="$MAC_D"
export RELAY_ENTRY_PORT

cc() {
    docker compose -p "$PROJECT" --env-file "$WORK/.env" \
        -f "$DOCKER_DIR/compose.yaml" -f "$DOCKER_DIR/compose.relay.yaml" \
        --profile relay --profile observability "$@"
}

container_of() {
    docker ps -a --filter "label=com.docker.compose.project=$PROJECT" \
        --filter "label=com.docker.compose.service=$1" -q 2>/dev/null | head -1
}

collect_logs() {
    mkdir -p "$OUT_DIR/logs" 2>/dev/null || true
    local _svc _cid
    for _svc in manage-service relay-a relay-b relay-c relay-d relay-echo; do
        _cid="$(container_of "$_svc")"
        if [ -n "$_cid" ]; then
            docker logs "$_cid" >"$OUT_DIR/logs/$_svc.log" 2>&1 || true
            docker inspect "$_cid" >"$OUT_DIR/logs/$_svc.inspect.json" 2>&1 || true
        fi
    done
}

stop_ha_proxy() {
    if [ -n "${HA_PROXY_PID:-}" ]; then
        kill "$HA_PROXY_PID" >/dev/null 2>&1 || true
        wait "$HA_PROXY_PID" 2>/dev/null || true
        HA_PROXY_PID=""
    fi
}

start_ha_proxy() {
    python3 "$API_HELPER" tcp-proxy --listen "0.0.0.0:${HA_PROXY_PORT}" \
        --target "127.0.0.1:${RELAY_B_TUNNEL_PORT}" >>"$OUT_DIR/ha-proxy.log" 2>&1 &
    HA_PROXY_PID=$!
    local _i
    for _i in $(seq 1 30); do
        if python3 - "${HA_PROXY_PORT}" <<'PYEOF'
import socket, sys
s = socket.socket()
s.settimeout(0.2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PYEOF
        then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

cleanup_stack() {
    stop_ha_proxy
    collect_logs
    if [ "$KEEP" = 1 ]; then
        echo "（--keep 已保留现场）工作目录：$WORK"
        echo "  清理命令：docker compose -p $PROJECT --env-file $WORK/.env -f $DOCKER_DIR/compose.yaml -f $DOCKER_DIR/compose.relay.yaml --profile relay --profile observability down --remove-orphans --volumes; rm -rf $WORK"
        return
    fi
    if [ -f "$WORK/.env" ]; then
        cc down --remove-orphans --volumes >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK" 2>/dev/null || true
}
# shellcheck disable=SC2154
trap 'relay_rc=$?; note "exit rc=$relay_rc"; cleanup_stack; exit "$relay_rc"' EXIT
set -E
trap 'note "err: line ${LINENO} rc=$? cmd: ${BASH_COMMAND}"' ERR

wait_http() { # <url> <substring> <timeout_sec>
    local _url="$1" _want="$2" _timeout="$3" _i _body
    for _i in $(seq 1 "$_timeout"); do
        if _body="$(curl -fsS --max-time 5 "$_url" 2>/dev/null)" && printf '%s' "$_body" | grep -q "$_want"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

entry_up() {
    local _body
    _body="$(curl -fsS --max-time 5 "$ENTRY_URL/" 2>/dev/null)" || return 1
    printf '%s' "$_body" | grep -q 'relay-echo-ok'
}

# ---- 1. 镜像构建（复用 compose build；不改兄弟仓工作区）----
echo "== 1. 构建镜像（manage-service / manage-agent / relay-echo）=="
cc down --remove-orphans --volumes >/dev/null 2>&1 || true
if [ "${RELAY_SKIP_BUILD:-0}" = 1 ]; then
    ok "跳过镜像构建（RELAY_SKIP_BUILD=1，使用本地已有 ghcr.io/tuxbuddy/*:latest）"
else
    cc build manage-service manage-agent relay-echo >"$OUT_DIR/build.log" 2>&1 \
        || { tail -40 "$OUT_DIR/build.log" >&2; die "镜像构建失败（详见 $OUT_DIR/build.log）"; }
    ok "镜像构建完成"
fi

# ---- 2. 起控制面 ----
echo "== 2. 起 manage-service 并等 /health =="
cc up -d manage-service >/dev/null
for _i in $(seq 1 90); do
    curl -fsS --max-time 3 "$CP_URL/health" >/dev/null 2>&1 && break
    sleep 2
done
curl -fsS --max-time 3 "$CP_URL/health" >/dev/null 2>&1 || die "控制面 /health 180s 未就绪"
ok "控制面就绪（host:$SERVICE_PORT → 容器 18080）"

# ---- 3. 项目 / 4 台待认领资产 / 4 枚一次性注册令牌 ----
echo "== 3. 创建演练项目、导入手工资产、铸一次性注册令牌 =="
python3 "$API_HELPER" setup --base "$CP_URL" --password "$ADMIN_PASS" \
    --macs "$MAC_A,$MAC_B,$MAC_C,$MAC_D" --out "$WORK/setup.json" \
    >"$OUT_DIR/setup.log" 2>&1 \
    || { cat "$OUT_DIR/setup.log" >&2; die "演练项目/资产/令牌准备失败"; }
ADMIN_TOKEN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["token"])' "$WORK/setup.json")"
PROJECT_ID="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["project_id"])' "$WORK/setup.json")"
ok "演练项目 id=${PROJECT_ID}，4 台资产已导入，一次性令牌已铸造"

# ---- 4. 测试 CA / 节点证书（CN/SAN 绑定 relay node_id，供 verify_identity）----
echo "== 4. 生成测试 CA 与四节点 mTLS 证书 =="
openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
    -keyout "$WORK/ca/ca.key" -out "$WORK/ca/ca.crt" \
    -subj "/CN=tuxbuddy-relay-e2e-ca" >/dev/null 2>&1 \
    || die "生成测试 CA 失败"
cp "$WORK/ca/ca.crt" "$WORK/tls/ca.crt"
for _pair in "a:/chain/a" "b:/chain/a/b" "c:/chain/a/b/c" "d:/chain/a/b/c/d"; do
    _name="${_pair%%:*}"
    _node_id="${_pair#*:}"
    _cn="relay:${_node_id}"
    _cn_esc="$(printf '%s' "$_cn" | sed 's|/|\\/|g')"
    openssl req -newkey rsa:2048 -nodes \
        -keyout "$WORK/tls/${_name}.key" -out "$WORK/tls/${_name}.csr" \
        -subj "/CN=${_cn_esc}" >/dev/null 2>&1 \
        || die "生成节点 ${_name} CSR 失败"
    cat >"$WORK/tls/${_name}.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=URI:relay://${_node_id},DNS:relay-${_name}
EOF
    openssl x509 -req -in "$WORK/tls/${_name}.csr" \
        -CA "$WORK/ca/ca.crt" -CAkey "$WORK/ca/ca.key" -CAcreateserial \
        -out "$WORK/tls/${_name}.crt" -days 7 -sha256 \
        -extfile "$WORK/tls/${_name}.ext" >/dev/null 2>&1 \
        || die "签发节点 ${_name} 证书失败"
    chmod 600 "$WORK/tls/${_name}.key"
    rm -f "$WORK/tls/${_name}.csr"
done
# 负向验证用：另一套无关 CA（不签 D 证书），供 --e2e 错误 CA 场景。
openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
    -keyout "$WORK/ca/bad-ca.key" -out "$WORK/tls/bad-ca.crt" \
    -subj "/CN=tuxbuddy-relay-e2e-bad-ca" >/dev/null 2>&1 \
    || die "生成错误测试 CA 失败"
ok "测试 CA 与 A/B/C/D 证书就绪（CN/SAN=relay node_id，verify_identity 可用）"

# ---- 5. 四个 agent 配置 + 起 relay 节点容器与 echo 端点 ----
echo "== 5. 启动 relay-a/b/c/d 与 relay-echo =="
for _name in a b c d; do
    _token="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["register_tokens"][sys.argv[2]])' "$WORK/setup.json" "$_name")"
    # 每容器独立 /etc/machine-id：Docker 容器共享宿主 /sys/class/dmi/id/product_uuid，
    # 不隔离会让四个 agent 采到同一 agent_uuid，被控制面当成同一个节点。
    head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$WORK/runtime/relay-${_name}-machine-id"
    cat >"$WORK/runtime/relay-${_name}-config.yaml" <<EOF
# 中继全链路演练专用 agent（relay-fullchain.sh 生成；一次性令牌仅注册消费）。
gateway_addrs: []
heartbeat_interval_sec: 10
data_dir: /opt/manage-agent/data
plugins_conf_dir: /opt/manage-agent/plugin-conf
log:
  level: info
  output: stdout
control_plane:
  enabled: true
  base_url: "http://manage-service:18080"
  register_token: "$_token"
  heartbeat_interval_sec: 10
  apply_repositories: false
  repo_apply_root: ""
  state_file: "/opt/manage-agent/data/http-agent-state.json"
  execute_commands: false
  enable_ops: true
  ops_poll_interval_sec: 2
  allow_plugin_management: true
  allow_upgrade: false
  allow_restart: false
  allow_package_install: false
  enable_metrics: false
  enable_inventory: false
EOF
done
cc up -d relay-echo relay-a relay-b relay-c relay-d >"$OUT_DIR/up-relay.log" 2>&1 \
    || { tail -40 "$OUT_DIR/up-relay.log" >&2; die "启动 relay 节点容器失败"; }
ok "relay-a/b/c/d 与 relay-echo 容器已启动"

echo "== 6. 等四个 agent 注册并按 MAC 认领资产 =="
python3 "$API_HELPER" wait-agents --setup "$WORK/setup.json" \
    --timeout 180 --out "$OUT_DIR/agents.json" \
    >"$OUT_DIR/agents.log" 2>&1 \
    || { cat "$OUT_DIR/agents.log" >&2; collect_logs; die "agent 180s 内未完成注册/认领"; }
AGENT_A="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["agents"]["a"]["agent_id"])' "$OUT_DIR/agents.json")"
AGENT_B="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["agents"]["b"]["agent_id"])' "$OUT_DIR/agents.json")"
AGENT_C="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["agents"]["c"]["agent_id"])' "$OUT_DIR/agents.json")"
AGENT_D="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["agents"]["d"]["agent_id"])' "$OUT_DIR/agents.json")"
ok "$(cat "$OUT_DIR/agents.log")"

# ---- 7. 控制台 API 创建 4 个 relay 节点并 apply，等下发任务成功 ----
if [ "$E2E" = 1 ] && [ "$HA" = 1 ]; then
    echo "== 7. API 创建 4 条 relay 节点配置并 apply（E2E 开启 + C→B 双上游主备）=="
elif [ "$E2E" = 1 ]; then
    echo "== 7. API 创建 4 条 relay 节点配置并 apply（E2E 开启：A ingress / D expose 内层 TLS）=="
elif [ "$HA" = 1 ]; then
    echo "== 7. API 创建 4 条 relay 节点配置并 apply（C→B 双上游主备：proxy priority 0 / 直连 priority 1）=="
else
    echo "== 7. API 创建 4 条 relay 节点配置并 apply（plugin_action configure）=="
fi
if [ "$HA" = 1 ]; then
    start_ha_proxy || die "启动 HA 主链路 TCP 代理失败（端口 ${HA_PROXY_PORT}）"
    ok "HA 主链路代理已启动（host:${HA_PROXY_PORT} → host:${RELAY_B_TUNNEL_PORT} → relay-b:19443；C 以 ${HA_PROXY_ADDR} 拨号）"
fi
CREATE_ARGS=(--setup "$WORK/setup.json" --agents "$OUT_DIR/agents.json" --timeout 120 --out "$OUT_DIR/nodes.json")
if [ "$E2E" = 1 ]; then
    CREATE_ARGS+=(--e2e)
fi
if [ "$HA" = 1 ]; then
    CREATE_ARGS+=(--ha --ha-proxy-addr "$HA_PROXY_ADDR")
fi
if [ "$FLOW" = 1 ]; then
    CREATE_ARGS+=(--flow-bandwidth-mbps "$FLOW_BANDWIDTH_MBPS" --flow-idle-ms "$FLOW_IDLE_MS")
fi
python3 "$API_HELPER" create-apply "${CREATE_ARGS[@]}" \
    >"$OUT_DIR/apply.log" 2>&1 \
    || { cat "$OUT_DIR/apply.log" >&2; collect_logs; die "relay 节点创建/下发失败（详见 $OUT_DIR/apply.log）"; }
cat "$OUT_DIR/apply.log"
ok "四节点 relay 插件配置均已热生效"

# ---- 8. smoke：入口 HTTP 200 ----
echo "== 8. smoke：经 A→B→C→D 访问 D 端点 HTTP =="
T_CHAIN_START="$(date +%s)"
if wait_http "$ENTRY_URL/" "relay-echo-ok" 90; then
    SMOKE_OK=1
    curl -fsS --max-time 5 "$ENTRY_URL/" >"$OUT_DIR/smoke-body.txt" 2>/dev/null || true
else
    fail "入口 90s 内未返回 relay-echo-ok"
    collect_logs
fi
T_CHAIN_END="$(date +%s)"
CHAIN_UP_SEC=$((T_CHAIN_END - T_CHAIN_START))
if [ "$SMOKE_OK" = 1 ]; then
    ok "四节点真实进程链打通，入口 HTTP 200（耗时 ${CHAIN_UP_SEC}s）：$(tr -d '\n' <"$OUT_DIR/smoke-body.txt")"
fi

# ---- 8b. e2e 负向：两端不一致 denied / 错误 CA e2e_failed，失败不降级明文 ----
E2E_NEG_FILE=""
if [ "$E2E" = 1 ] && [ "$SMOKE_OK" = 1 ]; then
    echo "== 8b. e2e 负向验证：两端不一致 → denied；错误 CA → e2e_failed；恢复后 HTTP 200 =="
    E2E_NEG_OUT="$OUT_DIR/e2e-negative.json"
    if python3 "$API_HELPER" e2e-negative --setup "$WORK/setup.json" \
        --nodes "$OUT_DIR/nodes.json" --entry-url "$ENTRY_URL" --timeout 45 \
        --out "$E2E_NEG_OUT" >"$OUT_DIR/e2e-negative.log" 2>&1; then
        E2E_NEG_FILE="$E2E_NEG_OUT"
        ok "e2e 负向验证通过：$(tr -d '\n' <"$OUT_DIR/e2e-negative.log")"
    else
        cat "$OUT_DIR/e2e-negative.log" >&2
        fail "e2e 负向验证失败（详见 e2e-negative.log）"
        collect_logs
    fi
fi

# ---- 8c. HA 双上游主备：主链路代理断开 → 备链路 <1s 接管 → 恢复不自动回切 ----
HA_RAN=0
HA_OK=0
if [ "$HA" = 1 ] && [ "$SMOKE_OK" = 1 ]; then
    echo "== 8c. HA 双上游主备：断开 C→B 主链路代理 → 备链路 <1s 接管 → failback=false 不回切 =="
    HA_RAN=1
    HA_FAILOVER_FILE="$OUT_DIR/ha-failover-probe.json"
    HA_METRICS_FILE="$OUT_DIR/ha-metrics.json"
    if python3 "$API_HELPER" metrics-ha-wait --base "$CP_URL" --token "$ADMIN_TOKEN" \
        --project "$PROJECT_ID" --agent-c "$AGENT_C" --agent-b "$AGENT_B" \
        --expect-c-priority 0 --timeout 25 --out "$OUT_DIR/ha-before.json" \
        >"$OUT_DIR/ha-before.log" 2>&1; then
        ok "HA 初始 active：C→B priority 0（主链路经代理）"
    else
        cat "$OUT_DIR/ha-before.log" >&2
        fail "HA 初始 active 未就绪（未观测到 C active_uplink_priority=0）"
    fi
    if [ -z "$HA_PROXY_PID" ]; then
        fail "HA 代理进程未运行，无法执行主链路故障切换"
    else
        kill "$HA_PROXY_PID" >/dev/null 2>&1 || true
        wait "$HA_PROXY_PID" 2>/dev/null || true
        HA_PROXY_PID=""
        if python3 "$API_HELPER" probe-fast --url "$ENTRY_URL/" --want relay-echo-ok \
            --timeout-ms 1000 --out "$OUT_DIR/ha-failover-probe.json" \
            >"$OUT_DIR/ha-failover-probe.log" 2>&1; then
            ok "主链路断开后备链路 <1s 接管，入口 HTTP 200：$(tr -d '\n' <"$OUT_DIR/ha-failover-probe.log")"
        else
            cat "$OUT_DIR/ha-failover-probe.log" >&2
            fail "主链路断开后 1s 内入口请求未恢复（详见 ha-failover-probe.log）"
        fi
        if python3 "$API_HELPER" metrics-ha-wait --base "$CP_URL" --token "$ADMIN_TOKEN" \
            --project "$PROJECT_ID" --agent-c "$AGENT_C" --agent-b "$AGENT_B" \
            --expect-c-priority 1 --min-c-failovers 1 --min-b-failovers 1 \
            --timeout 25 --out "$OUT_DIR/ha-metrics.json" \
            >"$OUT_DIR/ha-metrics.log" 2>&1; then
            ok "遥测记录 HA 切换：$(tr -d '\n' <"$OUT_DIR/ha-metrics.log")"
        else
            cat "$OUT_DIR/ha-metrics.log" >&2
            fail "25s 内未观测到 HA 切换遥测（C active priority=1 / failovers_total>=1）"
        fi
        if start_ha_proxy; then
            ok "HA 主链路代理已重启（端口 ${HA_PROXY_PORT}）"
        else
            fail "HA 主链路代理重启失败"
        fi
        # 等主链路按退避重连（最长约 5s）：failback=false 应保持备链路 active。
        sleep 5
        if python3 "$API_HELPER" metrics-ha-wait --base "$CP_URL" --token "$ADMIN_TOKEN" \
            --project "$PROJECT_ID" --agent-c "$AGENT_C" --agent-b "$AGENT_B" \
            --expect-c-priority 1 --min-c-failovers 1 --min-b-failovers 1 \
            --timeout 15 --out "$OUT_DIR/ha-after-recover.json" \
            >"$OUT_DIR/ha-after-recover.log" 2>&1; then
            ok "主链路恢复后 failback=false 未自动回切：$(tr -d '\n' <"$OUT_DIR/ha-after-recover.log")"
        else
            cat "$OUT_DIR/ha-after-recover.log" >&2
            fail "主链路恢复后 active 不应回切到 priority 0"
        fi
        if python3 "$API_HELPER" probe-fast --url "$ENTRY_URL/" --want relay-echo-ok \
            --timeout-ms 2000 --out "$OUT_DIR/ha-after-recover-probe.json" \
            >"$OUT_DIR/ha-after-recover-probe.log" 2>&1; then
            ok "HA 备链路持续可用：$(tr -d '\n' <"$OUT_DIR/ha-after-recover-probe.log")"
        else
            cat "$OUT_DIR/ha-after-recover-probe.log" >&2
            fail "HA 主链路恢复后入口请求失败"
        fi
    fi
    if [ "$FAILURES" = 0 ]; then
        HA_OK=1
    fi
fi

# ---- 8d. 流控：节点级带宽上限 + 流空闲超时 + 活跃流不误杀 ----
if [ "$FLOW" = 1 ] && [ "$SMOKE_OK" = 1 ]; then
    echo "== 8d. 流控：A 带宽上限 ${FLOW_BANDWIDTH_MBPS}Mbps / 空闲超时 ${FLOW_IDLE_MS}ms =="
    FLOW_CHECK_FILE="$OUT_DIR/flow-check.json"
    FLOW_METRICS_FILE="$OUT_DIR/flow-metrics.json"
    if python3 "$API_HELPER" flow-check --url "$ENTRY_URL" \
        --bandwidth-mbps "$FLOW_BANDWIDTH_MBPS" --idle-ms "$FLOW_IDLE_MS" \
        --out "$FLOW_CHECK_FILE" >"$OUT_DIR/flow-check.log" 2>&1; then
        ok "流控行为验证通过：$(tr -d '\n' <"$OUT_DIR/flow-check.log")"
    else
        cat "$OUT_DIR/flow-check.log" >&2
        fail "流控验证失败（详见 flow-check.log）"
    fi
    if python3 "$API_HELPER" flow-metrics-wait --base "$CP_URL" --token "$ADMIN_TOKEN" \
        --project "$PROJECT_ID" --agent-a "$AGENT_A" --timeout 25 \
        --out "$FLOW_METRICS_FILE" >"$OUT_DIR/flow-metrics.log" 2>&1; then
        ok "遥测记录流控事件：$(tr -d '\n' <"$OUT_DIR/flow-metrics.log")"
    else
        cat "$OUT_DIR/flow-metrics.log" >&2
        fail "25s 内未观测到流控遥测（throttle_events_total/idle_timeouts_total >= 1）"
    fi
fi

# ---- 9. failover：杀 C → 明确错误码 → 重启 C 恢复 ----
if [ "$SMOKE_OK" = 1 ] && { [ "$MODE" = "failover" ] || [ "$MODE" = "all" ]; }; then
    echo "== 9. failover：杀 relay-c 容器 → 明确失败 → 重启恢复 =="
    FAILOVER_RAN=1
    C_ID="$(container_of relay-c)"
    if [ -z "$C_ID" ]; then
        fail "找不到 relay-c 容器"
    else
        T_KILL="$(date +%s)"
        docker kill "$C_ID" >/dev/null 2>&1 && ok "relay-c 已 kill（${C_ID}）" || fail "docker kill relay-c 失败"
        FAILED=0
        for _i in $(seq 1 15); do
            set +e
            FAIL_HTTP="$(curl -sS --max-time 5 -o "$OUT_DIR/failover-body.txt" -w '%{http_code}' "$ENTRY_URL/" 2>"$OUT_DIR/failover-curl.err")"
            FAIL_RC=$?
            set -e
            if [ "$FAIL_RC" != 0 ] || [ "$FAIL_HTTP" != 200 ]; then
                FAILED=1
                break
            fi
            sleep 1
        done
        if [ "$FAILED" = 1 ]; then
            FAILOVER_FAILED=1
            ok "kill C 后入口请求明确失败（curl_rc=${FAIL_RC} http=${FAIL_HTTP}）"
        else
            fail "kill C 后 15s 内入口请求仍返回 200"
        fi
        if python3 "$API_HELPER" metrics-wait-failure --base "$CP_URL" --token "$ADMIN_TOKEN" \
            --project "$PROJECT_ID" --agent-id "$AGENT_A" --timeout 30 \
            --out "$OUT_DIR/failover-metrics.json" >"$OUT_DIR/failover-metrics.log" 2>&1; then
            FAILURE_CODE="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]))["failure_codes"];print(",".join(sorted(d)))' "$OUT_DIR/failover-metrics.json")"
            ok "遥测确认明确错误码：open_total{result=${FAILURE_CODE}} > 0"
        else
            cat "$OUT_DIR/failover-metrics.log" >&2
            fail "30s 内未观测到 no_route/unreachable 遥测错误码"
        fi
        if docker start "$C_ID" >/dev/null 2>&1; then
            ok "relay-c 已重启"
        else
            fail "docker start relay-c 失败"
        fi
        T_RECOVER_START="$(date +%s)"
        if wait_http "$ENTRY_URL/" "relay-echo-ok" 90; then
            FAILOVER_RECOVERED=1
            curl -fsS --max-time 5 "$ENTRY_URL/" >"$OUT_DIR/failover-recovered-body.txt" 2>/dev/null || true
        else
            fail "重启 C 后 90s 内入口未恢复 200"
            collect_logs
        fi
        RECOVERY_SEC=$(( $(date +%s) - T_RECOVER_START ))
        if [ "$FAILOVER_RECOVERED" = 1 ]; then
            ok "relay-c 重启后链路自动恢复（耗时 ${RECOVERY_SEC}s）"
        fi
    fi
fi

# ---- 10. perf：单 yamux 会话 1000 并发流压测 ----
if [ "$SMOKE_OK" = 1 ] && { [ "$MODE" = "perf" ] || [ "$MODE" = "all" ]; }; then
    echo "== 10. perf：streams=${STREAMS} duration=${DURATION} 并发流压测 =="
    PERF_RAN=1
    if ! command -v go >/dev/null 2>&1; then
        fail "perf 档需要 go 构建 cmd/relayload"
    else
        case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in
            x86_64|amd64) RELAYLOAD_GOARCH=amd64 ;;
            aarch64|arm64) RELAYLOAD_GOARCH=arm64 ;;
            *) RELAYLOAD_GOARCH=amd64 ;;
        esac
        if (cd "$ROOT/../manage-service" && CGO_ENABLED=0 GOOS=linux GOARCH="$RELAYLOAD_GOARCH" \
            go build -trimpath -o "$WORK/relayload" ./cmd/relayload) \
            >"$OUT_DIR/relayload-build.log" 2>&1; then
            ok "relayload 构建完成（linux/${RELAYLOAD_GOARCH}，在网络内直连 relay-a:18090）"
        else
            tail -20 "$OUT_DIR/relayload-build.log" >&2
            fail "relayload 构建失败"
        fi
    fi
    if [ -x "$WORK/relayload" ]; then
        A_ID="$(container_of relay-a)"
        B_ID="$(container_of relay-b)"
        C_ID2="$(container_of relay-c)"
        D_ID="$(container_of relay-d)"
        if [ -z "$A_ID" ] || [ -z "$B_ID" ] || [ -z "$C_ID2" ] || [ -z "$D_ID" ]; then
            fail "压测前找不到完整 relay-a/b/c/d 容器"
        else
            NAME_A="$(docker inspect --format '{{.Name}}' "$A_ID" | sed 's|^/||')"
            NAME_B="$(docker inspect --format '{{.Name}}' "$B_ID" | sed 's|^/||')"
            NAME_C="$(docker inspect --format '{{.Name}}' "$C_ID2" | sed 's|^/||')"
            NAME_D="$(docker inspect --format '{{.Name}}' "$D_ID" | sed 's|^/||')"
            : >"$OUT_DIR/perf-memory.log"
            rm -f "$WORK/perf-stop"
            (
                while [ ! -f "$WORK/perf-stop" ]; do
                    printf 'T %s\n' "$(date +%s)" >>"$OUT_DIR/perf-memory.log"
                    docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' \
                        "$A_ID" "$B_ID" "$C_ID2" "$D_ID" >>"$OUT_DIR/perf-memory.log" 2>/dev/null || true
                    sleep 1
                done
            ) &
            MEM_PID=$!
            set +e
            docker run --rm --network "${PROJECT}_default" \
                -v "$WORK:/work:ro" -v "$OUT_DIR:/out" \
                --entrypoint /work/relayload ghcr.io/tuxbuddy/relay-echo:latest \
                -addr relay-a:18090 -streams "$STREAMS" -duration "$DURATION" \
                -json-out /out/perf-loadtest.json \
                >"$OUT_DIR/perf-loadtest.stdout" 2>&1
            PERF_TOOL_RC=$?
            set -e
            touch "$WORK/perf-stop"
            wait "$MEM_PID" || true
            note "relayload rc=$PERF_TOOL_RC"
            if [ "$PERF_TOOL_RC" != 0 ]; then
                fail "relayload 压测进程返回非 0（rc=${PERF_TOOL_RC}，详见 perf-loadtest.stdout）"
            fi
            if python3 - "$OUT_DIR/perf-loadtest.json" "$STREAMS" <<'PYEOF'
import json, sys
path, streams = sys.argv[1], int(sys.argv[2])
try:
    d = json.load(open(path))
except Exception as exc:
    print(f"perf json missing/invalid: {exc}")
    sys.exit(1)
lat = d.get("latency_ms") or {}
print("perf: streams=%s peak=%s requests=%s success=%s errors=%s qps=%s throughput_mbps=%s p50=%sms p95=%sms p99=%sms" % (
    d.get("streams"), d.get("peak_concurrent"), d.get("requests_total"), d.get("success_total"),
    d.get("errors_total"), d.get("qps"), d.get("throughput_mbps"), lat.get("p50"), lat.get("p95"), lat.get("p99")))
ok = (int(d.get("errors_total") or 0) == 0
      and int(d.get("success_total") or 0) >= streams
      and int(d.get("peak_concurrent") or 0) >= streams)
sys.exit(0 if ok else 1)
PYEOF
            then
                PERF_OK=1
                ok "perf：${STREAMS} 并发流全部成功（errors=0，peak>=${STREAMS}）"
            else
                fail "perf 断言未通过（errors=0 / success>=${STREAMS} / peak>=${STREAMS}）"
            fi
            MIN_ACTIVE="$(python3 -c 'import sys;n=float(sys.argv[1]);print(max(1,int(n*0.9)))' "$STREAMS")"
            if python3 "$API_HELPER" metrics-streams --base "$CP_URL" --token "$ADMIN_TOKEN" \
                --project "$PROJECT_ID" --agent-id "$AGENT_A" --agent-relay "$AGENT_B" \
                --agent-extra "$AGENT_B,$AGENT_C,$AGENT_D" \
                --expect-min "$MIN_ACTIVE" --timeout 20 --out "$OUT_DIR/streams-metrics.json" \
                >"$OUT_DIR/streams-metrics.log" 2>&1; then
                ok "遥测记录：$(cat "$OUT_DIR/streams-metrics.log")"
            else
                cat "$OUT_DIR/streams-metrics.log" >&2
                fail "relay.streams_active 遥测未达预期（详见 streams-metrics.log）"
            fi
            MEM_NAMES="$NAME_A=relay-a,$NAME_B=relay-b,$NAME_C=relay-c,$NAME_D=relay-d"
            if python3 "$API_HELPER" memory-max --log "$OUT_DIR/perf-memory.log" \
                --names "$MEM_NAMES" --out "$OUT_DIR/perf-memory-max.json" \
                >"$OUT_DIR/perf-memory.log.txt" 2>&1 && python3 - "$OUT_DIR/perf-memory-max.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
peaks = d.get("peaks") or {}
sys.exit(0 if len(peaks) >= 4 and all(v.get("peak_mib", 0) > 0 for v in peaks.values()) else 1)
PYEOF
            then
                ok "内存采样：$(cat "$OUT_DIR/perf-memory.log.txt")"
            else
                fail "docker stats 内存采样不足/解析失败（期望 4 个 relay 容器均有峰值）"
            fi
        fi
    fi
fi

# ---- 11. 汇总 ----
echo "== 11. 汇总与留档 =="
python3 "$API_HELPER" summary --out-dir "$OUT_DIR" --mode "$MODE" \
    --streams "$STREAMS" --duration "$DURATION" --failures "$FAILURES" \
    --chain-up "$CHAIN_UP_SEC" --smoke-ok "$SMOKE_OK" \
    --failover-ran "$FAILOVER_RAN" --failover-failed "$FAILOVER_FAILED" \
    --failure-code "$FAILURE_CODE" --failover-recovered "$FAILOVER_RECOVERED" \
    --recovery "$RECOVERY_SEC" --perf-ran "$PERF_RAN" --perf-ok "$PERF_OK" \
    --agents "$OUT_DIR/agents.json" --nodes "$OUT_DIR/nodes.json" \
    --e2e "$E2E" --e2e-negative "$E2E_NEG_FILE" \
    --ha "$HA" --ha-failover "$HA_FAILOVER_FILE" --ha-metrics "$HA_METRICS_FILE" \
    --flow "$FLOW" --flow-check "$FLOW_CHECK_FILE" --flow-metrics "$FLOW_METRICS_FILE" \
    >"$OUT_DIR/summary.out" 2>&1 || fail "生成 summary 失败"
if [ -f "$OUT_DIR/summary.md" ]; then
    cat "$OUT_DIR/summary.md"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        cat "$OUT_DIR/summary.md" >>"$GITHUB_STEP_SUMMARY"
    fi
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "== 中继全链路演练失败：${FAILURES} 项（现场：${OUT_DIR}）=="
    exit 1
fi
echo "== 中继全链路演练通过（mode=${MODE} e2e=${E2E} ha=${HA} flow=${FLOW}；留档：${OUT_DIR}/summary.json）=="
