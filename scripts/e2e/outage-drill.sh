#!/usr/bin/env bash
# 断链演练 e2e（tuxbuddy/deploy#16，TuxBuddy#18 验收②回归项）：
#   起栈 → 注册稳定 → 基线计数 → 注入断链（链路断、节点活着）→ 窗口内验证
#   agent 不崩且本地采集照常 → 解除断链 → 等 spool/outbox 排空 → 服务端逐条对账
#   （不丢 / 不重 / observed_at 保真）→ drill-summary.json + 日志归档。
#
# 用法：
#   bash scripts/e2e/outage-drill.sh [--window smoke|full] [--keep]
#     --window smoke  300s 断链窗口（默认；本地/CI 快档）
#     --window full   1800s 断链窗口（对齐 TuxBuddy#18 验收原文；发版前跑）
#     --keep          结束后保留栈与现场（调试；打印清理命令，不自动清理）
#
# D1 阻断手段（issue #16 待决策项）：缺省 iptables DROP——在 agent 网络命名空间
#   里 DROP 出站到控制面端口（18080）的 TCP 包。语义 = 「链路断、节点活着」：
#   agent 进程、本地计划、DNS、其他出站都不受影响，只有到控制面的包被丢，
#   与真实弱网断链最贴近。注入器是一个 alpine+iptables 的一次性容器
#   （--network container:<agent> 进入 agent 的 netns；NET_ADMIN 只授予注入器，
#   agent 容器零改动零提权）。注入器镜像构建失败（离线环境拉不到 apk 包）时
#   自动降级 docker network disconnect：容器整网断开（DNS/本地网一并断、
#   重连后可能换 IP）——仍是「节点活着、链路断」，但语义更彻底也更粗，
#   降级事实写进 drill-summary.json 的 inject_method 字段。
# D2 档位：full=1800s 对齐验收原文；60 分钟跨容量预算档（#42）不在本单范围。
#
# 对账取数端点依据（读 manage-service 源码确认，只读）：
#   - 样本逐条对账用 GET /api/v1/projects/:project_id/metrics?agent_id=&metric=&from=&to=
#     （internal/transport/http/parity/metric.go queryMetrics → app/metric
#     service.go Query → dao/metric.go Query：JOIN agents 按 a.project_id 过滤，
#     按 ts 窗口返回**原始采样点**；limit 无服务端封顶，传大值即可）。样本入库
#     无去重（InsertSamples 直插），行数即服务端收到数；选单一指标 cpu_usage
#     （每采集 tick 恰好 1 条）把「样本数对账」化简为「tick 数对账」，两侧都是
#     精确整数。聚合端点 /metrics/series 是分桶聚合（Aggregate），不能逐条
#     对账——特此注明弃用原因。
#   - 心跳 edge 块（离线窗口起止随心跳上报）经
#     GET /api/v1/agents/:agent_id/runtime-status（parity/agent.go：透传
#     persistence_stats + edge 两块，manage-agent#42/#43 配套契约）。
#   - ops 任务结果契约：POST /api/v1/agents/:agent_id/ops-tasks/:target_id/result
#     （parity/ops.go reportAgentOpsTask → app/ops service.go Report：按 target
#     单行 MarkTarget 覆盖结算——重复回报幂等覆盖同一行，不产生第二条结算；
#     attempt/fencing 三元组去重由节点侧 outbox 承担
#     （manage-agent internal/outbox/store.go 唯一键），当前控制面回报契约
#     未消费该字段——如实记录，见 summary 的 reconcile_no_dup.note）。
#
# 栈形态：复用 docker/compose.yaml（fullchain-e2e 同款）。只起 manage-service +
#   manage-agent（观测档 profile；console/ai/mysql 均不起），因此只 build 两个
#   镜像（compose build 指定服务名，复用层缓存）——不跑 scripts/build-images.sh
#   全量（它还要 npm build frontend + ai-service，本演练用不到）。agent 配置经
#   运行时生成的 compose overlay 注入（不动 docker/agent-config.yaml 用户现场）；
#   固定 MAC 先导入手工资产、再由真实 agent 按 MAC 认领（app/agent/service.go
#   RegisterWithOptions 的 byMAC 认领分支）——agent 因此落进演练项目，服务端
#   样本查询面按 a.project_id 过滤，未认领 agent（project_id=0）查不到，这一步
#   是样本对账的前提。
#
# 对账数字口径（issue #16「不丢不重」）：
#   不丢：服务端 cpu_usage 行数增量 == 节点 push 尝试数增量。恒等链：1 采集
#         tick = 1 次 push 尝试（agent 对上传失败全量暂存重传）= 1 条
#         cpu_usage；断链窗口内的 tick 经 pending/spool 全量补发，两侧都按
#         计数器/行数精确可数。
#   不重：cpu_usage 无重复 ts 分组（重复投递成对出现）+ ops 重复回报幂等探针。
#   保真：断链窗口内样本行的节点时间戳全部早于恢复时刻（这些样本只能恢复后
#         到达，ts 却仍是采集时刻——补发不改变事实时间）。
#
# 依赖：docker + compose v2 + curl + python3（JSON 取数）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DOCKER_DIR="$ROOT/docker"
OUT_ROOT="$ROOT/scripts/e2e/out"

# ---- 参数 ----
WINDOW="smoke"
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --window) WINDOW="${2:?--window 需要 smoke|full}"; shift 2 ;;
        --keep)   KEEP=1; shift ;;
        *) echo "未知参数：${1}（支持 --window smoke|full --keep）" >&2; exit 1 ;;
    esac
done
case "$WINDOW" in
    smoke) OUTAGE_SEC=300 ;;
    full)  OUTAGE_SEC=1800 ;;
    *) echo "--window 只支持 smoke|full" >&2; exit 1 ;;
esac

# 档位内节奏参数：smoke/full 同一套（只差断链时长）。周期受 agent 下限约束：
# 心跳 ≥5s、采集 ≥10s（internal/httpreport/runner.go 钳制）。
HEARTBEAT_SEC=10      # 离线判定 = 连续 2 次失败（threshold=2）≈ 20s 翻转
METRICS_SEC=15        # 主机样本采集/上报周期
PLAN_SEC=30           # edge 本地计划周期（离线窗口内照常执行落 spool）
STABLE_SEC=45         # 基线前稳定观察窗（≥3 个采集周期）
DRAIN_TIMEOUT=240     # 恢复后排空等待上限

PROJECT="${E2E_PROJECT:-outage-drill}"
SERVICE_PORT="${SERVICE_PORT:-18086}"
CP_PORT=18080                    # compose 内 manage-service 容器端口（固定）
INJECTOR_IMAGE="manage-outage-injector:drill"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="$OUT_ROOT/$TS"
WORK="$(mktemp -d /tmp/manage-outage-drill.XXXXXX)"
mkdir -p "$OUT_DIR"

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
die()  { echo "演练中止：$1" >&2; exit 1; }
FAILURES=0
AGENT_CONTAINER=""
METHOD="iptables"    # 注入手段（注入器镜像构建失败降级 disconnect）

note() { printf '%s\n' "$1" >>"$OUT_DIR/drill-trace.log"; }

# agent 指标面绑定 127.0.0.1（不暴露网络）；docker exec 与 agent 同 netns 可抓。
snapshot_agent_metrics() {
    docker exec "$AGENT_CONTAINER" wget -qO- "http://127.0.0.1:19714/metrics" 2>/dev/null \
        >"$1" || true
}
# 从 /metrics 快照取计数（无此行输出空串）。用法：mval <file> <metric> [label子串]
mval() {
    python3 - "$1" "$2" "${3:-}" <<'PYEOF'
import re, sys
try:
    text = open(sys.argv[1]).read()
except OSError:
    sys.exit(0)
name, labels = sys.argv[2], sys.argv[3]
pat = re.compile(r"^" + re.escape(name) + r"(\{[^}]*\})?\s+(\S+)", re.M)
for m in pat.finditer(text):
    if not labels or labels in (m.group(1) or ""):
        print(m.group(2))
        break
PYEOF
}
# 多系列求和（telemetry_replayed_total 按 tier 分系列，须全加）。用法：msum <file> <metric> [label子串]
msum() {
    python3 - "$1" "$2" "${3:-}" <<'PYEOF'
import re, sys
try:
    text = open(sys.argv[1]).read()
except OSError:
    sys.exit(0)
name, labels = sys.argv[2], sys.argv[3]
pat = re.compile(r"^" + re.escape(name) + r"(\{[^}]*\})?\s+(\S+)", re.M)
total = 0
for m in pat.finditer(text):
    if not labels or labels in (m.group(1) or ""):
        total += float(m.group(2))
if total or pat.search(text):
    print(int(total) if total == int(total) else total)
PYEOF
}
num_or() { # <value> <default>：空/非数字取默认（汇总前归一化，保证 JSON 合法）
    case "${1:-}" in
        ''|*[!0-9]*) printf '%s' "$2" ;;
        *) printf '%s' "$1" ;;
    esac
}
# 稳态静默检测：连续两次抓取 push 计数不变（排除「抓在在途批次中段」的竞态，
# 保证服务端行数与节点计数器读数可对齐）。
await_quiesce() { # <out-file>
    local _f="$1" _prev="" _cur="" _i _s _e
    for _i in $(seq 1 10); do
        snapshot_agent_metrics "$_f"
        _s="$(mval "$_f" manage_agent_metrics_push_total success)"
        _e="$(mval "$_f" manage_agent_metrics_push_total error)"
        [ -n "$_s" ] || _s=0
        [ -n "$_e" ] || _e=0
        _cur=$(( _s + _e ))
        if [ -n "$_prev" ] && [ "$_cur" = "$_prev" ] \
            && [ "$(mval "$_f" manage_agent_metrics_push_pending)" = "0" ]; then
            return 0
        fi
        _prev="$_cur"
        sleep 3
    done
    return 1
}

command -v docker >/dev/null || die "需要 docker"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2"
command -v python3 >/dev/null || die "需要 python3（JSON 取数）"
command -v curl >/dev/null || die "需要 curl"
[ -d "$ROOT/../manage-service" ] || die "缺少兄弟仓 ../manage-service（compose build 上下文）"
[ -d "$ROOT/../manage-agent" ] || die "缺少兄弟仓 ../manage-agent（compose build 上下文）"
[ "$PROJECT" != "manage" ] || die "E2E_PROJECT 不能用 manage（会动本地默认栈）"

# 数据安全守卫（同 fullchain-e2e）：演练清项目卷，已有卷先拒绝。
VOLUME_NAME="${PROJECT}_manage-data"
if docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
    if [ "${E2E_WIPE_VOLUME:-0}" = 1 ]; then
        docker volume rm "$VOLUME_NAME" >/dev/null
    else
        die "检测到已存在卷 ${VOLUME_NAME}（可能是真实数据）；确认后 E2E_WIPE_VOLUME=1 重跑"
    fi
fi

cleanup_env() {
    if [ "$KEEP" = 1 ]; then
        echo "（--keep 已保留现场）清理命令："
        echo "  docker compose -p $PROJECT --env-file $WORK/.env -f $DOCKER_DIR/compose.yaml down --remove-orphans --volumes"
        echo "  docker rm -f ${AGENT_CONTAINER:-<agent>}"
        return
    fi
    docker compose -p "$PROJECT" --env-file "$WORK/.env" -f "$DOCKER_DIR/compose.yaml" \
        down --remove-orphans --volumes >/dev/null 2>&1 || true
    if [ -n "$AGENT_CONTAINER" ]; then
        docker rm -f "$AGENT_CONTAINER" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
# bash 3.2 的 EXIT trap 会把 $? 重置为 0（仅 set -u 类中止例外，无法挽回）；
# 显式 exit/die/set -e 路径靠这里保码。drill_rc 在 trap 内取 $?。
# shellcheck disable=SC2154
trap 'drill_rc=$?; note "exit rc=$drill_rc"; cleanup_env; exit "$drill_rc"' EXIT
# set -e 静默中断取证（#16 首跑中断的教训）：任何未被 || / if 短路的命令失败
# 都把 行号/rc/命令 写进 drill-trace.log——否则 set -euo pipefail 下某命令非零
# 退出只会无痕死掉（stderr 不进现场目录，事后无从定位）。
set -E
trap 'note "err: line ${LINENO} rc=$? cmd: ${BASH_COMMAND}"' ERR

# ---- 1. 注入器镜像（D1 主案：agent netns 内 iptables DROP）----
echo "== 1. 注入器镜像（alpine + iptables）=="
if ! docker image inspect "$INJECTOR_IMAGE" >/dev/null 2>&1; then
    docker build -q -t "$INJECTOR_IMAGE" -f - /tmp >"$OUT_DIR/injector-build.log" 2>&1 <<'EOF'
FROM alpine:3.22
RUN apk add --no-cache iptables
EOF
fi
if docker image inspect "$INJECTOR_IMAGE" >/dev/null 2>&1; then
    METHOD="iptables"
    ok "注入器就绪（iptables DROP，agent 容器零改动零提权）"
else
    METHOD="disconnect"
    echo "   ! 注入器镜像构建失败（离线/无 apk 源），降级 docker network disconnect"
    echo "     （语义差异：DNS/本地网一并断、重连可能换 IP；均为「节点活着、链路断」）"
fi

# ---- 2. 起栈：compose build 两镜像 → service → 等健康 ----
echo "== 2. 起栈（service + agent 观测档；窗口=${WINDOW}/${OUTAGE_SEC}s）=="
JWT_SECRET="$(head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
ADMIN_PASS="Drill-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cat > "$WORK/.env" <<EOF
AUTH_JWT_SECRET=$JWT_SECRET
ADMIN_INITIAL_PASSWORD=$ADMIN_PASS
AGENT_REGISTER_TOKEN=drill-unused-shared-token
CONSOLE_PORT=18099
SERVICE_PORT=$SERVICE_PORT
MYSQL_ROOT_PASSWORD=drill-unused-mysql-pass
EOF
cc() { docker compose -p "$PROJECT" --env-file "$WORK/.env" -f "$DOCKER_DIR/compose.yaml" "$@"; }
# ca = 加演练 overlay（agent 配置/覆盖挂载；step 4 之后才可用）
ca() { cc --profile observability -f "$WORK/compose-agent.yaml" "$@"; }
cc down --remove-orphans --volumes >/dev/null 2>&1 || true

# 只 build 演练需要的两个镜像（分层缓存命中时秒级；CI 冷建数分钟）。
cc build manage-service manage-agent >"$OUT_DIR/build.log" 2>&1 \
    || die "镜像构建失败（详见 $OUT_DIR/build.log）"
ok "manage-service / manage-agent 镜像就绪"

cc up -d manage-service >/dev/null
CP_URL="http://127.0.0.1:$SERVICE_PORT"
for _ in $(seq 1 90); do
    curl -fsS "$CP_URL/health" >/dev/null 2>&1 && break
    sleep 2
done
curl -fsS "$CP_URL/health" >/dev/null 2>&1 || die "控制面 /health 180s 未就绪"
ok "控制面 /health 就绪（host:$SERVICE_PORT → 容器 ${CP_PORT}）"

# ---- 3. admin 登录 + 演练项目 + 手工资产（MAC 认领绑项目）+ 一次性令牌 ----
echo "== 3. admin 登录 / 演练项目 / 手工资产 / 一次性注册令牌 =="
ADMIN_TOKEN="$(curl -fsS -X POST "$CP_URL/api/v1/auth/login" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASS\"}" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["token"])')"
[ -n "$ADMIN_TOKEN" ] || die "admin 登录失败"
AH="Authorization: Bearer $ADMIN_TOKEN"

# 项目幂等创建：同名复用（重跑不堆积）。
PROJECT_ID="$(curl -fsS "$CP_URL/api/v1/projects?page_size=100" -H "$AH" | python3 -c '
import json,sys
d=json.load(sys.stdin)
hit=[p["id"] for p in d["data"]["list"] if p["name"]=="outage-drill"]
print(hit[0] if hit else "")')"
if [ -z "$PROJECT_ID" ]; then
    PROJECT_ID="$(curl -fsS -X POST "$CP_URL/api/v1/projects" -H "$AH" \
        -H 'Content-Type: application/json' \
        -d '{"name":"outage-drill","en_name":"outage-drill","organization":"e2e","description":"断链演练（deploy#16）"}' \
        | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["project"]["id"])')"
fi
[ -n "$PROJECT_ID" ] || die "演练项目创建失败"
ok "演练项目 id=$PROJECT_ID"

# 手工资产（agent_installed=false）落演练项目；真实 agent 同 MAC 注册时按
# 认领路径继承 project_id——未认领 agent 的 project_id=0，样本查询面查不到。
DRILL_MAC="aa:bb:cc:$(printf '%02x' $(( (RANDOM % 250) + 2 ))):$(printf '%02x' $(( (RANDOM % 250) + 2 ))):$(printf '%02x' $(( (RANDOM % 250) + 2 )))"
note "drill MAC = $DRILL_MAC"
MANUAL_ID="$(curl -fsS -X POST "$CP_URL/api/v1/projects/$PROJECT_ID/agents/import" \
    -H "$AH" -H 'Content-Type: application/json' \
    -d "{\"agents\":[{\"hostname\":\"outage-drill-node\",\"ip\":\"10.0.0.77\",\"mac\":\"$DRILL_MAC\",\"os_name\":\"linux\",\"os_family\":\"linux\",\"arch\":\"amd64\"}]}" \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["data"]["list"][0]["id"] if d["data"]["created"] else "")')"
[ -n "$MANUAL_ID" ] || die "手工资产导入失败"
ok "手工资产 id=${MANUAL_ID}（MAC=${DRILL_MAC}，待认领）"

# release 模式仅一次性令牌可注册（manage-service#2：AGENT_ONETIME_TOKEN_ONLY）。
REGISTER_TOKEN="$(curl -fsS -X POST "$CP_URL/api/v1/agent-register-tokens" \
    -H "$AH" -H 'Content-Type: application/json' \
    -d '{"description":"outage-drill","ttl_hours":2}' \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["token_value"])')"
[ -n "$REGISTER_TOKEN" ] || die "一次性注册令牌铸造失败"
ok "一次性注册令牌就绪"

# ---- 4. agent 配置 + compose overlay → 起 agent → 等注册认领 ----
echo "== 4. agent 配置（短周期 + edge 本地计划 + outbox）=="
mkdir -p "$WORK/plugin-conf" "$WORK/ebpf-sensor"
cat > "$WORK/agent-config.yaml" <<EOF
# 演练专用 agent 配置（outage-drill.sh 生成；节奏参数见脚本文件头）。
heartbeat_interval_sec: $HEARTBEAT_SEC
data_dir: /opt/manage-agent/data
plugins_conf_dir: /opt/manage-agent/plugin-conf
log: { level: info, output: stdout }
control_plane:
  enabled: true
  base_url: "http://manage-service:$CP_PORT"
  register_token: "$REGISTER_TOKEN"     # 一次性令牌：仅注册时消费
  heartbeat_interval_sec: $HEARTBEAT_SEC
  apply_repositories: false
  repo_apply_root: ""
  state_file: "/opt/manage-agent/data/http-agent-state.json"
  execute_commands: false               # 命令通道关闭（演练不执行变更类命令）
  enable_ops: true                      # ops 通道开：config_fetch（只读）走 outbox 全链
  ops_poll_interval_sec: 5
  allow_upgrade: false
  allow_restart: false
  allow_package_install: false
  allow_plugin_management: false
  enable_metrics: true                  # 主机+自监控样本 → 控制面（对账本体）
  metrics_interval_sec: $METRICS_SEC
  enable_inventory: false
  outbox:
    enable: true                        # ops 结果先落盘后回传（manage-agent#3）
    replay_interval_sec: 5
edge:
  enabled: true                         # 离线本地计划（#43）：断链窗口内照常执行落 spool
  offline_failure_threshold: 2          # 连续 2 次心跳失败判定离线 ≈ 20s
  local_plans:
    - name: host-metrics
      kind: collect_metric
      interval_sec: $PLAN_SEC
      enabled: true
      command: "uptime"
      timeout_sec: 10
persistence:
  telemetry_spool:
    replay_rate_per_sec: 20             # 恢复后补发限速（#43）
metrics:
  enabled: true
  listen: "127.0.0.1:19714"             # 仅回环；exec 同 netns 抓取
  path: "/metrics"
  host: false
EOF
cat > "$WORK/compose-agent.yaml" <<EOF
# 演练 overlay（outage-drill.sh 运行时生成）：agent 挂演练配置 + 固定 MAC
# （认领手工资产绑项目）。volume 按 compose 合并规则按挂载点覆盖，
# 不动 docker/agent-config.yaml 用户现场；ebpf 挂载点以空目录覆盖（演练
# 不加载探针），/sys 只读保留观测档语义。
services:
  manage-agent:
    mac_address: "$DRILL_MAC"
    volumes:
      - $WORK/agent-config.yaml:/opt/manage-agent/config.yaml:ro
      - $WORK/plugin-conf:/opt/manage-agent/plugin-conf:ro
      - $WORK/ebpf-sensor:/opt/manage-agent/plugins/ebpf_sensor:ro
      - /sys:/sys:ro
EOF
cp "$WORK/agent-config.yaml" "$OUT_DIR/agent-config.yaml"
cp "$WORK/compose-agent.yaml" "$OUT_DIR/compose-agent-overlay.yaml"

ca up -d manage-agent >/dev/null
AGENT_CONTAINER="$(docker ps -q \
    --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=manage-agent" | head -1)"
if [ -n "$AGENT_CONTAINER" ]; then
    AGENT_CONTAINER="$(docker inspect --format '{{.Name}}' "$AGENT_CONTAINER" | sed 's|^/||')"
fi
[ -n "$AGENT_CONTAINER" ] || die "agent 容器未起"
note "agent container = $AGENT_CONTAINER"

# 等注册 + 认领（手工资产行 id 不变、agent_installed 翻 true）。
REGISTERED=0
AGENT_ID=""
for _ in $(seq 1 40); do
    AGENT_ID="$(curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/instances?page_size=100" -H "$AH" \
        | python3 -c "
import json,sys
d=json.load(sys.stdin)
hit=[a for a in d['data']['list'] if a.get('mac','').lower()=='$DRILL_MAC' and a.get('agent_installed')]
print(hit[0]['id'] if hit else '')")" || AGENT_ID=""
    [ -n "$AGENT_ID" ] && { REGISTERED=1; break; }
    sleep 3
done
if [ "$REGISTERED" != 1 ]; then
    docker logs "$AGENT_CONTAINER" 2>&1 | tail -20 >"$OUT_DIR/agent-register-fail.log"
    die "agent 120s 内未注册认领（详见 $OUT_DIR/agent-register-fail.log）"
fi
ok "agent 注册并认领资产：agent_id=${AGENT_ID}（project=${PROJECT_ID}）"

# ---- 5. 稳定观察 + 基线（服务端行数 + agent 计数器，单批次隔离推 PPT）----
# 服务端取数（对账口径依据见文件头「对账取数端点依据」）。
# 取数失败不中止演练（部分对账优于无对账）：失败计 0 并留痕。
# count_series <from> <to> [metric] → 行数；metric 留空 = 全指标原始样本行数。
count_series() {
    local _q="agent_id=${AGENT_ID}&from=$1&to=$2"
    if [ -n "${3:-}" ]; then _q="$_q&metric=$3"; fi
    if ! curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/metrics?$_q&limit=1000000" \
        -H "$AH" 2>>"$OUT_DIR/api-errors.log" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["data"]["list"]))'; then
        echo "count_series($1,$2,${3:-all}) failed" >>"$OUT_DIR/api-errors.log"
        echo 0
    fi
}

# ---- 稳态基线 + 每周期样本总数 PPT（单批次隔离法）----
# 先等稳态（pending=0、push 计数稳定），记 T_BASE_PREV；再等下一次 push 完成，
# 记 T_BASE。该批次落库的全指标行数 = PPT（精确整数）。相比「总行数/总 push
# 数」的比值法，不受 agent 启动首批自监控源未注册齐的偏差影响。
echo "== 5. 稳定观察 ${STABLE_SEC}s → 基线 =="
sleep "$STABLE_SEC"
await_quiesce "$OUT_DIR/metrics-baseline.txt" || fail "基线期未达稳态（push 持续变化）"
A0_OK="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_metrics_push_total success)"
A0_ERR="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_metrics_push_total error)"
A0_PEND="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_metrics_push_pending)"
A0_SPOOL="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_telemetry_spool_items)"
A0_OBPEND="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_outbox_entries pending)"
A0_REPLAYED="$(msum "$OUT_DIR/metrics-baseline.txt" manage_agent_telemetry_replayed_total success)"
A0_EDGEWIN="$(mval "$OUT_DIR/metrics-baseline.txt" manage_agent_edge_offline_windows_total)"
: "${A0_OK:=0}" "${A0_ERR:=0}" "${A0_PEND:=0}" "${A0_SPOOL:=0}" "${A0_OBPEND:=0}" \
    "${A0_REPLAYED:=0}" "${A0_EDGEWIN:=0}"
note "baseline: push_ok=$A0_OK push_err=$A0_ERR pending=$A0_PEND spool=$A0_SPOOL outbox_pending=$A0_OBPEND replayed=$A0_REPLAYED edge_windows=$A0_EDGEWIN"
if [ "$A0_PEND" = "0" ] && [ "$A0_SPOOL" = "0" ] && [ "$A0_OBPEND" = "0" ]; then
    ok "基线干净：pending/spool/outbox 全 0（push=$A0_OK ok / $A0_ERR err）"
else
    fail "基线不干净：pending=$A0_PEND spool=$A0_SPOOL outbox=${A0_OBPEND}（稳定窗不足或链路抖动）"
fi

T_BASE_PREV="$(date +%s)"
PPT=""
BATCH_WAIT=0
while [ "$BATCH_WAIT" -lt 20 ]; do
    sleep 3
    BW_FILE="$OUT_DIR/metrics-baseline-batch.txt"
    snapshot_agent_metrics "$BW_FILE"
    BW_OK="$(mval "$BW_FILE" manage_agent_metrics_push_total success)"
    BW_ERR="$(mval "$BW_FILE" manage_agent_metrics_push_total error)"
    BW_OK="$(num_or "$BW_OK" 0)"
    BW_ERR="$(num_or "$BW_ERR" 0)"
    if [ $(( BW_OK + BW_ERR )) -gt $(( A0_OK + A0_ERR )) ]; then
        T_BASE="$(date +%s)"
        # 基线批次的全部样本行（metric 留空 = 全指标）= 每周期样本总数。
        PPT="$(count_series "$T_BASE_PREV" "$T_BASE")"
        A0_OK="$BW_OK"
        A0_ERR="$BW_ERR"
        note "baseline batch isolated: T_BASE_PREV=$T_BASE_PREV T_BASE=$T_BASE PPT=$PPT (push_ok=$A0_OK push_err=$A0_ERR)"
        break
    fi
    BATCH_WAIT=$(( BATCH_WAIT + 1 ))
done
# 防御：批次隔离失败路径下 T_BASE 尚未置值，下方对账取数引用它会触发
# set -u「unbound variable」无痕退出（现由 ERR trap 取证，这里补兜底）。
: "${T_BASE:=$(date +%s)}"
if [ -z "$PPT" ]; then
    PPT=0
    fail "基线批次隔离失败：60s 内未见下一次 push（采集循环停滞？）"
elif [ "$PPT" -lt 1 ]; then
    fail "每周期样本数异常（PPT=${PPT}）——批次行数为 0，对账口径失真"
else
    ok "每周期样本总数 PPT=${PPT}（单批次隔离实测）"
fi
C_BASE="$(count_series 0 "$T_BASE")"
note "baseline server rows(all, 0..$T_BASE) = $C_BASE"

# ---- 6. ops 任务（只读 config_fetch）预演练：走 outbox 直传并结算 ----
echo "== 6. ops 任务预演练（config_fetch 只读，outbox 直传结算）=="
OPS_JSON="$(curl -fsS -X POST "$CP_URL/api/v1/projects/$PROJECT_ID/ops-tasks" \
    -H "$AH" -H 'Content-Type: application/json' \
    -d "{\"action\":\"config_fetch\",\"agent_ids\":[$AGENT_ID],\"payload\":{\"paths\":[\"/etc/hostname\"]}}")"
OPS_TASK_ID="$(printf '%s' "$OPS_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["task"]["id"])')" \
    || die "ops 任务创建响应解析失败（原始响应已随 stderr 留痕）"
TARGET_ID=""
OPS_SETTLED=0
TSTATUS=""
for _ in $(seq 1 20); do
    OPS_DETAIL="$(curl -fsS "$CP_URL/api/v1/ops-tasks/$OPS_TASK_ID" -H "$AH")"
    TARGET_ID="$(printf '%s' "$OPS_DETAIL" | python3 -c '
import json,sys
d=json.load(sys.stdin)
task=d["data"]["task"]
ts=task.get("targets") or task.get("target_list") or []
print(ts[0]["id"] if ts else "")')"
    TSTATUS="$(printf '%s' "$OPS_DETAIL" | python3 -c '
import json,sys
d=json.load(sys.stdin)
task=d["data"]["task"]
ts=task.get("targets") or task.get("target_list") or []
print(ts[0].get("status","") if ts else "")')"
    if [ "$TSTATUS" = "success" ] || [ "$TSTATUS" = "failed" ]; then OPS_SETTLED=1; break; fi
    sleep 3
done
if [ "$OPS_SETTLED" = 1 ] && [ "$TSTATUS" = "success" ] && [ -n "$TARGET_ID" ]; then
    ok "ops 任务结算成功（task=$OPS_TASK_ID target=$TARGET_ID status=success）"
else
    fail "ops 任务未按预期结算（task=$OPS_TASK_ID status=${TSTATUS:-无}）"
fi
printf '%s' "$OPS_DETAIL" >"$OUT_DIR/ops-task-pre.json"
# 捕获节点实际回执（status/message/result），恢复后原样重放做幂等探针。
OPS_REPORT_BODY="$(printf '%s' "$OPS_DETAIL" | python3 -c '
import json,sys
d=json.load(sys.stdin)
task=d["data"]["task"]
ts=task.get("targets") or task.get("target_list") or []
t=ts[0]
res = t.get("result") or "{}"
if isinstance(res, (str, bytes)):
    res = json.loads(res)
print(json.dumps({"status": t.get("status"), "message": t.get("message",""),
                  "result": res}, ensure_ascii=False))')" \
    || die "ops 回执解析失败（OPS_REPORT_BODY 提取）"
AGENT_TOKEN=""
STATE_RAW=""
for _ in $(seq 1 5); do
    STATE_RAW="$(docker exec "$AGENT_CONTAINER" sh -c 'cat /opt/manage-agent/data/http-agent-state.json' 2>/dev/null || true)"
    AGENT_TOKEN="$(printf '%s' "$STATE_RAW" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("agent_token",""))' 2>/dev/null || true)"
    [ -n "$AGENT_TOKEN" ] && break
    sleep 2
done
if [ -z "$AGENT_TOKEN" ]; then
    printf '%s' "$STATE_RAW" >"$OUT_DIR/agent-state-dump.txt" 2>/dev/null || true
    die "无法从 state 文件读出 agent_token（重放探针需要；原始内容已留档 agent-state-dump.txt）"
fi

# ---- 7. 注入断链（链路断、节点活着）----
echo "== 7. 注入断链（method=${METHOD}，窗口 ${OUTAGE_SEC}s）=="
if [ "$METHOD" = "iptables" ]; then
    docker run --rm --network "container:$AGENT_CONTAINER" --cap-add NET_ADMIN \
        "$INJECTOR_IMAGE" iptables -A OUTPUT -p tcp --dport "$CP_PORT" -j DROP \
        >"$OUT_DIR/inject.log" 2>&1 || fail "iptables 注入失败（见 inject.log）"
else
    docker network disconnect "${PROJECT}_default" "$AGENT_CONTAINER" \
        >"$OUT_DIR/inject.log" 2>&1 || fail "network disconnect 失败"
fi
T_OUT_START="$(date +%s)"
# 断链生效验证：agent 视角到控制面必须不可达。
if docker exec "$AGENT_CONTAINER" wget -qO- -T 3 "http://manage-service:$CP_PORT/health" >/dev/null 2>&1; then
    fail "断链注入未生效：agent 仍可达控制面"
else
    ok "断链生效：agent → 控制面不可达（${METHOD}）"
fi

# ---- 8. 窗口内监控：agent 不崩 + 离线判定翻转 + 本地计划照常 ----
echo "== 8. 断链窗口监控（每 15s 一拍）=="
EDGE_FLIPPED_AT=""
W_PEND_MAX=0
W_SPOOL_MAX=0
W_TICKS=0
while [ "$(date +%s)" -lt "$(( T_OUT_START + OUTAGE_SEC ))" ]; do
    sleep 15
    W_TICKS=$((W_TICKS + 1))
    CONTAINER_STATE="$(docker inspect -f '{{.State.Running}}' "$AGENT_CONTAINER" 2>/dev/null || echo false)"
    if [ "$CONTAINER_STATE" != "true" ]; then
        fail "断链窗口内 agent 容器退出（链路断不应影响进程存活）"
        break
    fi
    # 进程活着的正面验证：PID 1（agent 本体）响应信号，本地指标面可抓。
    if ! docker exec "$AGENT_CONTAINER" sh -c 'kill -0 1' 2>/dev/null; then
        fail "窗口拍 ${W_TICKS}：agent 主进程无响应（可能卡死）"
    fi
    WFILE="$OUT_DIR/metrics-window-$(printf '%02d' "$W_TICKS").txt"
    snapshot_agent_metrics "$WFILE"
    PEND="$(mval "$WFILE" manage_agent_metrics_push_pending)"
    EDGE="$(mval "$WFILE" manage_agent_edge_offline)"
    SPOOLW="$(mval "$WFILE" manage_agent_telemetry_spool_items)"
    note "window tick $W_TICKS: pending=${PEND:-?} edge_offline=${EDGE:-?} spool=${SPOOLW:-?}"
    if [ "${PEND:-0}" -gt "$W_PEND_MAX" ]; then W_PEND_MAX="$PEND"; fi
    if [ "${SPOOLW:-0}" -gt "$W_SPOOL_MAX" ]; then W_SPOOL_MAX="$SPOOLW"; fi
    if [ -z "$EDGE_FLIPPED_AT" ] && [ "${EDGE:-0}" = "1" ]; then
        EDGE_FLIPPED_AT="$(date +%s)"
        ok "edge 离线判定翻转（心跳连败达阈值，offline_since=${EDGE_FLIPPED_AT}）"
    fi
done
T_OUT_END="$(date +%s)"
ACTUAL_OUTAGE=$(( T_OUT_END - T_OUT_START ))
snapshot_agent_metrics "$OUT_DIR/metrics-window-end.txt"
W_OK="$(mval "$OUT_DIR/metrics-window-end.txt" manage_agent_metrics_push_total success)"
W_ERR="$(mval "$OUT_DIR/metrics-window-end.txt" manage_agent_metrics_push_total error)"
: "${W_OK:=$A0_OK}" "${W_ERR:=$A0_ERR}"
WINDOW_PUSH_ATTEMPTS=$(( (W_OK + W_ERR) - (A0_OK + A0_ERR) ))
# pending 峰值取全窗口快照最大值（gauge 在失败时刻才置位，末拍可能滞后一个 tick）。
if [ "${W_PEND_MAX:-0}" -gt 0 ]; then P1="$W_PEND_MAX"; else P1="$(mval "$OUT_DIR/metrics-window-end.txt" manage_agent_metrics_push_pending)"; fi
S1="$W_SPOOL_MAX"
note "window end: pending_peak=$P1 spool_peak=$S1 window_push_attempts=$WINDOW_PUSH_ATTEMPTS actual_outage=${ACTUAL_OUTAGE}s"

if [ -n "$EDGE_FLIPPED_AT" ]; then
    ok "断链窗口内 agent 存活且进入离线自治（本地计划照常，spool 积压峰值=${S1}，pending 峰值=$P1 样本）"
else
    fail "断链窗口内 edge 离线判定未翻转（threshold=2、心跳=${HEARTBEAT_SEC}s，应 ≈20s 翻转）"
fi

# ---- 9. 解除断链 → 等排空（pending/spool/outbox 清零 + edge 恢复）----
echo "== 9. 解除断链 → 等排空 =="
if [ "$METHOD" = "iptables" ]; then
    docker run --rm --network "container:$AGENT_CONTAINER" --cap-add NET_ADMIN \
        "$INJECTOR_IMAGE" iptables -D OUTPUT -p tcp --dport "$CP_PORT" -j DROP \
        >>"$OUT_DIR/inject.log" 2>&1 || fail "iptables 解除失败"
else
    docker network connect "${PROJECT}_default" "$AGENT_CONTAINER" \
        >>"$OUT_DIR/inject.log" 2>&1 || fail "network reconnect 失败"
fi
T_RECOVER="$(date +%s)"
DRAINED=0
DP="?" ; DS="?" ; DO="?" ; DE="?"
for _ in $(seq 1 $(( DRAIN_TIMEOUT / 5 ))); do
    DFILE="$OUT_DIR/metrics-drain-latest.txt"
    snapshot_agent_metrics "$DFILE"
    DP="$(mval "$DFILE" manage_agent_metrics_push_pending)"
    DS="$(mval "$DFILE" manage_agent_telemetry_spool_items)"
    DO="$(mval "$DFILE" manage_agent_outbox_entries pending)"
    DE="$(mval "$DFILE" manage_agent_edge_offline)"
    if [ "${DP:-1}" = "0" ] && [ "${DS:-1}" = "0" ] && [ "${DO:-1}" = "0" ] && [ "${DE:-1}" = "0" ]; then
        DRAINED=1
        T_DRAIN="$(date +%s)"
        break
    fi
    sleep 5
done
if [ "$DRAINED" = 1 ]; then
    DRAIN_SEC=$(( T_DRAIN - T_RECOVER ))
    ok "排空完成：pending/spool/outbox 清零 + edge 恢复在线（耗时 ${DRAIN_SEC}s）"
else
    DRAIN_SEC=-1
    T_DRAIN="$(date +%s)"
    fail "${DRAIN_TIMEOUT}s 内未排空（pending=${DP:-?} spool=${DS:-?} outbox=${DO:-?} edge=${DE:-?}）"
fi

# 排空后再等一个稳态：恢复后首批合并补发必须已落库，且计数器不再变化——
# 此时「服务端行数」与「节点 push 尝试数」才严格对齐（await_quiesce 兜住
# 抓样竞态）。对账终点 = 稳态时刻。
await_quiesce "$OUT_DIR/metrics-final.txt" || fail "恢复后未达稳态（push 持续变化）"
A2_OK="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_metrics_push_total success)"
A2_ERR="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_metrics_push_total error)"
A2_REPLAYED_OK="$(msum "$OUT_DIR/metrics-final.txt" manage_agent_telemetry_replayed_total success)"
A2_REPLAYED_FAIL="$(msum "$OUT_DIR/metrics-final.txt" manage_agent_telemetry_replayed_total failed)"
A2_OBREPLAY_OK="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_outbox_replay_total success)"
A2_OBREPLAY_FAIL="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_outbox_replay_total failed)"
A2_OBACKED="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_outbox_entries acked)"
A2_SPOOL="$(mval "$OUT_DIR/metrics-final.txt" manage_agent_telemetry_spool_items)"
: "${A2_OK:=$W_OK}" "${A2_ERR:=$W_ERR}" "${A2_REPLAYED_OK:=$A0_REPLAYED}" "${A2_REPLAYED_FAIL:=0}" \
    "${A2_OBREPLAY_OK:=0}" "${A2_OBREPLAY_FAIL:=0}" "${A2_OBACKED:=0}" "${A2_SPOOL:=0}"
REPLAYED=$(( A2_REPLAYED_OK - A0_REPLAYED ))
T_END="$(date +%s)"
C_END="$(count_series 0 "$T_END")"
note "final: push_ok=$A2_OK push_err=$A2_ERR spool_items=$A2_SPOOL replayed_ok=$A2_REPLAYED_OK (+$REPLAYED) outbox_acked=$A2_OBACKED rows=$C_END"

# ---- 10. 对账（验收本体：不丢 / 不重 / observed_at 保真）----
echo "== 10. 对账 =="
TICKS_TOTAL=$(( (A2_OK + A2_ERR) - (A0_OK + A0_ERR) ))
SERVER_DELTA=$(( C_END - C_BASE ))
CPU_ROWS="$(count_series $(( T_BASE + 1 )) "$T_END" cpu_usage)"
PPT_EXPECTED=$(( TICKS_TOTAL * PPT ))

echo "   节点发射（tick 数）: ${TICKS_TOTAL}（push 尝试 success+error 增量）"
echo "   服务端收到：cpu_usage 行 ${CPU_ROWS}（期望 ${TICKS_TOTAL}，1 tick = 1 行）"
if [ "$CPU_ROWS" -eq "$TICKS_TOTAL" ] && [ "$CPU_ROWS" -gt 0 ]; then
    ok "不丢（主方程）：cpu_usage 行数 == tick 数（$CPU_ROWS == ${TICKS_TOTAL}），每 tick 恰一条、全量落库"
else
    fail "不丢对账失败：cpu_usage rows=$CPU_ROWS vs ticks_total=$TICKS_TOTAL"
fi
echo "   服务端收到（全指标行增量）: ${SERVER_DELTA}（期望 $PPT_EXPECTED = $TICKS_TOTAL × PPT ${PPT}）"
if [ "$SERVER_DELTA" -eq "$PPT_EXPECTED" ] && [ "$SERVER_DELTA" -gt 0 ]; then
    ok "不丢（全量口径）：全指标样本行增量 == tick 数 × 每周期样本数（$SERVER_DELTA == ${PPT_EXPECTED}）"
else
    fail "不丢（全量口径）失败：server_delta=$SERVER_DELTA vs ${PPT_EXPECTED}（PPT=${PPT}，自监控样本集可能在运行期变化）"
fi

# 窗口内 tick 数：节点侧 = pending 峰值 / PPT；服务端 = 窗口 ts 区间行数。
# 容差 3：节点峰值是 15s 一拍的采样最大值，末拍与窗口结束之间采集的 tick
# 不进峰值却在服务端 ts 区间内（run4 实证差 2）；上界 = 全程 tick 数。
if [ "$PPT" -gt 0 ]; then WINDOW_TICKS_NODE=$(( P1 / PPT )); else WINDOW_TICKS_NODE=-1; fi
WINDOW_TICKS_SERVER="$(count_series "$T_OUT_START" "$T_OUT_END" cpu_usage)"
echo "   窗口内发射：节点侧 pending 峰值 ${P1}（≈$WINDOW_TICKS_NODE tick）/ 服务端窗口行数 $WINDOW_TICKS_SERVER"
if [ "$WINDOW_TICKS_NODE" -ge 0 ] \
    && [ "$WINDOW_TICKS_SERVER" -ge "$WINDOW_TICKS_NODE" ] \
    && [ "$WINDOW_TICKS_SERVER" -le "$TICKS_TOTAL" ] \
    && [ $(( WINDOW_TICKS_SERVER - WINDOW_TICKS_NODE )) -le 3 ]; then
    ok "窗口对账：断链窗口 $WINDOW_TICKS_NODE~$WINDOW_TICKS_SERVER 个 tick 的样本全量到达（spool 峰值 $S1 → 补发 ${REPLAYED}，失败 ${A2_REPLAYED_FAIL}）"
else
    fail "窗口对账失败：node=$WINDOW_TICKS_NODE vs server=${WINDOW_TICKS_SERVER}（pending 峰值 $P1 / PPT ${PPT}）"
fi
if [ "$S1" = "0" ] || { [ "$REPLAYED" -ge "$S1" ] && [ "$A2_SPOOL" = "0" ]; }; then
    ok "spool 补发全量：积压峰值 $S1 → 补发 ${REPLAYED}（排空后 spool=${A2_SPOOL}）"
else
    fail "spool 补发不全：积压峰值 $S1 仅补发 ${REPLAYED}（排空后 spool=${A2_SPOOL}）"
fi

# observed_at 保真：窗口 ts 区间样本的节点时间戳必然 < T_RECOVER。
MAX_TS=0
if [ "${WINDOW_TICKS_SERVER:-0}" -gt 0 ]; then
    # ts 服务端返回 ISO8601 字符串（如 2026-12-15T19:40:26Z）——转 epoch 后
    # 才能与 T_RECOVER（date +%s）比较（首跑曾按整数直接比较致保真误判）。
    MAX_TS="$(curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/metrics?agent_id=$AGENT_ID&metric=cpu_usage&from=$T_OUT_START&to=$T_OUT_END&limit=1000000" \
        -H "$AH" 2>>"$OUT_DIR/api-errors.log" \
        | python3 -c '
import json,sys,datetime
rows=json.load(sys.stdin)["data"]["list"]
def ep(v):
    return int(datetime.datetime.fromisoformat(str(v).replace("Z","+00:00")).timestamp())
print(max(ep(r["ts"]) for r in rows) if rows else 0)' || echo 0)"
fi
# 秒级粒度：末个窗口 tick 可能与恢复同秒采集（run4 实证相等），判据取 <=。
if [ "${MAX_TS:-0}" -gt 0 ] && [ "$MAX_TS" -le "$T_RECOVER" ]; then
    ok "observed_at 保真：窗口内样本节点时间戳 max=$MAX_TS <= 恢复时刻 ${T_RECOVER}（补发不改事实时间）"
else
    fail "observed_at 保真失败：max_ts=${MAX_TS}（需 >0 且 <= ${T_RECOVER}）"
fi

# 不重（样本层）：cpu_usage 无重复 ts 分组。
DUP_TS="$(curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/metrics?agent_id=$AGENT_ID&metric=cpu_usage&from=$T_BASE&to=$T_END&limit=1000000" \
    -H "$AH" 2>>"$OUT_DIR/api-errors.log" | python3 -c '
import json,sys,collections
rows=json.load(sys.stdin)["data"]["list"]
c=collections.Counter(r["ts"] for r in rows)
print(sum(1 for v in c.values() if v > 1))' || echo 0)"
if [ "${DUP_TS:-1}" = "0" ]; then
    ok "不重（样本层）：[$T_BASE,$T_END] cpu_usage 无重复 ts 分组"
else
    fail "不重（样本层）失败：$DUP_TS 个重复 ts 分组"
fi

# 不重（任务层）：把节点回执原样重放（模拟「服务端已收、节点没收到 ack」的
# 补发重复——outbox 重试语义），断言服务端单行幂等覆盖结算。
echo "   ops 重复回报探针：原样重放节点回执 → 服务端必须仍只有一行结算且 status/result 不变"
REPLAY_CODE=0
curl -fsS -X POST "$CP_URL/api/v1/agents/$AGENT_ID/ops-tasks/$TARGET_ID/result" \
    -H "X-Agent-Token: $AGENT_TOKEN" -H 'Content-Type: application/json' \
    -d "$OPS_REPORT_BODY" >"$OUT_DIR/ops-replay-response.json" 2>&1 || REPLAY_CODE=1
POST_DETAIL="$(curl -fsS "$CP_URL/api/v1/ops-tasks/$OPS_TASK_ID" -H "$AH")"
printf '%s' "$POST_DETAIL" >"$OUT_DIR/ops-task-post.json"
PROBE_OK="$(python3 - "$OUT_DIR/ops-task-pre.json" "$OUT_DIR/ops-task-post.json" <<'PYEOF'
import json, sys
def target(path):
    task = json.load(open(path))["data"]["task"]
    ts = task.get("targets") or task.get("target_list") or []
    return ts[0]
def norm_res(v):
    # result 契约既有 JSON 字符串也有已解析对象两种形态（服务端序列化差异），
    # 统一规范化后再比（首跑曾对 dict 直接 json.loads 致 TypeError）。
    if isinstance(v, (str, bytes)):
        return json.dumps(json.loads(v or "{}"), sort_keys=True)
    return json.dumps(v or {}, sort_keys=True)
pre, post = target(sys.argv[1]), target(sys.argv[2])
pre_res = norm_res(pre.get("result"))
post_res = norm_res(post.get("result"))
print("yes" if (pre.get("status") == post.get("status") == "success"
              and pre_res == post_res) else "no")
PYEOF
)"
if [ "$REPLAY_CODE" = "0" ] && [ "$PROBE_OK" = "yes" ]; then
    ok "不重（任务层）：重复回报被单行幂等覆盖结算（status/result 不变，无第二次副作用）"
    DEDUP_HITS=1
else
    fail "不重（任务层）探针失败：replay_code=$REPLAY_CODE settle_same=$PROBE_OK"
    DEDUP_HITS=0
fi

# 心跳 edge 块服务端可见性（manage-agent#43 契约：窗口起止随心跳上报）。
RUNTIME_JSON="$(curl -fsS "$CP_URL/api/v1/agents/$AGENT_ID/runtime-status" -H "$AH" 2>/dev/null || true)"
printf '%s' "$RUNTIME_JSON" >"$OUT_DIR/runtime-status.json"
WSTART=0
WENDV=0
RUNTIME_HAS_EDGE="false"
if [ -n "$RUNTIME_JSON" ]; then
    RUNTIME_HAS_EDGE="$(printf '%s' "$RUNTIME_JSON" | grep -c '"edge"' || true)"
    [ "${RUNTIME_HAS_EDGE:-0}" -gt 0 ] && RUNTIME_HAS_EDGE="true" || RUNTIME_HAS_EDGE="false"
fi
if [ "$RUNTIME_HAS_EDGE" = "true" ]; then
    WSTART="$(printf '%s' "$RUNTIME_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"].get("edge",{}).get("last_window_start",0))')"
    WENDV="$(printf '%s' "$RUNTIME_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"].get("edge",{}).get("last_window_end",0))')"
    if [ "${WSTART:-0}" -ge $(( T_OUT_START - 5 )) ] && [ "${WENDV:-0}" -gt 0 ] \
        && [ "${WENDV:-0}" -le $(( T_RECOVER + 30 )) ]; then
        ok "心跳 edge 块服务端可见且窗口起止吻合（$WSTART ~ ${WENDV}；实际注入 $T_OUT_START / 恢复 ${T_RECOVER}）"
    else
        fail "edge 块窗口起止与实际断链不吻合（block: $WSTART ~ $WENDV; actual: $T_OUT_START ~ ${T_RECOVER}）"
    fi
else
    fail "runtime-status 无 edge 块（服务端契约缺失或心跳块未上报）"
fi

# ---- 11. 汇总 + 归档 ----
echo "== 11. drill-summary.json + 日志归档 =="
# 汇总前数值归一化：任何中途读空/读非数字的计数以 -1 落档（区分 0 与「没读到」）。
DO="$(num_or "$DO" -1)"
DP="$(num_or "$DP" -1)"
DS="$(num_or "$DS" -1)"
DE="$(num_or "$DE" -1)"
P1="$(num_or "$P1" -1)"
S1="$(num_or "$S1" -1)"
DEDUP_HITS="$(num_or "${DEDUP_HITS:-0}" 0)"
WSTART="$(num_or "${WSTART:-0}" 0)"
WENDV="$(num_or "${WENDV:-0}" 0)"
EDGE_FLIPPED_AT="$(num_or "${EDGE_FLIPPED_AT:-0}" 0)"
docker logs "$AGENT_CONTAINER" >"$OUT_DIR/agent.log" 2>&1 || true
cc logs manage-service >"$OUT_DIR/service.log" 2>&1 || true
# .env 落档前脱敏（随机密钥不留档）。
sed -e 's/^AUTH_JWT_SECRET=.*/AUTH_JWT_SECRET=<redacted>/' \
    -e 's/^ADMIN_INITIAL_PASSWORD=.*/ADMIN_INITIAL_PASSWORD=<redacted>/' \
    "$WORK/.env" >"$OUT_DIR/env-used.txt"

python3 - "$OUT_DIR/drill-summary.json" "$FAILURES" <<PYEOF
import json, sys
summary = {
  "issue": "tuxbuddy/deploy#16",
  "window_mode": "$WINDOW",
  "requested_outage_sec": $OUTAGE_SEC,
  "actual_outage_sec": $ACTUAL_OUTAGE,
  "inject_method": "$METHOD",
  "agent_id": $AGENT_ID,
  "project_id": $PROJECT_ID,
  "timeline": {
    "t_base": $T_BASE, "t_out_start": $T_OUT_START, "t_out_end": $T_OUT_END,
    "t_recover": $T_RECOVER, "t_drained": $T_DRAIN, "t_end": $T_END,
    "drain_sec": $DRAIN_SEC
  },
  "emitted": {
    "ticks_total": $TICKS_TOTAL,
    "window_push_attempts": $WINDOW_PUSH_ATTEMPTS,
    "window_ticks_node_pending": $WINDOW_TICKS_NODE,
    "window_ticks_server": ${WINDOW_TICKS_SERVER:-0},
    "pending_peak_samples": $P1,
    "per_tick_samples": $PPT
  },
    "replayed": {
    "spool_backlog_peak": $S1,
    "spool_replayed": $REPLAYED,
    "spool_replayed_failed": ${A2_REPLAYED_FAIL:-0},
    "outbox_replay_total": ${A2_OBREPLAY_OK:-0},
    "outbox_acked": ${A2_OBACKED:-0},
    "outbox_pending_after": $DO
  },
  "reconcile_no_loss": {
    "cpu_usage_rows_in_span": $CPU_ROWS,
    "cpu_usage_expected_ticks": $TICKS_TOTAL,
    "match_primary": ($CPU_ROWS == $TICKS_TOTAL and $CPU_ROWS > 0),
    "server_rows_all_base": $C_BASE,
    "server_rows_all_end": $C_END,
    "server_rows_all_delta": $SERVER_DELTA,
    "expected_all_delta": $PPT_EXPECTED,
    "match_all_metrics": ($SERVER_DELTA == $PPT_EXPECTED and $SERVER_DELTA > 0),
    "per_tick_samples": $PPT
  },
  "reconcile_no_dup": {
    "dup_ts_groups_cpu_usage": ${DUP_TS:--1},
    "ops_task_id": $OPS_TASK_ID,
    "ops_target_id": ${TARGET_ID:-0},
    "ops_replay_report_code": $REPLAY_CODE,
    "ops_settlement_idempotent": "$PROBE_OK",
    "dedup_hits": ${DEDUP_HITS:-0},
    "note": "样本层无重复 ts 分组（iptables DROP 注入不产生服务端已收而节点未确认的窗口，重复投递路径未触发，故样本层去重命中为 0）；任务层以显式重放探针（等价 outbox 丢失 ack 重试）验证服务端按 target 单行幂等覆盖结算，无第二次副作用；attempt/fencing 三元组去重由节点侧 outbox 承担，当前控制面回报契约未消费该字段"
  },
  "observed_at_fidelity": {
    "max_window_ts": ${MAX_TS:-0},
    "t_recover": $T_RECOVER,
    "match": (${MAX_TS:-0} > 0 and ${MAX_TS:-0} <= $T_RECOVER)
  },
  "edge_block": {
    "offline_flipped_at": ${EDGE_FLIPPED_AT:-0},
    "last_window_start": ${WSTART:-0},
    "last_window_end": ${WENDV:-0},
    "server_visible": ("${RUNTIME_HAS_EDGE}" == "true")
  },
  "artifacts_dir": "$OUT_DIR"
}
summary["failures"] = int(sys.argv[2])
summary["verdict"] = "PASS" if summary["failures"] == 0 else "FAIL"
with open(sys.argv[1], "w") as f:
    json.dump(summary, f, ensure_ascii=False, indent=2)
print("summary ->", sys.argv[1])
PYEOF

if [ "$FAILURES" -gt 0 ]; then
    if [ "$KEEP" = 1 ]; then
        echo "== 断链演练失败：$FAILURES 项（现场 ${OUT_DIR}，栈已保留）=="
    else
        echo "== 断链演练失败：$FAILURES 项（现场 ${OUT_DIR}，栈已清理）=="
    fi
    exit 1
fi
echo "== 断链演练通过（$WINDOW 档对账：不丢 cpu_usage $CPU_ROWS==$TICKS_TOTAL 全量 $SERVER_DELTA==$PPT_EXPECTED / 不重 dup=$DUP_TS dedup_hits=$DEDUP_HITS / 保真 max_ts=$MAX_TS < ${T_RECOVER}）=="
echo "== 留档：$OUT_DIR/drill-summary.json =="
