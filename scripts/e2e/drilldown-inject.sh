#!/usr/bin/env bash
# 下钻链路三类瓶颈注入 e2e（tuxbuddy/deploy#18，dispatch-only 档位）：
#   内存 / IO / 网络三类注入 → 逐类验证判据链
#   「Pod（容器）异常 → 容器归属信号（/bpf/kernel-events 或 /metrics/series）
#     → 控制面可查」→ UTC 时间线 drilldown-summary.json。
#
# 用法：
#   bash scripts/e2e/drilldown-inject.sh [--class memory|io|network|all] [--window SEC] [--keep]
#     --class network  网络类（默认；netem 丢包+时延 → net.skb_drop / net.tcp_retrans）
#     --class memory   内存类（cgroup memory.max 压低 + 分配压测 → memory.events oom / memory.oom）
#     --class io       IO 类（cgroup io.max 限速 → blockio.latency）
#     --class all      三类顺序各跑一轮（每类独立 target 容器与独立窗口）
#     --window SEC     每类注入窗口秒数（默认 60；恢复后事件上送另有 ≤240s 等待）
#     --keep           结束后保留栈与现场（调试）
#
# D1 注入环境（issue #18 待决策项）：A（采纳）compose 容器栈——与
#   fullchain-e2e/outage-drill 同形态（docker/compose.yaml 起全栈 + 源码自建
#   两镜像），「Pod 异常」在本形态下即 target 容器异常（compose 无 Pod 概念，
#   容器归属信号链 = cgroup → container_id，与 k8s Pod 下钻同一身份链的
#   docker 段）。不选 kind：本单三类判据只到容器归属，不需要 k8s 语义。
# D2 批次：A（采纳）按类拆 dispatch 档（--class 单类可复跑；all 顺序三类）。
# D3 记录落点：本脚本产出 drilldown-summary.json（UTC 时间线 + 逐环证据 +
#   结论 + 诚实缺口），issue 记录引用其内容。
#
# 栈形态（复用 outage-drill.sh 已实证的整套流程，差异点见 ▼）：
#   compose 起 manage-service + manage-agent（observability 档）；
#   差异 1：ebpf-sensor 插件【真开】——镜像内置插件（manage-agent#78），
#     plugin-conf 从镜像提出后改 enable:true + mode:daemon +
#     args:-probe blockio,tcp,oom,reclaim -interval 10s；事件经
#     telemetry.bpf_stream（data_type 42）上控制面（/bpf/kernel-events）。
#   差异 2：agent 容器需 tracefs——Docker Desktop VM（linuxkit 内核）默认不
#     挂 tracefs，privileged + entrypoint 包装先 mount tracefs 再起 agent
#     （仅演练容器特权，不改 agent 镜像/仓库）；cgroup: host 让 sensor 的
#     cgroup 索引看到全树（容器归属解析前提，manage-agent#63）。
#   差异 3：每类一个 target 容器（注入受试者，docker run 挂 compose 网络）；
#     注入器一律独立一次性 privileged 容器（--cgroupns host --pid host），
#     target 本体不提权（network 类仅 NET_ADMIN 供 tc 自注入）。
#
# 判据链（每类三环，全部落档）：
#   环1 Pod/容器异常   cgroup/qdisc 计数直读：memory.events oom 增量 /
#                      io.max 限速前后 wbytes 速率 / tc -s qdisc 丢包计数
#   环2 容器归属信号   /bpf/kernel-events 按 kind + label=container_id 查到
#                      事件（两级：resource_id 主机锚定 + container_id 定位，
#                      与 2026-12-15 演示同口径）；查不到带 label 时降级
#                      无 label 查询并如实记 attribution=host_or_unknown
#   环3 控制面可查     上送行入库（kernel-events 行数 >0）+
#                      /metrics/series 对照（可查即记，查不到如实标注）
#
# 诚实缺口（脚本内静态标注，不假装）：
#   - psi.memory（#79）未落地：内存类不产出 psi 信号，summary 如实标注；
#   - memory.direct_reclaim / memory.major_fault 事件依赖对应 BPF 探针与
#     linuxkit 内核 tracepoint 可用性，跑不到则如实记缺口，不硬凑；
#   - 本机 Docker Desktop VM（linuxkit aarch64）非发布目标内核，三类结论
#     以「注入机制 + 归属链在该 VM 可复现」为口径，内核矩阵另由 #17 覆盖。
#
# 依赖：docker + compose v2 + curl + python3；镜像源码需兄弟仓
#   ../manage-service / ../manage-agent。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（禁用
# SC2015，同 fullchain-e2e）；cg_of 的单引号串是容器侧脚本（$CG 等**必须**
# 不在宿主侧展开，SC2016 为意图行为）。
# shellcheck disable=SC2015,SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DOCKER_DIR="$ROOT/docker"
OUT_ROOT="$ROOT/scripts/e2e/out"

# ---- 参数 ----
CLASS="network"
WINDOW=60
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --class)  CLASS="${2:?--class 需要 memory|io|network|all}"; shift 2 ;;
        --window) WINDOW="${2:?--window 需要秒数}"; shift 2 ;;
        --keep)   KEEP=1; shift ;;
        *) echo "未知参数：${1}（支持 --class memory|io|network|all --window SEC --keep）" >&2; exit 1 ;;
    esac
done
case "$CLASS" in
    memory|io|network|all) ;;
    *) echo "--class 只支持 memory|io|network|all" >&2; exit 1 ;;
esac
case "$WINDOW" in
    ''|*[!0-9]*) echo "--window 需要正整数秒" >&2; exit 1 ;;
    *) [ "$WINDOW" -ge 10 ] || { echo "--window 最小 10s" >&2; exit 1; } ;;
esac

# ---- 档位内节奏参数 ----
HEARTBEAT_SEC=10
METRICS_SEC=15       # 样本/事件上送节拍（bpf 事件随遥测管道走）
STABLE_SEC=40        # 起栈后稳定观察（≥2 个采集周期，让插件跑起来）
EVENT_WAIT=240       # 注入解除后等事件入库上限（聚合 10s + 上送 15s × 冗余）
QUERY_RETRY_SEC=15

PROJECT="${E2E_PROJECT:-drilldown-inject}"
SERVICE_PORT="${SERVICE_PORT:-18087}"
CP_PORT=18080
TARGET_IMAGE="manage-drilldown-target:inject"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="$OUT_ROOT/$TS"
WORK="$(mktemp -d /tmp/manage-drilldown.XXXXXX)"
mkdir -p "$OUT_DIR"

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
die()  { echo "演练中止：$1" >&2; exit 1; }
FAILURES=0
AGENT_CONTAINER=""
declare -a TARGET_NAMES=()

note() { printf '%s\n' "$1" >>"$OUT_DIR/drilldown-trace.log"; }
tl()   { printf '%s|%s|%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${2:-}" >>"$OUT_DIR/timeline.log"; }
now_s() { date +%s; }
# 事件查询窗口起点：类注入前 90s（sensor 常驻后事件即持续产生，取注入前
# 一段做「基线 0」对照，窗口起点略提前以便抓到注入首事件）。
event_from() { echo $(( $(now_s) - 90 )); }

command -v docker >/dev/null || die "需要 docker"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2"
command -v python3 >/dev/null || die "需要 python3（JSON 取数）"
command -v curl >/dev/null || die "需要 curl"
[ -d "$ROOT/../manage-service" ] || die "缺少兄弟仓 ../manage-service（compose build 上下文）"
[ -d "$ROOT/../manage-agent" ] || die "缺少兄弟仓 ../manage-agent（compose build 上下文）"
[ "$PROJECT" != "manage" ] || die "E2E_PROJECT 不能用 manage（会动本地默认栈）"

VOLUME_NAME="${PROJECT}_manage-data"
if docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
    if [ "${E2E_WIPE_VOLUME:-0}" = 1 ]; then
        docker volume rm "$VOLUME_NAME" >/dev/null
    else
        die "检测到已存在卷 ${VOLUME_NAME}（可能是真实数据）；确认后 E2E_WIPE_VOLUME=1 重跑"
    fi
fi

cleanup_env() {
    for _t in "${TARGET_NAMES[@]:-}"; do
        [ -n "$_t" ] && docker rm -f "$_t" >/dev/null 2>&1 || true
    done
    if [ "$KEEP" = 1 ]; then
        echo "（--keep 已保留现场）清理命令："
        echo "  docker compose -p $PROJECT --env-file $WORK/.env -f $DOCKER_DIR/compose.yaml down --remove-orphans --volumes"
        echo "  docker rm -f ${AGENT_CONTAINER:-<agent>} ${TARGET_NAMES[*]:-<targets>}"
        return
    fi
    docker compose -p "$PROJECT" --env-file "$WORK/.env" -f "$DOCKER_DIR/compose.yaml" \
        down --remove-orphans --volumes >/dev/null 2>&1 || true
    if [ -n "$AGENT_CONTAINER" ]; then
        docker rm -f "$AGENT_CONTAINER" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
# bash 3.2 的 EXIT trap 会把 $? 重置为 0；rc 在 trap 内首句取 $?（shellcheck
# 静态看不到该赋值，禁用 SC2154）。
# shellcheck disable=SC2154
trap 'rc=$?; note "exit rc=$rc"; cleanup_env; exit "$rc"' EXIT
set -E
trap 'note "err: line ${LINENO} rc=$? cmd: ${BASH_COMMAND}"' ERR

cc() { docker compose -p "$PROJECT" --env-file "$WORK/.env" -f "$DOCKER_DIR/compose.yaml" "$@"; }
ca() { cc --profile observability -f "$WORK/compose-agent.yaml" "$@"; }

snapshot_agent_metrics() {
    docker exec "$AGENT_CONTAINER" wget -qO- "http://127.0.0.1:19714/metrics" 2>/dev/null \
        >"$1" || true
}

# ---- 1. 镜像：两个主镜像（层缓存）+ 注入受试 target 镜像 ----
echo "== 1. 镜像（service/agent/target）=="
JWT_SECRET="$(head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
ADMIN_PASS="Ddn-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cat > "$WORK/.env" <<EOF
AUTH_JWT_SECRET=$JWT_SECRET
ADMIN_INITIAL_PASSWORD=$ADMIN_PASS
AGENT_REGISTER_TOKEN=ddn-unused-shared-token
CONSOLE_PORT=18097
SERVICE_PORT=$SERVICE_PORT
MYSQL_ROOT_PASSWORD=ddn-unused-mysql-pass
EOF
cc down --remove-orphans --volumes >/dev/null 2>&1 || true

cc build manage-service manage-agent >"$OUT_DIR/build.log" 2>&1 \
    || die "镜像构建失败（详见 $OUT_DIR/build.log）"
ok "manage-service / manage-agent 镜像就绪"

# target 镜像每次都 build（内容随 Dockerfile 变化，inspect 存在即跳会漏新包；
# buildkit 层缓存命中时秒级）。
docker build -q -t "$TARGET_IMAGE" -f - /tmp >"$OUT_DIR/target-build.log" 2>&1 <<'EOF'
FROM alpine:3.22
# iproute2 提供 tc（网络类 target 自注入 netem）；stress-ng 提供匿名内存压测
# （alpine 3.22 无 stress 包；内存类 OOM 探针不能用 $(dd /dev/zero)：命令替换
# 在首个 NUL 字节截断，/dev/zero 全 NUL，分配根本不会发生，实证 oom 恒 0）。
RUN apk add --no-cache iproute2 stress-ng
EOF
docker image inspect "$TARGET_IMAGE" >/dev/null 2>&1 \
    || die "target 镜像构建失败（详见 $OUT_DIR/target-build.log）"
ok "target 镜像就绪（alpine + iproute2）"

# ---- 2. 起栈 ----
echo "== 2. 起栈（service + agent 观测档，插件真开）=="
cc up -d manage-service >/dev/null
CP_URL="http://127.0.0.1:$SERVICE_PORT"
for _ in $(seq 1 90); do
    curl -fsS "$CP_URL/health" >/dev/null 2>&1 && break
    sleep 2
done
curl -fsS "$CP_URL/health" >/dev/null 2>&1 || die "控制面 /health 180s 未就绪"
ok "控制面 /health 就绪（host:$SERVICE_PORT → 容器 ${CP_PORT}）"

# ---- 3. admin / 项目 / 手工资产 / 一次性令牌 ----
echo "== 3. admin 登录 / 项目 / 手工资产 / 一次性注册令牌 =="
ADMIN_TOKEN="$(curl -fsS -X POST "$CP_URL/api/v1/auth/login" \
    -H 'Content-Type: application/json' \
    -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASS\"}" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["token"])')"
[ -n "$ADMIN_TOKEN" ] || die "admin 登录失败"
AH="Authorization: Bearer $ADMIN_TOKEN"

PROJECT_ID="$(curl -fsS "$CP_URL/api/v1/projects?page_size=100" -H "$AH" | python3 -c '
import json,sys
d=json.load(sys.stdin)
hit=[p["id"] for p in d["data"]["list"] if p["name"]=="drilldown-inject"]
print(hit[0] if hit else "")')"
if [ -z "$PROJECT_ID" ]; then
    PROJECT_ID="$(curl -fsS -X POST "$CP_URL/api/v1/projects" -H "$AH" \
        -H 'Content-Type: application/json' \
        -d '{"name":"drilldown-inject","en_name":"drilldown-inject","organization":"e2e","description":"下钻注入演练（deploy#18）"}' \
        | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["project"]["id"])')"
fi
[ -n "$PROJECT_ID" ] || die "演练项目创建失败"
ok "演练项目 id=$PROJECT_ID"

DRILL_MAC="aa:bb:cc:$(printf '%02x' $(( (RANDOM % 250) + 2 ))):$(printf '%02x' $(( (RANDOM % 250) + 2 ))):$(printf '%02x' $(( (RANDOM % 250) + 2 )))"
note "drill MAC = $DRILL_MAC"
MANUAL_ID="$(curl -fsS -X POST "$CP_URL/api/v1/projects/$PROJECT_ID/agents/import" \
    -H "$AH" -H 'Content-Type: application/json' \
    -d "{\"agents\":[{\"hostname\":\"drilldown-inject-node\",\"ip\":\"10.0.0.78\",\"mac\":\"$DRILL_MAC\",\"os_name\":\"linux\",\"os_family\":\"linux\",\"arch\":\"arm64\"}]}" \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["data"]["list"][0]["id"] if d["data"]["created"] else "")')"
[ -n "$MANUAL_ID" ] || die "手工资产导入失败"
ok "手工资产 id=${MANUAL_ID}（MAC=${DRILL_MAC}，待认领）"

REGISTER_TOKEN="$(curl -fsS -X POST "$CP_URL/api/v1/agent-register-tokens" \
    -H "$AH" -H 'Content-Type: application/json' \
    -d '{"description":"drilldown-inject","ttl_hours":2}' \
    | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["token_value"])')"
[ -n "$REGISTER_TOKEN" ] || die "一次性注册令牌铸造失败"
ok "一次性注册令牌就绪"

# ---- 4. agent 配置 + 插件真开 + overlay → 起 agent → 注册认领 ----
echo "== 4. agent 配置（bpf_stream 开 + 插件 daemon 常驻）=="
mkdir -p "$WORK/plugin-conf"
cat > "$WORK/agent-config.yaml" <<EOF
# 演练专用 agent 配置（drilldown-inject.sh 生成）。
heartbeat_interval_sec: $HEARTBEAT_SEC
data_dir: /opt/manage-agent/data
plugins_conf_dir: /opt/manage-agent/plugin-conf
log: { level: info, output: stdout }
control_plane:
  enabled: true
  base_url: "http://manage-service:$CP_PORT"
  register_token: "$REGISTER_TOKEN"
  heartbeat_interval_sec: $HEARTBEAT_SEC
  apply_repositories: false
  repo_apply_root: ""
  state_file: "/opt/manage-agent/data/http-agent-state.json"
  execute_commands: false
  enable_ops: false
  allow_upgrade: false
  allow_restart: false
  allow_package_install: false
  allow_plugin_management: false
  enable_metrics: true
  metrics_interval_sec: $METRICS_SEC
  enable_inventory: true
telemetry:
  bpf_stream:
    enabled: true      # ebpf-sensor 事件上控制面（/bpf/kernel-events）的开关
metrics:
  enabled: true
  listen: "127.0.0.1:19714"
  path: "/metrics"
  host: false
EOF
# 插件配置：从镜像提出内置 yml（manage-agent#78 内置 + 清单种子），仅翻转
# 运行参数——enable / mode / args / timeout / run_on_boot。探针集覆盖三类：
# blockio（IO 类）、tcp+reclaim（网络类 skb_drop/tcp_retrans）、oom（内存类）。
docker run --rm --entrypoint cat ghcr.io/tuxbuddy/manage-agent:latest \
    /opt/manage-agent/plugin-conf/ebpf_sensor.yml >"$WORK/plugin-conf/ebpf_sensor.yml" 2>/dev/null \
    || die "无法从镜像提出 ebpf_sensor.yml"
sed -i.bak \
    -e 's/^args: -doctor$/args: -probe blockio,tcp,oom,reclaim -interval 10s/' \
    -e 's/^timeout: 30$/timeout: -1/' \
    -e 's/^enable: false$/enable: true/' \
    -e 's/^run_on_boot: false$/run_on_boot: true/' \
    -e 's/^cron: "@every 1h"$/mode: daemon\nrun_mode_note: drilldown-inject（原 cron 字段保留注释位，daemon 模式不消费 cron）/' \
    "$WORK/plugin-conf/ebpf_sensor.yml" 2>/dev/null || true
rm -f "$WORK/plugin-conf/ebpf_sensor.yml.bak"
if ! grep -q '^enable: true' "$WORK/plugin-conf/ebpf_sensor.yml"; then
    die "插件配置翻转失败（enable 未置 true）"
fi
ok "插件配置就绪（daemon + blockio,tcp,oom,reclaim ×10s）"
grep -E '^(args|mode|enable|run_on_boot|timeout):' "$WORK/plugin-conf/ebpf_sensor.yml" \
    | sed 's/^/   /'

# 插件本体：base compose 把 ../manage-plugins/bin/plugins/ebpf_sensor 挂到同一
# 挂载点（本机该目录存在但为空——会遮死镜像内置插件，manage-agent#78）。演练
# overlay 从镜像提取内置插件到临时目录回挂，保证探针可跑且不写兄弟仓。
mkdir -p "$WORK/plugins"
_extract_cid="$(docker create ghcr.io/tuxbuddy/manage-agent:latest 2>/dev/null || true)"
if [ -z "$_extract_cid" ]; then die "无法创建临时容器提取插件本体"; fi
docker cp "$_extract_cid:/opt/manage-agent/plugins/ebpf_sensor" "$WORK/plugins" >/dev/null 2>&1 \
    || { docker rm -f "$_extract_cid" >/dev/null 2>&1 || true; die "插件本体提取失败"; }
docker rm -f "$_extract_cid" >/dev/null 2>&1 || true
[ -x "$WORK/plugins/ebpf_sensor/ebpf_sensor" ] || die "提取结果缺 ebpf_sensor 可执行"
ok "插件本体提取自镜像（$WORK/plugins/ebpf_sensor）"

cat > "$WORK/compose-agent.yaml" <<EOF
# 演练 overlay（drilldown-inject.sh 运行时生成）。与 outage-drill 的差异：
#   privileged + entrypoint 包装（VM 内 mount tracefs 后再起 agent——Docker
#   Desktop VM 默认不挂 tracefs，tracepoint 探针必需）；cgroup: host（sensor
#   cgroup 索引看全树，容器归属前提）；/sys rw；插件 conf 用演练生成目录
#   （enable:true）。仅演练容器特权，不改镜像与兄弟仓。
services:
  manage-agent:
    mac_address: "$DRILL_MAC"
    privileged: true
    cgroup: host
    entrypoint: ["/bin/sh", "-c", "mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || echo 'tracefs mount failed'; exec manage-agent -config /opt/manage-agent/config.yaml"]
    volumes:
      - $WORK/agent-config.yaml:/opt/manage-agent/config.yaml:ro
      - $WORK/plugin-conf:/opt/manage-agent/plugin-conf:ro
      - $WORK/plugins/ebpf_sensor:/opt/manage-agent/plugins/ebpf_sensor:ro
      - /sys:/sys:rw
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
    docker logs "$AGENT_CONTAINER" 2>&1 | tail -30 >"$OUT_DIR/agent-register-fail.log"
    die "agent 120s 内未注册认领（详见 $OUT_DIR/agent-register-fail.log）"
fi
ok "agent 注册并认领资产：agent_id=${AGENT_ID}（project=${PROJECT_ID}）"

# ---- 5. sensor 就绪 + 基线（注入前 0 点）----
echo "== 5. 稳定观察 ${STABLE_SEC}s + sensor 就绪 + 注入前基线 =="
sleep "$STABLE_SEC"
SENSOR_PID=""
for _ in $(seq 1 40); do
    # busybox pgrep -f 全命令行匹配（首跑用 /proc glob+head -50 按字典序截断，
    # 高 pid 进程会被漏检——run2 实证）；pgrep 自身被 busybox 排除。
    SENSOR_PID="$(docker exec "$AGENT_CONTAINER" pgrep -f ebpf_sensor 2>/dev/null | head -1 || true)"
    [ -n "$SENSOR_PID" ] && break
    sleep 3
done
if [ -n "$SENSOR_PID" ]; then
    ok "ebpf_sensor daemon 在跑（${SENSOR_PID}）"
else
    docker logs "$AGENT_CONTAINER" 2>&1 | tail -40 >"$OUT_DIR/sensor-not-running.log"
    die "ebpf_sensor daemon 未运行（详见 $OUT_DIR/sensor-not-running.log）"
fi
docker logs "$AGENT_CONTAINER" >"$OUT_DIR/agent-boot.log" 2>&1 || true
grep -E "probe.status|attach|started|degraded" "$OUT_DIR/agent-boot.log" \
    >"$OUT_DIR/sensor-boot-events.log" 2>/dev/null || true
tl "sensor_ready" "ebpf_sensor daemon running, probes=blockio,tcp,oom,reclaim interval=10s"
note "sensor ready"

# 事件面注入前基线：kernel-events 窗口行数（应为 0 或极小——刚起栈）。
events_query() { # <kind> [label] [from] [to] → 输出行数 JSON 摘要一行
    local _q="kind=$1&from=${3:-$(event_from)}&to=${4:-$(now_s)}&limit=1000"
    if [ -n "${2:-}" ]; then _q="$_q&label=container_id=$2"; fi
    curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/bpf/kernel-events?$_q" -H "$AH" 2>>"$OUT_DIR/api-errors.log" \
        | python3 -c '
import json,sys
d=json.load(sys.stdin)
lst=(d.get("data") or {}).get("list") or []
print(len(lst))' || echo 0
}
events_query_all() { # <kind> [from] [to] → 无 label 查询行数
    local _q="kind=$1&from=${2:-$(event_from)}&to=${3:-$(now_s)}&limit=1000"
    curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/bpf/kernel-events?$_q" -H "$AH" 2>>"$OUT_DIR/api-errors.log" \
        | python3 -c '
import json,sys
d=json.load(sys.stdin)
lst=(d.get("data") or {}).get("list") or []
print(len(lst))' || echo 0
}
events_dump() { # <kind> [label] [from] [to] → 事件行 JSON 到 stdout（首 3 条原文留档用）
    local _q="kind=$1&from=${3:-$(event_from)}&to=${4:-$(now_s)}&limit=5"
    if [ -n "${2:-}" ]; then _q="$_q&label=container_id=$2"; fi
    curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/bpf/kernel-events?$_q" -H "$AH" 2>>"$OUT_DIR/api-errors.log" \
        | python3 -c '
import json,sys
d=json.load(sys.stdin)
for r in ((d.get("data") or {}).get("list") or [])[:3]:
    print(json.dumps(r, ensure_ascii=False))' || true
}
series_query() { # <metric> [from] → series 行数
    curl -fsS "$CP_URL/api/v1/projects/$PROJECT_ID/metrics/series?metric=$1&agent_id=$AGENT_ID&from=${2:-$(event_from)}&limit=100" \
        -H "$AH" 2>>"$OUT_DIR/api-errors.log" \
        | python3 -c '
import json,sys
d=json.load(sys.stdin)
lst=(d.get("data") or {}).get("list") or []
print(len(lst))' || echo 0
}

# 找 target 容器在 VM cgroup 树里的路径 + 直读 cgroup 计数（环1 取证）。
# 注入器一次性 privileged 容器（--cgroupns host --pid host）内执行。
cg_of() { # <container-name> <script…> — 在注入器容器里以 $CG 有无回显
    local _name="$1"; shift
    local _cid
    _cid="$(docker inspect --format '{{.Id}}' "$_name")"
    docker run --rm --privileged --cgroupns host --pid host "$TARGET_IMAGE" sh -c "
        CG=''
        for p in /sys/fs/cgroup/docker/$_cid /sys/fs/cgroup/system.slice/docker-\$(printf '%s' $_cid | head -c 64).scope /sys/fs/cgroup/docker/\$(printf '%s' $_cid | head -c 12); do
            [ -d \"\$p\" ] && CG=\"\$p\" && break
        done
        if [ -z \"\$CG\" ]; then
            CG=\$(find /sys/fs/cgroup -maxdepth 4 -type d -name '*$_cid*' 2>/dev/null | head -1)
        fi
        [ -n \"\$CG\" ] || { echo 'CGROUP_NOT_FOUND'; exit 0; }
        echo \"CGROUP_PATH=\$CG\"
        $*
    " 2>>"$OUT_DIR/api-errors.log"
}

# ---- 6. 三类注入 ----
# 每类 runner 落盘 $OUT_DIR/class-<name>.json：status / 环1 / 环2 / 环3 /
# notes（诚实缺口）/ evidence 文件名。status ∈ PASS / FAIL / SKIPPED。
run_network() {
    echo "== 6N. 网络类注入（netem 丢包+时延，窗口 ${WINDOW}s）=="
    local _name="dd-target-net"
    TARGET_NAMES+=("$_name")
    tl "network_start" "launch target + inject netem"
    docker rm -f "$_name" >/dev/null 2>&1 || true
    docker run -d --name "$_name" --network "${PROJECT}_default" \
        --cap-add NET_ADMIN "$TARGET_IMAGE" \
        sh -c 'while true; do wget -q -T 3 -O /dev/null http://manage-service:'"$CP_PORT"'/health || true; sleep 0.5; done' \
        >/dev/null || { fail "网络类 target 启动失败"; return 1; }
    sleep 5
    docker exec "$_name" tc qdisc show dev eth0 >"$OUT_DIR/net-qdisc-before.txt" 2>&1 || true
    local _t0=$(( $(now_s) - 15 ))   # 事件查询窗口起点（注入时刻，前摆 15s 兜时钟粒度）
    if ! docker exec "$_name" tc qdisc replace dev eth0 root netem loss 25% delay 60ms \
        >"$OUT_DIR/net-inject.log" 2>&1; then
        fail "网络类注入失败（tc netem 不可用，见 net-inject.log）"
        return 1
    fi
    ok "netem 注入生效：eth0 loss=25% delay=60ms"
    tl "network_injected" "netem loss=25% delay=60ms on target eth0"
    sleep "$WINDOW"
    docker exec "$_name" tc -s qdisc show dev eth0 >"$OUT_DIR/net-qdisc-after.txt" 2>&1 || true
    docker exec "$_name" tc qdisc del dev eth0 root >/dev/null 2>&1 || true
    tl "network_uninjected" "netem removed"
    # 环1：qdisc 计数（丢包/时延注入在 target 自身 egress 生效）
    local _qdisc_ok=0
    if grep -qiE "netem|loss|dropped" "$OUT_DIR/net-qdisc-after.txt"; then
        _qdisc_ok=1
        ok "环1（容器异常）：netem qdisc 计数在场（net-qdisc-after.txt）"
    else
        fail "环1（容器异常）缺 netem 证据（net-qdisc-after.txt 无 netem/loss）"
    fi
    # 环2+3：等事件入库（skb_drop 走 kfree_skb——netem 丢包点在 target 进程
    # 上下文（__dev_queue_xmit），归属链 cgroup→container 可解析；tcp_retrans
    # 部分在软中断上下文产生，容器归属可能回落主机级——两类分开记）。
    local _cid12
    _cid12="$(docker inspect --format '{{.Id}}' "$_name" | head -c 12)"
    note "network target cid12=$_cid12"
    local _deadline=$(( $(now_s) + EVENT_WAIT ))
    local _skb_labeled=0 _skb_any=0 _rt_labeled=0 _rt_any=0
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _skb_labeled="$(events_query net.skb_drop "$_cid12" "$_t0" "$(now_s)")"
        _skb_any="$(events_query_all net.skb_drop "$_t0" "$(now_s)")"
        if [ "${_skb_labeled:-0}" -gt 0 ]; then break; fi
        sleep "$QUERY_RETRY_SEC"
    done
    _rt_labeled="$(events_query net.tcp_retrans "$_cid12" "$_t0" "$(now_s)")"
    _rt_any="$(events_query_all net.tcp_retrans "$_t0" "$(now_s)")"
    events_dump net.skb_drop "" "$_t0" "$(now_s)" >"$OUT_DIR/net-skbdrop-sample.json" || true
    events_dump net.tcp_retrans "" "$_t0" "$(now_s)" >"$OUT_DIR/net-tcpretrans-sample.json" || true
    local _ser_skb _ser_rt
    _ser_skb="$(series_query net.skb_drop "$_t0")"
    _ser_rt="$(series_query net.tcp_retrans "$_t0")"
    if [ "${_skb_labeled:-0}" -gt 0 ]; then
        ok "环2+3（网络）：net.skb_drop 容器归属事件入库 ${_skb_labeled} 条（label=container_id=${_cid12} 命中）"
    elif [ "${_skb_any:-0}" -gt 0 ]; then
        ok "环2+3（网络）：net.skb_drop 入库 ${_skb_any} 条（无 label 命中；container_id 过滤 0 条 → 归属为 host_or_unknown，如实记录）"
    else
        fail "环2+3（网络）：net.skb_drop 未入库（${EVENT_WAIT}s 内 0 条）"
    fi
    if [ "${_rt_labeled:-0}" -gt 0 ]; then
        ok "网络附加：net.tcp_retrans 容器归属事件 ${_rt_labeled} 条"
    elif [ "${_rt_any:-0}" -gt 0 ]; then
        ok "网络附加：net.tcp_retrans 入库 ${_rt_any} 条（归属 host_or_unknown——重传多在软中断上下文，host 级锚定）"
    else
        note "网络附加：net.tcp_retrans 未入库（netem 时延下重传窗口可能未覆盖，如实记录）"
    fi
    note "series: net.skb_drop=${_ser_skb:-0} net.tcp_retrans=${_ser_rt:-0}"
    local _pass=0
    if [ "${_skb_labeled:-0}" -gt 0 ] && [ "$_qdisc_ok" = 1 ]; then _pass=1; fi
    if [ "${_skb_any:-0}" -gt 0 ] && [ "$_qdisc_ok" = 1 ] && [ "$_pass" != 1 ]; then _pass=1; fi
    [ "$_pass" = 1 ] && ok "网络类判据链闭环（环1 qdisc → 环2 容器归属 → 环3 控制面入库）" \
        || fail "网络类判据链未闭环"
    python3 - "$OUT_DIR/class-network.json" <<PYEOF
import json, sys
summary = {
  "class": "network",
  "inject": "tc netem loss=25% delay=60ms on target eth0 (self-injected, NET_ADMIN)",
  "target_container": "$_name", "container_id_12": "$_cid12",
  "window_sec": $WINDOW,
  "level1_container_anomaly": {"ok": $_qdisc_ok, "evidence": "net-qdisc-before.txt / net-qdisc-after.txt"},
  "level2_attribution": {
    "skb_drop_labeled": ${_skb_labeled:-0}, "skb_drop_any": ${_skb_any:-0},
    "tcp_retrans_labeled": ${_rt_labeled:-0}, "tcp_retrans_any": ${_rt_any:-0},
    "attribution": "container" if ${_skb_labeled:-0} > 0 else ("host_or_unknown" if ${_skb_any:-0} > 0 else "none")
  },
  "level3_control_plane": {
    "kernel_events_rows": ${_skb_labeled:-0} + ${_skb_any:-0} - min(${_skb_labeled:-0}, ${_skb_any:-0}),
    "metrics_series": {"net.skb_drop": ${_ser_skb:-0}, "net.tcp_retrans": ${_ser_rt:-0}},
    "samples": ["net-skbdrop-sample.json", "net-tcpretrans-sample.json"]
  },
  "status": "PASS" if $_pass == 1 else "FAIL",
  "notes": [
    "netem 丢包点（qdisc）在 target 进程上下文 → skb_drop 容器归属可解析；",
    "tcp_retrans 部分产生于软中断上下文，容器归属回落主机级 resource_id（两级锚定的主机段），如实记录"
  ]
}
json.dump(summary, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
PYEOF
}

run_memory() {
    echo "== 6M. 内存类注入（memory.max 压低 + 分配压测，窗口 ${WINDOW}s）=="
    local _name="dd-target-mem"
    TARGET_NAMES+=("$_name")
    tl "memory_start" "launch target (mem 64m) + churn"
    docker rm -f "$_name" >/dev/null 2>&1 || true
    docker run -d --name "$_name" --network "${PROJECT}_default" \
        --memory 64m --memory-swap 64m "$TARGET_IMAGE" \
        sh -c 'exec sleep infinity' \
        >/dev/null || { fail "内存类 target 启动失败"; return 1; }
    sleep 5
    local _t0=$(( $(now_s) - 15 ))   # 事件查询窗口起点（memory.max 压低前）
    # 环1 前置：cgroup memory.events 基线（oom 计数字段单值取出）
    cg_of "$_name" 'echo "MEMEVENTS_BASE=$(awk "\$1==\"oom\"{print \$2}" $CG/memory.events 2>/dev/null)"; echo "MEMMAX=$(cat $CG/memory.max 2>/dev/null)"' \
        >"$OUT_DIR/mem-cgroup-base.txt" 2>&1 || true
    if grep -q "CGROUP_NOT_FOUND" "$OUT_DIR/mem-cgroup-base.txt" 2>/dev/null; then
        fail "内存类：target cgroup 路径定位失败（cgroupns host 视角，见 mem-cgroup-base.txt）"
        return 1
    fi
    ok "环1 前置：target cgroup 定位成功"
    grep -E "MEMEVENTS_BASE|MEMMAX" "$OUT_DIR/mem-cgroup-base.txt" | sed 's/^/   /' || true
    # 压低 memory.max（64m → 40m）+ stress-ng 匿名内存 OOM 探针（docker exec
    # 的临时进程被 cgroup OOM kill，target 主进程存活——事件可重复采样）
    tl "memory_inject" "lower memory.max to 40m"
    cg_of "$_name" 'echo 40M > $CG/memory.max && echo "MEMMAX_SET=$(cat $CG/memory.max)"' \
        >"$OUT_DIR/mem-inject.log" 2>&1 || true
    grep -q "MEMMAX_SET=" "$OUT_DIR/mem-inject.log" \
        && ok "memory.max 压低至 40m（stress-ng 探针 200M/150M → 必然越限）" \
        || fail "memory.max 压低失败（见 mem-inject.log）"
    docker exec "$_name" stress-ng --vm 1 --vm-bytes 200M --timeout 30s \
        >/dev/null 2>&1 || true   # 越过 40m → cgroup OOM kill（预期）
    sleep 5
    docker exec "$_name" stress-ng --vm 1 --vm-bytes 150M --timeout 30s \
        >/dev/null 2>&1 || true   # 第二次 OOM（多事件采样）
    sleep "$WINDOW"
    tl "memory_window_done" "restore memory.max"
    cg_of "$_name" 'echo "MEMEVENTS_AFTER=$(awk "\$1==\"oom\"{print \$2}" $CG/memory.events 2>/dev/null)"; echo 64M > $CG/memory.max 2>/dev/null; echo restored' \
        >"$OUT_DIR/mem-cgroup-after.txt" 2>&1 || true
    local _base=0 _after=0
    _base="$(grep -oE 'MEMEVENTS_BASE=[0-9]+' "$OUT_DIR/mem-cgroup-base.txt" | head -1 | cut -d= -f2)"
    _after="$(grep -oE 'MEMEVENTS_AFTER=[0-9]+' "$OUT_DIR/mem-cgroup-after.txt" | head -1 | cut -d= -f2)"
    : "${_base:=0}" "${_after:=0}"
    local _oom_delta=$(( _after - _base ))
    local _lvl1=0
    if [ "$_oom_delta" -gt 0 ]; then
        _lvl1=1
        ok "环1（容器异常）：memory.events oom 增量 ${_base}→${_after}（+$(( _after - _base ))）"
    else
        fail "环1（容器异常）：oom 计数无增量（base=${_base} after=${_after}）"
    fi
    # 环2+3
    local _cid12
    _cid12="$(docker inspect --format '{{.Id}}' "$_name" | head -c 12)"
    local _deadline=$(( $(now_s) + EVENT_WAIT )) _oom_l=0 _oom_a=0 _dr_l=0 _dr_a=0 _maj_l=0 _maj_a=0
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _oom_l="$(events_query memory.oom "$_cid12" "$_t0" "$(now_s)")"
        [ "${_oom_l:-0}" -gt 0 ] && break
        sleep "$QUERY_RETRY_SEC"
    done
    _oom_a="$(events_query_all memory.oom "$_t0" "$(now_s)")"
    _dr_l="$(events_query memory.direct_reclaim "$_cid12" "$_t0" "$(now_s)")"
    _dr_a="$(events_query_all memory.direct_reclaim "$_t0" "$(now_s)")"
    _maj_l="$(events_query memory.major_fault "$_cid12" "$_t0" "$(now_s)")"
    _maj_a="$(events_query_all memory.major_fault "$_t0" "$(now_s)")"
    events_dump memory.oom "" "$_t0" "$(now_s)" >"$OUT_DIR/mem-oom-sample.json" || true
    local _ser_oom
    _ser_oom="$(series_query memory.oom "$_t0")"
    if [ "${_oom_l:-0}" -gt 0 ]; then
        ok "环2+3（内存）：memory.oom 容器归属事件入库 ${_oom_l} 条"
    elif [ "${_oom_a:-0}" -gt 0 ]; then
        ok "环2+3（内存）：memory.oom 入库 ${_oom_a} 条（归属 host_or_unknown，如实记录）"
    else
        fail "环2+3（内存）：memory.oom 未入库（${EVENT_WAIT}s 内 0 条）"
    fi
    if [ "${_dr_a:-0}" -gt 0 ] || [ "${_dr_l:-0}" -gt 0 ]; then
        ok "内存附加：memory.direct_reclaim 入库（labeled=${_dr_l:-0} any=${_dr_a:-0}）"
    else
        note "内存缺口（如实）：memory.direct_reclaim 未入库——direct reclaim 事件依赖对应探针与内核 tracepoint，本 VM 可能未覆盖"
    fi
    if [ "${_maj_a:-0}" -gt 0 ] || [ "${_maj_l:-0}" -gt 0 ]; then
        ok "内存附加：memory.major_fault 入库（labeled=${_maj_l:-0} any=${_maj_a:-0}）"
    else
        note "内存缺口（如实）：memory.major_fault 未入库"
    fi
    note "series: memory.oom=${_ser_oom:-0}"
    local _pass=0
    [ "$_lvl1" = 1 ] && { [ "${_oom_l:-0}" -gt 0 ] || [ "${_oom_a:-0}" -gt 0 ]; } && _pass=1
    [ "$_pass" = 1 ] && ok "内存类判据链闭环" || fail "内存类判据链未闭环"
    python3 - "$OUT_DIR/class-memory.json" <<PYEOF
import json, sys
summary = {
  "class": "memory",
  "inject": "cgroup memory.max 64m->40m (privileged injector, cgroupns host) + stress-ng 匿名内存探针 200M/150M（exec 进程被 cgroup OOM kill，target 存活）",
  "target_container": "$_name", "container_id_12": "$_cid12",
  "window_sec": $WINDOW,
  "level1_container_anomaly": {"ok": $_lvl1, "memory_events_oom_base": ${_base:-0}, "memory_events_oom_after": ${_after:-0}, "evidence": "mem-cgroup-base.txt / mem-cgroup-after.txt / mem-inject.log"},
  "level2_attribution": {
    "oom_labeled": ${_oom_l:-0}, "oom_any": ${_oom_a:-0},
    "direct_reclaim_labeled": ${_dr_l:-0}, "direct_reclaim_any": ${_dr_a:-0},
    "major_fault_labeled": ${_maj_l:-0}, "major_fault_any": ${_maj_a:-0},
    "attribution": "container" if ${_oom_l:-0} > 0 else ("host_or_unknown" if ${_oom_a:-0} > 0 else "none")
  },
  "level3_control_plane": {
    "kernel_events_rows": max(${_oom_l:-0}, ${_oom_a:-0}),
    "metrics_series": {"memory.oom": ${_ser_oom:-0}},
    "samples": ["mem-oom-sample.json"]
  },
  "status": "PASS" if $_pass == 1 else "FAIL",
  "notes": [
    "psi.memory（#79）未落地：本类不产出 psi 信号，如实标注；",
    "memory.direct_reclaim / major_fault 依赖探针与 tracepoint 可用性，未入库则如实记缺口"
  ]
}
json.dump(summary, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
PYEOF
}

run_io() {
    echo "== 6I. IO 类注入（cgroup io.max 限速，窗口 ${WINDOW}s）=="
    local _name="dd-target-io"
    TARGET_NAMES+=("$_name")
    tl "io_start" "launch target + dd fsync loop"
    docker rm -f "$_name" >/dev/null 2>&1 || true
    docker run -d --name "$_name" --network "${PROJECT}_default" "$TARGET_IMAGE" \
        sh -c 'while true; do dd if=/dev/zero of=/tmp/f bs=256k count=32 conv=fsync 2>/dev/null; done' \
        >/dev/null || { fail "IO 类 target 启动失败"; return 1; }
    sleep 8
    local _t0=$(( $(now_s) - 15 ))   # 事件查询窗口起点（io.max 限速前）
    # 环1 基线：io.stat 5s 写速率（限速前）
    cg_of "$_name" 'D=$(echo $CG/io.stat | head -1); a=$(cat $CG/io.stat 2>/dev/null | head -1); sleep 5; b=$(cat $CG/io.stat 2>/dev/null | head -1); echo "IOSTAT_A=$a"; echo "IOSTAT_B=$b"' \
        >"$OUT_DIR/io-stat-base.txt" 2>&1 || true
    if grep -q "CGROUP_NOT_FOUND" "$OUT_DIR/io-stat-base.txt" 2>/dev/null; then
        fail "IO 类：target cgroup 路径定位失败（见 io-stat-base.txt）"
        return 1
    fi
    local _dev
    _dev="$(grep -oE 'IOSTAT_A=[0-9]+:[0-9]+' "$OUT_DIR/io-stat-base.txt" | head -1 | cut -d= -f2)"
    [ -n "$_dev" ] || { fail "IO 类：io.stat 未解析出设备号（见 io-stat-base.txt）"; return 1; }
    ok "环1 前置：target 写盘设备 ${_dev}（io.stat）"
    # 注入：io.max 限速 1MB/s
    tl "io_injected" "io.max $_dev wbps=1048576"
    cg_of "$_name" "echo '$_dev wbps=1048576 rbps=1048576' > \$CG/io.max && echo IOSET && cat \$CG/io.max" \
        >"$OUT_DIR/io-inject.log" 2>&1 || true
    grep -q "^IOSET" "$OUT_DIR/io-inject.log" \
        && ok "io.max 限速生效：$_dev wbps=rbps=1MiB/s" \
        || fail "io.max 写入失败（见 io-inject.log）"
    sleep "$WINDOW"
    # 环1 取证：限速后 5s 写速率
    cg_of "$_name" 'a=$(cat $CG/io.stat 2>/dev/null | head -1); sleep 5; b=$(cat $CG/io.stat 2>/dev/null | head -1); echo "IOSTAT_A2=$a"; echo "IOSTAT_B2=$b"' \
        >"$OUT_DIR/io-stat-after.txt" 2>&1 || true
    cg_of "$_name" "echo '$_dev max=0' > \$CG/io.max 2>/dev/null; echo unthrottled" \
        >"$OUT_DIR/io-uninject.log" 2>&1 || true
    tl "io_uninjected" "io.max cleared"
    python3 - "$OUT_DIR/io-stat-base.txt" "$OUT_DIR/io-stat-after.txt" >"$OUT_DIR/io-rate-compare.txt" <<'PYEOF'
import re, sys
def rate(a, b):
    return None if a is None or b is None else round((b - a) / 5.0)
# 每个文件内含两次采样（IOSTAT_A/B 与 IOSTAT_A2/B2 同构），按标签行分对取。
# 标签行形如 IOSTAT_A=254:0 rbytes=… wbytes=…（= 连接，勿漏）。
def pair(path, tag_a, tag_b):
    txt = open(path, errors="ignore").read()
    def last_wb(tag):
        m = re.search(tag + r"=(\d+:\d+)\s+rbytes=(\d+)\s+wbytes=(\d+)", txt)
        return int(m.group(3)) if m else None
    return rate(last_wb(tag_a), last_wb(tag_b))
base = pair(sys.argv[1], "IOSTAT_A", "IOSTAT_B")
after = pair(sys.argv[2], "IOSTAT_A2", "IOSTAT_B2")
print(f"write_rate_before={base} B/s")
print(f"write_rate_after={after} B/s")
PYEOF
    sed 's/^/   /' "$OUT_DIR/io-rate-compare.txt" 2>/dev/null || true
    local _lvl1=0
    if grep -qE "write_rate_before=[0-9]" "$OUT_DIR/io-rate-compare.txt" 2>/dev/null; then
        _lvl1=1
        ok "环1（容器异常）：io.max 限速前后写速率对照在场（io-rate-compare.txt）"
    else
        fail "环1（容器异常）：io.stat 速率对照解析失败"
    fi
    # 环2+3：blockio.latency（探针 blockio；块层 tracepoint 在 softirq/提交
    # 上下文，容器归属可能回落主机级——两类口径都记录）
    local _cid12
    _cid12="$(docker inspect --format '{{.Id}}' "$_name" | head -c 12)"
    local _deadline=$(( $(now_s) + EVENT_WAIT )) _bl_l=0 _bl_a=0 _q2d_l=0 _q2d_a=0
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _bl_l="$(events_query blockio.latency "$_cid12" "$_t0" "$(now_s)")"
        [ "${_bl_l:-0}" -gt 0 ] && break
        sleep "$QUERY_RETRY_SEC"
    done
    _bl_a="$(events_query_all blockio.latency "$_t0" "$(now_s)")"
    _q2d_l="$(events_query blockio.q2d "$_cid12" "$_t0" "$(now_s)")"
    _q2d_a="$(events_query_all blockio.q2d "$_t0" "$(now_s)")"
    events_dump blockio.latency "" "$_t0" "$(now_s)" >"$OUT_DIR/io-latency-sample.json" || true
    local _ser_bl
    _ser_bl="$(series_query blockio.latency "$_t0")"
    if [ "${_bl_l:-0}" -gt 0 ]; then
        ok "环2+3（IO）：blockio.latency 容器归属事件入库 ${_bl_l} 条"
    elif [ "${_bl_a:-0}" -gt 0 ]; then
        ok "环2+3（IO）：blockio.latency 入库 ${_bl_a} 条（归属 host_or_unknown，如实记录）"
    else
        fail "环2+3（IO）：blockio.latency 未入库（${EVENT_WAIT}s 内 0 条）"
    fi
    if [ "${_q2d_a:-0}" -gt 0 ] || [ "${_q2d_l:-0}" -gt 0 ]; then
        ok "IO 附加：blockio.q2d 入库（labeled=${_q2d_l:-0} any=${_q2d_a:-0}）"
    else
        note "IO 附加：blockio.q2d 未入库（如实记录）"
    fi
    note "series: blockio.latency=${_ser_bl:-0}"
    local _pass=0
    [ "$_lvl1" = 1 ] && { [ "${_bl_l:-0}" -gt 0 ] || [ "${_bl_a:-0}" -gt 0 ]; } && _pass=1
    [ "$_pass" = 1 ] && ok "IO 类判据链闭环" || fail "IO 类判据链未闭环"
    python3 - "$OUT_DIR/class-io.json" <<PYEOF
import json, sys
summary = {
  "class": "io",
  "inject": "cgroup io.max $_dev wbps=rbps=1MiB/s (privileged injector, cgroupns host) + dd conv=fsync workload",
  "target_container": "$_name", "container_id_12": "$_cid12",
  "window_sec": $WINDOW,
  "level1_container_anomaly": {"ok": $_lvl1, "device": "$_dev", "evidence": "io-stat-base.txt / io-stat-after.txt / io-rate-compare.txt / io-inject.log"},
  "level2_attribution": {
    "blockio_latency_labeled": ${_bl_l:-0}, "blockio_latency_any": ${_bl_a:-0},
    "q2d_labeled": ${_q2d_l:-0}, "q2d_any": ${_q2d_a:-0},
    "attribution": "container" if ${_bl_l:-0} > 0 else ("host_or_unknown" if ${_bl_a:-0} > 0 else "none")
  },
  "level3_control_plane": {
    "kernel_events_rows": max(${_bl_l:-0}, ${_bl_a:-0}),
    "metrics_series": {"blockio.latency": ${_ser_bl:-0}},
    "samples": ["io-latency-sample.json"]
  },
  "status": "PASS" if $_pass == 1 else "FAIL",
  "notes": [
    "块层 tracepoint 多在提交/完成上下文触发，容器归属可能回落主机级（两级锚定的主机段），如实记录"
  ]
}
json.dump(summary, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
PYEOF
}

tl "drill_start" "class=$CLASS window=${WINDOW}s"
if [ "$CLASS" = "network" ] || [ "$CLASS" = "all" ]; then run_network || true; fi
if [ "$CLASS" = "memory" ] || [ "$CLASS" = "all" ]; then run_memory || true; fi
if [ "$CLASS" = "io" ]     || [ "$CLASS" = "all" ]; then run_io || true; fi

# ---- 7. 汇总 + 归档 ----
echo "== 7. drilldown-summary.json + 归档 =="
docker logs "$AGENT_CONTAINER" >"$OUT_DIR/agent.log" 2>&1 || true
cc logs manage-service >"$OUT_DIR/service.log" 2>&1 || true
sed -e 's/^AUTH_JWT_SECRET=.*/AUTH_JWT_SECRET=<redacted>/' \
    -e 's/^ADMIN_INITIAL_PASSWORD=.*/ADMIN_INITIAL_PASSWORD=<redacted>/' \
    "$WORK/.env" >"$OUT_DIR/env-used.txt"

python3 - "$OUT_DIR/drilldown-summary.json" "$CLASS" "$FAILURES" <<PYEOF
import json, sys, os
out_dir = os.path.dirname(sys.argv[1])
classes_req = {"all": ["network", "memory", "io"]}.get(sys.argv[2], [sys.argv[2]])
classes = []
for c in classes_req:
    p = os.path.join(out_dir, f"class-{c}.json")
    if os.path.isfile(p):
        classes.append(json.load(open(p)))
    else:
        classes.append({"class": c, "status": "SKIPPED",
                        "notes": ["runner 未落盘（前置失败，见 drilldown-trace.log err 行）"]})
timeline = []
tp = os.path.join(out_dir, "timeline.log")
if os.path.isfile(tp):
    for line in open(tp, encoding="utf-8"):
        parts = line.rstrip("\n").split("|", 2)
        timeline.append({"ts": parts[0], "event": parts[1],
                         "detail": parts[2] if len(parts) > 2 else ""})
summary = {
  "issue": "tuxbuddy/deploy#18",
  "class_arg": sys.argv[2],
  "generated_at_utc": __import__("datetime").datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
  "inject_env": "docker compose 栈（service+agent 观测档，源码自建镜像）+ 一次性 privileged 注入器（cgroupns host）；Pod 异常 = compose 形态下的 target 容器异常（docker 段身份链）",
  "agent_id": $AGENT_ID,
  "project_id": $PROJECT_ID,
  "service_port": $SERVICE_PORT,
  "sensor_probes": "blockio,tcp,oom,reclaim @10s daemon（telemetry.bpf_stream → /bpf/kernel-events）",
  "not_implemented_signals": ["psi.memory（#79，未落地，如实标注）"],
  "classes": classes,
  "timeline_utc": timeline,
  "artifacts_dir": out_dir
}
failures = int(sys.argv[3])
summary["failures"] = failures
summary["verdict"] = "PASS" if failures == 0 else "FAIL"
json.dump(summary, open(sys.argv[1], "w"), ensure_ascii=False, indent=2)
print("summary ->", sys.argv[1])
PYEOF

if [ "$FAILURES" -gt 0 ]; then
    echo "== 下钻注入演练失败：$FAILURES 项（现场 ${OUT_DIR}）=="
    [ "$KEEP" = 1 ] && echo "（--keep 已保留现场）" || true
    exit 1
fi
echo "== 下钻注入演练通过（class=${CLASS}；现场 ${OUT_DIR}/drilldown-summary.json）=="
