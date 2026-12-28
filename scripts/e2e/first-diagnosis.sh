#!/usr/bin/env bash
# 第一次诊断演示 e2e（tuxbuddy/deploy#33）：让新用户在隔离示例里完成
#   「服务很慢，CPU 使用率却不高」的第一次 Linux 告警诊断与复测。
#
# 场景：容器被 cgroup CPU 配额限流而主机整体空闲。稳定故障编号沿用
#   ai-service 故障夹具类别名 cgroup-cpu-throttling（年度故障集可对应）。
#
# 回放档面向已安装的 manage-service 工作，compose /
#   k8s / 二进制部署都能用。脚本扮演 4 个演示节点（回放档），把标明来源的
#   脱敏回放数据经 agent 接入面 HTTP API 推给控制面；创建的资源全部带固定
#   标识（独立项目 first-diagnosis-demo），不改任何已有规则或纳管节点。
#
# 子命令：
#   up       创建示例项目/4 个演示节点/告警规则，启动回放 feeder，等告警触发
#   status   显示阶段、feeder 存活与控制台入口
#   lift     撤除示例限制（A 节点数据源切到健康回放；A 尚无验证任务时自动
#            创建并等基线采到，等价于在告警详情里显式创建）
#   verify   自动核对告警/诊断/验证的主机与任务关联（只凭 ID），断言
#            A 改善 / B 不变 / C 缺测 / D 告警恢复但验证不成立，出 UTC
#            时间线 summary JSON。缺的任务会自动补建（--no-create 关）、
#            A 未撤除会自动撤（--no-lift 关）；缺失环节如实标注缺口。
#   down     停 feeder 并删除全部示例资源（含上次中断残留）
#
# 四个演示节点（三组对照 + 一个反例）：
#   A demo-throttle-a  改善：限流 → lift 后恢复健康回放 → 验证 succeeded
#   B demo-throttle-b  保持不变：一直限流（对照）→ 验证 failed
#   C demo-throttle-c  缺测：基线采到后停止上报 → 验证 inconclusive
#   D demo-throttle-d  反例：指标短暂回落让告警自行恢复（需服务端
#                      ALERT_AUTO_RESOLVE=true），随后回到限流 → 验证
#                      不是 succeeded——证明「只凭告警恢复不得判定处理有效」
#
# 鉴权：管理员凭据来自环境变量 FIRST_DIAG_ADMIN_USER / FIRST_DIAG_ADMIN_PASSWORD
#   （默认 admin），或直接给 FIRST_DIAG_ADMIN_TOKEN（已登录的 Bearer）。
#   --server 指定控制面地址（默认 http://127.0.0.1:18080）。
#
# 回放档（默认）全程关闭 AI：规则 auto_diagnose=false、不调用任何 AI 面；
# 演示节点为脚本扮演的回放数据源（tags 标明 source=first-diagnosis-replay）。
# 实跑档 verify --live 单次运行，使用本机 Docker、cgroup v2、Go 及相邻源码仓库。
#   自建临时控制面，给无网络的测试容器调限额。禁止指定服务器，不降级到回放。

# API 依据（读 manage-service 源码确认，只读）：
#   POST /api/v1/auth/login                              控制台登录
#   POST /api/v1/projects · GET /api/v1/projects         项目（幂等按名复用）
#   POST /api/v1/projects/:id/agents/import              手工资产导入（MAC 锚）
#   GET  /api/v1/projects/:id/instances                  实例列表（按 MAC 解析）
#   POST /api/v1/agent-register-tokens                   一次性注册令牌
#   POST /api/v1/agents/register                         节点注册（MAC 认领入项目）
#   POST /api/v1/agents/:agent_id/heartbeat              心跳（X-Agent-Token）
#   POST /api/v1/agents/:agent_id/metrics                指标上报 {"samples":[...]}
#   GET  /api/v1/agents/:agent_id/diagnosis-tasks        诊断任务领取（agent 面）
#   POST /api/v1/agents/:agent_id/diagnosis-tasks/:tid/result  诊断回报
#   POST/GET /api/v1/projects/:id/alert-rules            告警规则
#   GET /api/v1/projects/:id/alerts · GET /api/v1/alerts/:id  告警实例
#   POST /api/v1/projects/:id/diagnosis-tasks            诊断任务创建
#   POST /api/v1/projects/:id/verification-tasks         验证任务（#117 窗口锚定）
#   GET  /api/v1/verification-tasks/:id                  验证详情（verdict/证据）
#   DELETE /api/v1/agents/:agent_id · /alert-rules/:id · /projects/:id   down 清理
#
# 约定沿用 outage-drill.sh / drilldown-inject.sh：ok/fail 只 echo、UTC 时间线、
# summary JSON、cleanup 收尾、set -euo pipefail。python3 -c 内联脚本里的
# '"$VAR"' 拼接是意图行为（shell 单引号段 + bash 双引号段相间），SC2016 为误报。
# shellcheck disable=SC2015,SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_ROOT="$ROOT/scripts/e2e/out"
FEEDER_PY="$ROOT/scripts/e2e/first-diagnosis-feeder.py"

# ---- 固定标识（幂等与清理的锚点；不要改，down 按这些标识回收）----
DEMO_PROJECT="first-diagnosis-demo"
FAULT_CLASS="cgroup-cpu-throttling"        # 稳定故障编号（ai-service corpus class）
METRIC_THROTTLE="cpu.cgroup_throttled_ratio"
METRIC_HOST_CPU="cpu.host_usage_percent"
METRIC_RUNQLAT="sched.runqlat_p99_ms"
RULE_NAME="demo-cpu-throttling"
DIAG_TEMPLATE="sched_offcpu"               # 不产制品的诊断模板（回放证据即可）
BINDING_PY="$ROOT/scripts/e2e/first_diagnosis_binding.py"
NODE_A_HOST="demo-throttle-a"
NODE_B_HOST="demo-throttle-b"
NODE_C_HOST="demo-throttle-c"
NODE_D_HOST="demo-throttle-d"
NODE_A_MAC="02:66:66:00:00:0a"
NODE_B_MAC="02:66:66:00:00:0b"
NODE_C_MAC="02:66:66:00:00:0c"
NODE_D_MAC="02:66:66:00:00:0d"
# 节点固定 uuid（注册幂等锚：同 uuid+MAC 重注册 = 轮换令牌，不换行）。
NODE_A_UUID="fdemo-a-000000000001"
NODE_B_UUID="fdemo-b-000000000002"
NODE_C_UUID="fdemo-c-000000000003"
NODE_D_UUID="fdemo-d-000000000004"
NODE_A_IP="10.83.0.11"
NODE_B_IP="10.83.0.12"
NODE_C_IP="10.83.0.13"
NODE_D_IP="10.83.0.14"
DEMO_DESC="第一次诊断演示（deploy#33，cgroup-cpu-throttling 回放）"

# ---- 节奏参数（回放档）----
TICK_SEC=10             # 回放采样周期
HEARTBEAT_SEC=30        # 演示节点心跳周期（保持控制台「在线」观感）
BASELINE_WINDOW=120     # 验证基线窗（演示短窗：10 分钟内看到结论）
VERIFY_AFTER=60         # 基线 → 验证窗间隔
VERIFY_WINDOW=120       # 验证窗长
UP_ALERT_TIMEOUT=300    # up 阶段等告警触发的上限
VERIFY_DEADLINE=600     # verify 等全部结论的上限（等 D 回到限流 + 窗口走完）
DIAG_DEADLINE=180       # 等诊断任务回报的上限
BASELINE_WAIT=120       # 等验证基线采集（running）的上限
THROTTLED=45            # 限流态 cpu.cgroup_throttled_ratio（%）
HOST_CPU=8              # 主机整体 CPU（%）：始终低——「主机空闲」反证
RUNQLAT_MS=0.8          # 主机 runqlat P99（ms）：始终低——排除主机饱和
ALERT_THRESHOLD=20      # 告警阈值（above，%）

# ---- D 节点时间线（feeder 内部，秒）：限流 → 短暂回落 → 回到限流 ----
D_THROTTLE0_SEC=150     # 开局限流时长（等告警触发并确认）
D_DIP_SEC=240           # 回落时长（连续两轮有新的正常样本 → 告警自动恢复）

SERVER="${FIRST_DIAG_SERVER:-http://127.0.0.1:18080}"
ADMIN_USER="${FIRST_DIAG_ADMIN_USER:-admin}"
ADMIN_PASSWORD="${FIRST_DIAG_ADMIN_PASSWORD:-}"
ADMIN_TOKEN="${FIRST_DIAG_ADMIN_TOKEN:-}"

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="$OUT_ROOT/first-diagnosis-$TS"

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
die()  { echo "演示中止：$1" >&2; exit 1; }
FAILURES=0

note() { printf '%s\n' "$1" >>"$OUT_DIR/trace.log"; }
tl()   { printf '%s|%s|%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${2:-}" >>"$OUT_DIR/timeline.log"; }
now_s() { date +%s; }

usage() {
    sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

CMD=""
ENSURE_CREATE=1   # verify 默认补建缺失的验证任务（--no-create 关）
AUTO_LIFT=1       # verify 默认自动撤除 A 的限制（--no-lift 关）
LIVE=0
EXPLICIT_SERVER=0
if [ -n "${FIRST_DIAG_SERVER:-}" ]; then EXPLICIT_SERVER=1; fi
while [ $# -gt 0 ]; do
    case "$1" in
        up|status|lift|verify|down) [ -z "$CMD" ] || die "只能指定一个子命令"; CMD="$1"; shift ;;
        --server) EXPLICIT_SERVER=1; SERVER="${2:?--server 需要 URL}"; shift 2 ;;
        --live) LIVE=1; shift ;;
        --no-create) ENSURE_CREATE=0; shift ;;
        --no-lift) AUTO_LIFT=0; shift ;;
        --help|-h) usage ;;
        *) echo "未知参数：${1}（支持 up|status|lift|verify|down --server URL --live --no-create --no-lift）" >&2; exit 1 ;;
    esac
done
[ -n "$CMD" ] || { echo "缺少子命令：up|status|lift|verify|down" >&2; exit 1; }

command -v python3 >/dev/null || die "需要 python3"
if [ "$LIVE" = 1 ]; then
    [ "$CMD" = verify ] && [ "$ENSURE_CREATE" = 1 ] && [ "$AUTO_LIFT" = 1 ] ||
        die "实跑档仅支持 verify --live"
    [ "$EXPLICIT_SERVER" = 0 ] || die "实跑档只使用临时控制面，请移除 --server 与 FIRST_DIAG_SERVER"
    exec python3 -B "$ROOT/scripts/e2e/first_diagnosis_live.py" "$OUT_DIR-live-$$"
fi

# 状态目录按 --server 派生（sha256 前 8 位）：同一台机器对不同服务端并行跑
# 各自隔离，杜绝共享固定目录被另一轮 up 覆盖 state/劫持 feeder（实跑教训，
# deploy#33）。必须在参数解析【之后】计算——否则 --server 不生效，所有运行
# 都落进默认服务端的目录（复测实证）。FIRST_DIAG_STATE_DIR 显式指定时原样使用。
SERVER_TAG="$(printf '%s' "$SERVER" | python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])')"
STATE_DIR="${FIRST_DIAG_STATE_DIR:-${TMPDIR:-/tmp}/manage-first-diagnosis-$SERVER_TAG}"
STATE_FILE="$STATE_DIR/state.json"
FLAGS_DIR="$STATE_DIR/flags"
FEEDER_PID_FILE="$STATE_DIR/feeder.pid"

command -v curl >/dev/null || die "需要 curl"
[ -f "$FEEDER_PY" ] || die "缺少回放 feeder：$FEEDER_PY"
[ -f "$BINDING_PY" ] || die "缺少演示对象检查脚本 $BINDING_PY"

mkdir -p "$OUT_DIR" "$STATE_DIR" "$FLAGS_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true

# ---- HTTP / JSON 助手 ----
AUTH=""
api() { # <method> <path> [body] → 响应体；4xx/5xx 抛错（set -e 接管）
    local _m="$1" _p="$2" _b="${3:-}"
    if [ "$_m" = GET ] && [ -z "$_b" ] && [ "${FIRST_DIAG_LOCAL_LAB:-}" = 1 ]; then
        # 独立试用面板短暂繁忙时只重试读取。拒绝访问、登录和写入均不重放。
        curl -fsS --retry 2 --retry-delay 1 --retry-max-time 65 -X GET "$SERVER$_p" -H "$AUTH"
    elif [ -n "$_b" ]; then
        curl -fsS -X "$_m" "$SERVER$_p" -H "$AUTH" -H 'Content-Type: application/json' -d "$_b"
    else
        curl -fsS -X "$_m" "$SERVER$_p" -H "$AUTH"
    fi
}
api_try() { # 容错版：失败输出空串并返回非零（调用方 if 判定）
    api "$@" || return 1
}
# jq 不作依赖：统一 python3 取字段（仓库 e2e 同款约定）。
jget() { # <python 表达式，stdin 为 JSON> ；字段缺失输出空串
    python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print(""); raise SystemExit(0)
path = sys.argv[1].split(".") if len(sys.argv) > 1 else []
for key in path:
    if isinstance(d, dict) and key in d:
        d = d[key]
    elif isinstance(d, list) and key.isdigit() and int(key) < len(d):
        d = d[int(key)]
    else:
        d = ""
        break
print("" if d is None else d)
' "$1"
}

require_auth() {
    # /health 不带鉴权，先探活（可达性错误优先于凭据错误——对不可达服务端
    # 不该先报凭据缺失；selftest 并行隔离探针也依赖这个顺序）。
    curl -fsS "$SERVER/health" >/dev/null 2>&1 || die "控制面不可达：$SERVER/health"
    if [ -n "$ADMIN_TOKEN" ]; then
        AUTH="Authorization: Bearer $ADMIN_TOKEN"
        tl "auth" "token from env"
    else
        [ -n "$ADMIN_PASSWORD" ] || die "需要 FIRST_DIAG_ADMIN_PASSWORD（或 FIRST_DIAG_ADMIN_TOKEN）"
        ADMIN_TOKEN="$(curl -fsS -X POST "$SERVER/api/v1/auth/login" \
            -H 'Content-Type: application/json' \
            -d "{\"username\":\"$ADMIN_USER\",\"password\":\"$ADMIN_PASSWORD\"}" \
            | jget data.token)"
        [ -n "$ADMIN_TOKEN" ] || die "管理员登录失败（用户 ${ADMIN_USER}）"
        AUTH="Authorization: Bearer $ADMIN_TOKEN"
        tl "auth" "login as $ADMIN_USER"
    fi
}

# ---- 状态文件（shell 侧唯一写者；feeder 只读它 + 读写 flags/*）----
state_update() { # <python 片段，d=已加载字典> → 原子写回
    python3 - "$STATE_FILE" "$1" <<'PYEOF'
import json, os, sys
path, snippet = sys.argv[1], sys.argv[2]
with open(path) as f:
    d = json.load(f)
exec(snippet, {"d": d})
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(d, f, ensure_ascii=False, indent=1)
os.replace(tmp, path)
PYEOF
}
state_get() { # <点路径> → 值（空串 = 缺失）
    jget "$1" <"$STATE_FILE"
}
flag_set()   { : >"$FLAGS_DIR/$1"; }
flag_has()   { [ -e "$FLAGS_DIR/$1" ]; }
flag_clear() { rm -f "$FLAGS_DIR/$1"; }

feeder_alive() {
    [ -f "$FEEDER_PID_FILE" ] || return 1
    local _pid
    _pid="$(cat "$FEEDER_PID_FILE" 2>/dev/null || true)"
    [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null
}
# feeder_pinned_server：feeder 启动时自己写进 feeder-start.json 的钉死 server。
# 归属判定只信这个文件——state.json 会被 up 覆盖，不能作为归属依据（复测实证）。
feeder_pinned_server() {
    [ -f "$STATE_DIR/feeder-start.json" ] || return 0
    python3 -c '
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("server", ""))
except (ValueError, OSError):
    print("")
' "$STATE_DIR/feeder-start.json"
}
check_feeder_ownership() {
    feeder_alive || return 0
    local _pinned
    _pinned="$(feeder_pinned_server)"
    if [ -n "$_pinned" ] && [ "$_pinned" != "$SERVER" ]; then
        die "回放 feeder（pid $(cat "$FEEDER_PID_FILE")）钉死在另一服务端 ${_pinned}，与本次 --server $SERVER 不一致；请改用 FIRST_DIAG_STATE_DIR 私有状态目录或先 down 清理"
    fi
}
start_feeder() {
    if feeder_alive; then
        # 必须校验该 feeder 属于同一服务端：共享/误用状态目录时，另一个演示的
        # feeder 在这里被静默复用会导致数据喂错目标（实跑教训，deploy#33）。
        check_feeder_ownership
        ok "回放 feeder 已在运行（pid $(cat "$FEEDER_PID_FILE")），跳过重复启动"
        return
    fi
    # 清掉上次会话的残留旗标（lifted/c_stop 生命周期随一轮演示）；
    # feeder-start.json 一并重置（D 时间线锚点随本轮 feeder 会话重新起算）。
    flag_clear lifted; flag_clear c_stop; flag_clear stop; flag_clear no_diag; flag_clear d_back
    rm -f "$STATE_DIR/feeder-start.json"
    : >"$STATE_DIR/feeder.log"
    nohup python3 "$FEEDER_PY" --state "$STATE_DIR" \
        >>"$STATE_DIR/feeder.log" 2>&1 &
    echo "$!" >"$FEEDER_PID_FILE"
    sleep 1
    feeder_alive || die "回放 feeder 启动失败（见 $STATE_DIR/feeder.log）"
    ok "回放 feeder 启动（pid $(cat "$FEEDER_PID_FILE")，tick ${TICK_SEC}s，日志 $STATE_DIR/feeder.log）"
    tl "feeder_start" "pid=$(cat "$FEEDER_PID_FILE")"
}
stop_feeder() {
    if feeder_alive; then
        flag_set stop
        local _pid _cmd
        _pid="$(cat "$FEEDER_PID_FILE")"
        # 只杀自己记录的 pid，且核对 cmdline 确实带本状态目录（防 pid 复用
        # 或跨演示误杀——pkill 按脚本名匹配会杀掉其他服务端的 feeder）。
        _cmd="$(ps -p "$_pid" -o command= 2>/dev/null || true)"
        case "$_cmd" in
            *"$STATE_DIR"*)
                for _ in $(seq 1 10); do
                    kill -0 "$_pid" 2>/dev/null || break
                    sleep 1
                done
                kill "$_pid" 2>/dev/null || true
                ok "回放 feeder 已停止（pid ${_pid}）"
                ;;
            *)
                ok "回放 feeder pid ${_pid} 的命令行不含本状态目录（${STATE_DIR}），跳过 kill：${_cmd:-进程已不存在}"
                ;;
        esac
    else
        ok "回放 feeder 未在运行"
    fi
    rm -f "$FEEDER_PID_FILE"
    # 兜底只按「脚本 + 本状态目录」精确匹配（不含其他演示的状态目录）。
    pkill -f "first-diagnosis-feeder.py --state ${STATE_DIR}" 2>/dev/null || true
}

# ---- 资源幂等创建 ----
ensure_project() {
    PROJECT_ID="$(api GET "/api/v1/projects?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
hit = [p["id"] for p in (d.get("data") or {}).get("list") or [] if p.get("name") == "'"$DEMO_PROJECT"'"]
print(hit[0] if hit else "")')"
    if [ -z "$PROJECT_ID" ]; then
        PROJECT_ID="$(api POST /api/v1/projects \
            "{\"name\":\"$DEMO_PROJECT\",\"en_name\":\"$DEMO_PROJECT\",\"organization\":\"demo\",\"description\":\"$DEMO_DESC\"}" \
            | jget data.project.id)"
        [ -n "$PROJECT_ID" ] || die "示例项目创建失败"
        tl "project_created" "id=$PROJECT_ID"
    fi
    [ -n "$PROJECT_ID" ] || die "示例项目解析失败"
    ok "示例项目 id=${PROJECT_ID}（${DEMO_PROJECT}）"
    [ -f "$STATE_FILE" ] || printf '{}' >"$STATE_FILE"
}

# ensure_node <role> <hostname> <mac> <ip> <uuid>：导入手工资产（冲突=已存在，
# 幂等）→ 按 MAC 确认资产在场 → 节点注册。注册会轮换接入令牌并立刻作废旧
# 令牌——运行中的 feeder 会因此 401（首跑实证），所以已安装节点先探活既有
# 令牌：可用则跳过注册；令牌丢失/失效才以固定 uuid+MAC 重注册轮换。
ensure_node() {
    local _role="$1" _host="$2" _mac="$3" _ip="$4" _uuid="$5" _found _aid _regtok _reg_body _reg_resp
    api_try POST "/api/v1/projects/$PROJECT_ID/agents/import" \
        "{\"agents\":[{\"hostname\":\"$_host\",\"ip\":\"$_ip\",\"mac\":\"$_mac\",\"os_name\":\"linux\",\"os_family\":\"linux\",\"arch\":\"arm64\"}]}" \
        >/dev/null || true   # 冲突（上次已导入）属幂等路径
    _found="$(api GET "/api/v1/projects/$PROJECT_ID/instances?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
want = "'"$_mac"'".lower()
hit = [a for a in (d.get("data") or {}).get("list") or [] if str(a.get("mac", "")).lower() == want]
print(json.dumps({"id": hit[0].get("id"), "uuid": hit[0].get("agent_uuid"), "installed": hit[0].get("agent_installed")}) if hit else "")')"
    [ -n "$_found" ] || die "${_role}：实例列表找不到 MAC=$_mac"
    _aid="$(printf '%s' "$_found" | jget id)"
    local _installed _old_token
    _installed="$(printf '%s' "$_found" | jget installed)"
    _old_token="$(state_get "agents.$_role.token")"
    if [ "$_installed" = "True" ] && [ -n "$_old_token" ] \
        && curl -fsS -X POST "$SERVER/api/v1/agents/$_aid/heartbeat" \
            -H "X-Agent-Token: $_old_token" -H 'Content-Type: application/json' \
            -d '{"agent_id":"'"$_aid"'","agent_version":"replay-feeder"}' >/dev/null 2>&1; then
        ok "$_role 节点已就绪（agent_id=${_aid}，既有令牌有效，跳过注册）"
        tl "node_ready" "$_role agent_id=$_aid (reused)"
        return
    fi
    # 一次性注册令牌（每个节点一枚；注册即消费）。
    _regtok="$(api POST /api/v1/agent-register-tokens \
        "{\"description\":\"first-diagnosis $_role\",\"ttl_hours\":4}" | jget data.token_value)"
    [ -n "$_regtok" ] || die "${_role}：一次性注册令牌铸造失败"
    _reg_body="{\"agent_uuid\":\"$_uuid\",\"hostname\":\"$_host\",\"ip\":\"$_ip\",\"mac\":\"$_mac\",\"os_name\":\"linux\",\"os_family\":\"linux\",\"arch\":\"arm64\",\"agent_version\":\"replay-feeder\"}"
    _reg_resp="$(curl -fsS -X POST "$SERVER/api/v1/agents/register" \
        -H "X-Register-Token: $_regtok" -H 'Content-Type: application/json' \
        -d "$_reg_body")"
    _aid="$(printf '%s' "$_reg_resp" | jget data.agent.id)"
    local _token _ruuid
    _token="$(printf '%s' "$_reg_resp" | jget data.agent_token)"
    _ruuid="$(printf '%s' "$_reg_resp" | jget data.agent.agent_uuid)"
    [ -n "$_aid" ] && [ -n "$_token" ] || die "${_role}：节点注册失败（MAC=${_mac}，uuid=${_uuid}）"
    [ -n "$_ruuid" ] || _ruuid="$_uuid"
    state_update "d['agents']['$_role'] = {'id': int('$_aid'), 'uuid': '$_ruuid',
        'mac': '$_mac', 'hostname': '$_host', 'token': '$_token'}"
    ok "$_role 节点就绪：agent_id=${_aid}（${_host}，MAC=${_mac}）"
    tl "node_ready" "$_role agent_id=$_aid"
}

ensure_rule() {
    RULE_ID="$(api GET "/api/v1/projects/$PROJECT_ID/alert-rules?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
hit = [r["id"] for r in (d.get("data") or {}).get("list") or [] if r.get("name") == "'"$RULE_NAME"'"]
print(hit[0] if hit else "")')"
    if [ -z "$RULE_ID" ]; then
        RULE_ID="$(api POST "/api/v1/projects/$PROJECT_ID/alert-rules" \
            "{\"name\":\"$RULE_NAME\",\"source\":\"metric\",\"kind\":\"$METRIC_THROTTLE\",\"comparator\":\"above\",\"threshold\":$ALERT_THRESHOLD,\"duration_sec\":60,\"severity\":\"warning\",\"cooldown_sec\":7200,\"auto_diagnose\":false,\"enabled\":true}" \
            | jget data.rule.id)"
        [ -n "$RULE_ID" ] || die "告警规则创建失败"
        tl "rule_created" "id=$RULE_ID"
    fi
    [ -n "$RULE_ID" ] || die "告警规则解析失败"
    ok "告警规则 id=${RULE_ID}（${RULE_NAME}：$METRIC_THROTTLE above ${ALERT_THRESHOLD}%）"
}

# ---- 告警 / 验证 / 诊断查询助手 ----
alerts_for_agent() { # <agent_id> [state] → list JSON
    local _q="agent_id=$1&page_size=100"
    [ -n "${2:-}" ] && _q="$_q&state=$2"
    api GET "/api/v1/projects/$PROJECT_ID/alerts?$_q" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(json.dumps((d.get("data") or {}).get("list") or []))'
}

# 回访时按登记编号读取详情，避免新一轮告警改变原结论，或将原记录挤出第一页。
replay_alerts() {
    local _saved
    _saved="$(state_get "alert_ids.$1")"
    if [ -n "$_saved" ]; then
        [[ "$_saved" =~ ^[1-9][0-9]*$ ]] || die "$1 组原告警编号无效"
        api GET "/api/v1/alerts/$_saved" | python3 -c 'import json,sys; print(json.dumps([json.load(sys.stdin)["data"]["alert"]]))'
    else
        alerts_for_agent "$2"
    fi
}

# The disposable project has one alert per (rule, agent, resource). Ambiguous
# matches and pre-A07 state must be reviewed before creating another task.
ensure_verification() {
    local _role="$1" _recover="${2:-}" _aid _alert _task_id _body _ref _pair
    _aid="$(state_get "agents.$_role.id")"
    [ -n "$_aid" ] || die "${_role}：缺少节点 ID"
    _alert="$(replay_alerts "$_role" "$_aid" | python3 "$BINDING_PY" alert "$STATE_FILE" "$_role")"
    [ -n "$_alert" ] || die "${_role}：找不到唯一告警"
    _ref="alert:$_alert"
    state_update "d.setdefault('alert_ids', {})['$_role'] = int('$_alert')"
    _task_id="$(state_get "verification_task_ids.$_role")"
    if [ -n "$_task_id" ] && [ "$_task_id" != "0" ]; then
        [[ "$_task_id" =~ ^[1-9][0-9]*$ ]] || die "${_role} 组原复测编号无效"
        _task_id="$(api GET "/api/v1/verification-tasks/$_task_id" | python3 "$BINDING_PY" detail "$STATE_FILE" "$_role")"
        [ -n "$_task_id" ] || die "${_role} 组原复测不存在"
    else
        _task_id="$(api GET "/api/v1/projects/$PROJECT_ID/verification-tasks?page=1&page_size=100" \
            | python3 "$BINDING_PY" task "$STATE_FILE" "$_role")"
    fi
    if [ -z "$_task_id" ]; then
        if [ "$_recover" = "recover-only" ]; then
            fail "${_role}：验证任务不存在且 --no-create 生效，未创建"
            return
        fi
        # auto_diagnose=false。A 的独立诊断在摘要单列，不能挂给其他节点或冒充告警自动诊断。
        _body="{\"agent_id\":$_aid,\"case_ref\":\"$_ref\",\"action\":\"第一次诊断回放 ${_role} 组\",
          \"baseline_window_sec\":$BASELINE_WINDOW,\"verify_after_sec\":$VERIFY_AFTER,\"verify_window_sec\":$VERIFY_WINDOW,
          \"selectors\":[{\"source\":\"metric\",\"name\":\"$METRIC_THROTTLE\",\"agg\":\"avg\"}],
          \"thresholds\":[{\"selector\":\"metric:$METRIC_THROTTLE:avg\",\"direction\":\"decrease\",\"min_pct\":20}]}"
        _task_id="$(api POST "/api/v1/projects/$PROJECT_ID/verification-tasks" "$_body" | jget data.task.id)"
        [[ "$_task_id" =~ ^[1-9][0-9]*$ ]] || die "${_role}：验证任务创建失败"
        tl "verification_created" "$_role id=$_task_id agent_id=$_aid alert_id=$_alert"
    fi
    _pair="$(api GET "/api/v1/alerts/$_alert" | jget data.alert.verification_task_id)"
    if [ "$_pair" != "$_task_id" ]; then
        # 详情快捷入口只指向末次复测。直接核对原任务的 case_ref，避免同编号多轮或翻页误判。
        [[ "$_pair" =~ ^[1-9][0-9]*$ ]] || die "${_role} 组原告警缺少关联复测"
        _pair="$(api GET "/api/v1/verification-tasks/$_task_id" | python3 "$BINDING_PY" detail "$STATE_FILE" "$_role")"
        [ "$_pair" = "$_task_id" ] || die "${_role} 组告警历史与复测编号不匹配"
    fi
    state_update "d['verification_task_ids']['$_role'] = int('$_task_id')"
    ok "${_role}：告警 $_alert → 验证 ${_task_id}（基线 ${BASELINE_WINDOW}s / 间隔 ${VERIFY_AFTER}s / 验证 ${VERIFY_WINDOW}s）"
}

# ensure_diagnosis：A 的诊断任务（回放档由 feeder 领取并回报）。缺则创建。
# stdout 只输出任务 id。
ensure_diagnosis() {
    local _aid _task_id
    _aid="$(state_get agents.A.id)"
    _task_id="$(state_get diag_task_id)"
    if [ -n "$_task_id" ] && [ "$_task_id" != "0" ]; then
        # 探活：已登记的任务必须仍可查询（跨会话可能已被清理）。
        if api GET "/api/v1/diagnosis-tasks/$_task_id" >/dev/null 2>&1; then
            printf '%s' "$_task_id"
            return
        fi
        _task_id=""
    fi
    _task_id="$(api POST "/api/v1/projects/$PROJECT_ID/diagnosis-tasks" \
        "{\"agent_id\":$_aid,\"template\":\"$DIAG_TEMPLATE\",\"duration_sec\":30,\"approved\":true}" \
        | jget data.task.id)"
    [ -n "$_task_id" ] || die "诊断任务创建失败"
    state_update "d['diag_task_id'] = int('$_task_id')"
    tl "diagnosis_created" "id=$_task_id agent_id=$_aid template=$DIAG_TEMPLATE"
    printf '%s' "$_task_id"
}

# wait_diagnosis：等诊断任务终态（feeder 回报），超时返回非零。
wait_diagnosis() {
    local _task_id="$1" _deadline=$(( $(now_s) + DIAG_DEADLINE )) _st=""
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _st="$(api GET "/api/v1/diagnosis-tasks/$_task_id" | jget data.task.status || true)"
        case "$_st" in
            succeeded|failed|canceled) printf '%s' "$_st"; return 0 ;;
        esac
        sleep 5
    done
    printf '%s' "${_st:-unknown}"
    return 1
}

# wait_verification_running <role>：等基线采集完成（pending → running）。
wait_verification_running() {
    local _role="$1" _task_id _deadline=$(( $(now_s) + BASELINE_WAIT )) _st=""
    _task_id="$(state_get "verification_task_ids.$_role")"
    [ -n "$_task_id" ] && [ "$_task_id" != "0" ] || return 1
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _st="$(api GET "/api/v1/verification-tasks/$_task_id" | jget data.task.status || true)"
        case "$_st" in
            running|succeeded|failed|inconclusive|canceled) printf '%s' "$_st"; return 0 ;;
        esac
        sleep 5
    done
    printf '%s' "${_st:-unknown}"
    return 1
}

wait_alerts_firing() {
    echo "== 等告警触发（上限 ${UP_ALERT_TIMEOUT}s；评估周期=服务端 ALERT_EVAL_INTERVAL_SEC，默认 60s）=="
    # 统计口径：本项目出现过的告警实例（不限 firing）——D 组在评估周期较短时
    # 可能先触发又在回落窗内自动恢复，只数 firing 会误判为未触发。
    local _deadline=$(( $(now_s) + UP_ALERT_TIMEOUT )) _count _fired=""
    while [ "$(now_s)" -lt "$_deadline" ]; do
        _fired="$(api GET "/api/v1/projects/$PROJECT_ID/alerts?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
lst = (d.get("data") or {}).get("list") or []
agents = {str(a.get("agent_id")): a.get("state") for a in lst}
print(",".join(k + ":" + v for k, v in sorted(agents.items())))' || true)"
        _count=0
        # 注意尾行无换行：printf 必须带 \n，否则 wc -l 少算最后一项（首跑实证）。
        [ -n "$_fired" ] && _count=$(printf '%s\n' "$_fired" | tr ',' '\n' | wc -l | tr -d ' ')
        if [ "${_count:-0}" -ge 4 ]; then
            ok "四个演示节点告警均已触发（agent_id:state = ${_fired}）"
            tl "alerts_fired" "agents=${_fired}"
            return 0
        fi
        sleep 10
    done
    fail "等告警触发超时（${UP_ALERT_TIMEOUT}s，已触发：${_fired:-无}）"
    return 1
}

# ---- 子命令主体 ----

cmd_up() {
    # 归属预检在写 state.json 之前：存活的 feeder 必须钉死在同一服务端，
    # 否则本轮 up 会覆盖它的 state 并把它劫持到别的目标（复测实证）。
    check_feeder_ownership
    require_auth
    echo "== 1. 示例项目（隔离：独立项目，不动已有规则与节点）=="
    ensure_project
    echo "== 2. 演示节点注册（A 改善 / B 不变 / C 缺测 / D 反例）=="
    state_update "d.setdefault('agents', {}); d.setdefault('verification_task_ids', {}); d['diag_task_id'] = d.get('diag_task_id', 0)"
    ensure_node A "$NODE_A_HOST" "$NODE_A_MAC" "$NODE_A_IP" "$NODE_A_UUID"
    ensure_node B "$NODE_B_HOST" "$NODE_B_MAC" "$NODE_B_IP" "$NODE_B_UUID"
    ensure_node C "$NODE_C_HOST" "$NODE_C_MAC" "$NODE_C_IP" "$NODE_C_UUID"
    ensure_node D "$NODE_D_HOST" "$NODE_D_MAC" "$NODE_D_IP" "$NODE_D_UUID"
    echo "== 3. 告警规则（仅作用于示例项目；auto_diagnose=false，AI 关闭）=="
    ensure_rule
    # 回放参数单源下发给 feeder（shell 常量 → state.json → feeder）。
    state_update "d['server'] = '$SERVER'; d['project_id'] = int('$PROJECT_ID'); d['rule_id'] = int('$RULE_ID'); d['admin_token'] = '$ADMIN_TOKEN'; d.setdefault('started_at', int('$(now_s)'))
d['replay'] = {'tick_sec': $TICK_SEC, 'heartbeat_every': $(( HEARTBEAT_SEC / TICK_SEC )),
  'verify_poll_every': 2, 'throttled': $THROTTLED, 'host_cpu': $HOST_CPU, 'runqlat_ms': $RUNQLAT_MS,
  'd_throttle0_sec': $D_THROTTLE0_SEC, 'd_dip_sec': $D_DIP_SEC,
  'metric_throttle': '$METRIC_THROTTLE', 'metric_host_cpu': '$METRIC_HOST_CPU',
  'metric_runqlat': '$METRIC_RUNQLAT',
  'tags': {'source': 'first-diagnosis-replay', 'dataset': '$FAULT_CLASS'}}"
    echo "== 4. 启动回放 feeder（回放声明：数据为标明来源的脱敏回放，非现场实测）=="
    start_feeder
    # 等告警触发是 up 的完成里程碑：超时 = up 未达成目标，按失败退出（非零），
    # 不静默带着「0 条告警」的状态把后续步骤当成功——排查线索：feeder 日志
    # （$STATE_DIR/feeder.log）、规则评估周期（ALERT_EVAL_INTERVAL_SEC）与
    # 节点准入状态（instances 列表 installed/allowed）。
    if ! wait_alerts_firing; then
        cat >&2 <<EOF

告警触发超时——up 以失败退出（资源已创建，保留现场以便排查）。排查线索：
  feeder 日志 $STATE_DIR/feeder.log；评估周期 ALERT_EVAL_INTERVAL_SEC；
  确认服务端时间与样本 ts 无大幅漂移。清理：bash $0 down
EOF
        exit 1
    fi
    cat <<EOF

示例已就绪。下一步（约 10 分钟内看到结论）：
  1. 打开控制台 → 项目「${DEMO_PROJECT}」→ 告警：四个节点的
     $METRIC_THROTTLE 告警已触发。
  2. 从 A 的告警详情进入同一资源的指标证据：$METRIC_THROTTLE 高
     （限流），而 $METRIC_HOST_CPU / $METRIC_RUNQLAT 低（主机整体空闲）
     ——这正是「服务很慢但 CPU 使用率不高」的容器配额限流特征。
  3. 在告警详情里显式创建验证（指标 ${METRIC_THROTTLE}、agg avg、方向
     decrease、min_pct 20、基线 ${BASELINE_WINDOW}s / verify_after ${VERIFY_AFTER}s / 验证 ${VERIFY_WINDOW}s），然后：
        bash $0 lift        # 撤除示例限制（A 切健康回放）
  4. C 的验证创建后 feeder 会自动停止其上报（缺测组）；D 等告警自行
     恢复、指标回到限流后再创建（反例组）。
  5. 汇总核对：bash $0 verify ；停止与清理：bash $0 down
EOF
    tl "up_done" "project=$PROJECT_ID rule=$RULE_ID"
}

cmd_status() {
    if [ ! -f "$STATE_FILE" ]; then
        echo "状态：未初始化（先运行 first-diagnosis.sh up）"
        return
    fi
    require_auth
    local _feeder="停止" _lifted="否" _cstop="否"
    feeder_alive && _feeder="运行中（pid $(cat "$FEEDER_PID_FILE")）"
    flag_has lifted && _lifted="是"
    flag_has c_stop && _cstop="是"
    echo "服务端：${SERVER}（/health $(curl -fsS "$SERVER/health" >/dev/null 2>&1 && echo 可达 || echo 不可达)）"
    echo "示例项目：$(state_get project_id || echo '?')（${DEMO_PROJECT}）；告警规则：$(state_get rule_id || echo '?')"
    printf '%s\n' "$(python3 -c '
import json
d = json.load(open("'"$STATE_FILE"'"))
for r, a in sorted((d.get("agents") or {}).items()):
    print("节点 %s：agent_id=%s %s" % (r, a.get("id"), a.get("hostname")))')"
    echo "回放 feeder：${_feeder}；A 已撤除限制：${_lifted}；C 已停止上报：$_cstop"
    PROJECT_ID="$(state_get project_id)"
    local _firing=""
    _firing="$(api GET "/api/v1/projects/$PROJECT_ID/alerts?state=firing&page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
lst = (d.get("data") or {}).get("list") or []
print(",".join(str(a.get("agent_id")) for a in lst))' || true)"
    echo "当前 firing 告警（agent_id）：${_firing:-无}"
    echo "验证任务：$(python3 -c '
import json
d = json.load(open("'"$STATE_FILE"'"))
v = d.get("verification_task_ids") or {}
print(" ".join("%s=%s" % (k, v) for k, v in sorted(v.items())) or "未创建")')"
    echo "控制台入口：浏览器打开 ${SERVER}（前端域名以部署为准）→ 项目 $DEMO_PROJECT → 告警"
}

cmd_lift() {
    [ -f "$STATE_FILE" ] || die "先运行 up"
    require_auth
    # 从状态文件恢复 API 所需标识（单独执行 lift 时 shell 里没有这些变量；
    # set -u 下引用未赋值变量直接崩溃——实跑教训，deploy#33）。
    PROJECT_ID="$(state_get project_id)"
    RULE_ID="$(state_get rule_id)"
    [ -n "$PROJECT_ID" ] && [ -n "$RULE_ID" ] || die "状态文件缺 project/rule 标识（重跑 up）"
    if flag_has lifted; then
        ok "A 的限制已撤除（健康回放进行中），无需重复"
        return
    fi
    echo "== 撤除示例限制（A → 健康回放）=="
    # A 的验证任务不存在时自动创建（等价于在告警详情里显式创建）；
    # 存在但未采基线则等 running —— 基线必须在限流态采到，否则验证无改善。
    ensure_verification A
    local _st
    if _st="$(wait_verification_running A)"; then
        ok "A 的验证基线已采到（status=${_st}）——现在撤除限制"
    else
        die "等待 A 验证基线超时（status=${_st:-无}）；请先在控制台确认验证任务已创建"
    fi
    flag_set lifted
    state_update "d['lifted_at'] = int('$(now_s)')"
    tl "lift" "A switched to healthy replay"
    ok "已撤除示例限制：A 数据源切到健康回放（$METRIC_THROTTLE → 0）"
    echo "   观察点：A 的新样本（实例详情指标曲线）与验证任务 verdict（约 $((VERIFY_AFTER + VERIFY_WINDOW + 30))s 后出结论）"
}

cmd_verify() {
    [ -f "$STATE_FILE" ] || die "先运行 up"
    require_auth
    PROJECT_ID="$(state_get project_id)"
    RULE_ID="$(state_get rule_id)"
    [ -n "$PROJECT_ID" ] && [ -n "$RULE_ID" ] || die "状态文件缺 project/rule（重跑 up）"
    feeder_alive || fail "回放 feeder 未在运行（数据已停更；如需继续演示请重跑 up）"

    echo "== 1. 诊断任务（A 节点，回放档由 feeder 领取并回报）=="
    DIAG_ID="$(ensure_diagnosis)"
    DIAG_STATUS="$(wait_diagnosis "$DIAG_ID" || true)"
    case "$DIAG_STATUS" in
        succeeded) ok "诊断任务 id=$DIAG_ID 状态 ${DIAG_STATUS}（agent_id=$(state_get agents.A.id)）" ;;
        "") fail "诊断任务 id=$DIAG_ID 未在 ${DIAG_DEADLINE}s 内收到回报（feeder 是否在跑？）" ;;
        *) fail "诊断任务 id=$DIAG_ID 状态异常：$DIAG_STATUS" ;;
    esac

    if [ "$ENSURE_CREATE" = 1 ]; then
        echo "== 2. 验证任务补建（幂等；等价于在告警详情里显式创建）=="
        ensure_verification B
        ensure_verification C
        ensure_verification A
    else
        echo "== 2. 验证任务补建跳过（--no-create：仅登记已有任务）=="
        for _r in A B C D; do
            ensure_verification "$_r" recover-only
        done
    fi

    if [ "$AUTO_LIFT" = 1 ]; then
        echo "== 3. 撤除示例限制（若尚未撤除）=="
        if flag_has lifted; then
            ok "A 的限制已撤除，跳过"
        else
            if _st="$(wait_verification_running A)"; then
                flag_set lifted
                state_update "d['lifted_at'] = int('$(now_s)')"
                tl "lift" "auto-lift inside verify"
                ok "A 的验证基线已采到（status=${_st}），已撤除限制（A → 健康回放）"
            else
                fail "等待 A 验证基线超时（status=${_st:-无}），未撤除限制"
            fi
        fi
    fi

    echo "== 4. D 组：等告警自行恢复且回到限流（feeder 时间线 ${D_THROTTLE0_SEC}+${D_DIP_SEC}s）=="
    # 创建时机必须等 feeder 进入 phase3（flags/d_back，feeder 写）：若在回落窗
    # 内创建，D 的基线（限流）与验证窗（回落）会给出 succeeded 假象——正是
    # 本组要证伪的「告警恢复=已修复」（复跑实证）。
    local _d_deadline=$(( $(now_s) + VERIFY_DEADLINE )) _d_back=0
    while [ "$(now_s)" -lt "$_d_deadline" ]; do
        local _d_alerts
        _d_alerts="$(alerts_for_agent "$(state_get agents.D.id)" resolved)"
        if [ -n "$(printf '%s' "$_d_alerts" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))')" ] && [ "$(printf '%s' "$_d_alerts" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))')" -gt 0 ] && flag_has d_back; then
            # 告警已恢复 + feeder 已回到限流态；再以最近样本佐证（30s 窗 max）。
            local _d_latest
            _d_latest="$(api GET "/api/v1/projects/$PROJECT_ID/metrics?agent_id=$(state_get agents.D.id)&metric=$METRIC_THROTTLE&from=$(( $(now_s) - 30 ))&to=$(now_s)&limit=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
rows = (d.get("data") or {}).get("list") or []
vals = [r.get("value", 0) for r in rows]
print(max(vals) if vals else "")' || true)"
            if [ -n "$_d_latest" ] && python3 -c "import sys; sys.exit(0 if float('${_d_latest:-0}') >= $ALERT_THRESHOLD else 1)"; then
                _d_back=1
                ok "D 告警已恢复且回到限流态（最新 ${_d_latest}%，d_back 旗标在场）——现在创建 D 的验证"
                break
            fi
        fi
        sleep 10
    done
    if [ "$_d_back" = 1 ]; then
        if [ "$ENSURE_CREATE" = 1 ]; then
            ensure_verification D
        else
            ensure_verification D recover-only
        fi
    else
        fail "D 未在 ${VERIFY_DEADLINE}s 内满足「告警恢复 + 指标回限流」（需服务端 ALERT_AUTO_RESOLVE=true）；D 的验证任务未创建"
    fi

    echo "== 5. 等验证结论（上限 ${VERIFY_DEADLINE}s）=="
    declare -a ROLES=(A B C D)
    local _role _tid _st _end=$(( $(now_s) + VERIFY_DEADLINE ))
    # VERDICT_* 全部经 eval 间接引用（bash 3.2 无 nameref），不做预声明。
    while [ "$(now_s)" -lt "$_end" ]; do
        local _done=1
        for _role in "${ROLES[@]}"; do
            _tid="$(state_get "verification_task_ids.$_role")"
            [ -n "$_tid" ] && [ "$_tid" != "0" ] || { _done=0; continue; }
            _st="$(api GET "/api/v1/verification-tasks/$_tid" | jget data.task.status || true)"
            case "$_st" in
                succeeded|failed|inconclusive|canceled)
                    eval "VERDICT_$_role='$_st'"
                    ;;
                *) _done=0 ;;
            esac
        done
        [ "$_done" = 1 ] && break
        sleep 10
    done
    for _role in "${ROLES[@]}"; do
        eval "_v=\"\${VERDICT_$_role:-}\""
        tl "verdict" "$_role=$_v"
        echo "   $_role 结论：${_v:-未出（超时/缺任务）}"
    done

    echo "== 6. 关联与结论核对（只凭 ID）=="
    verify_assertions

    write_summary
    if [ "$FAILURES" -gt 0 ]; then
        echo "== 第一次诊断自动核对：失败 $FAILURES 项（现场 ${OUT_DIR}）=="
        exit 1
    fi
    echo "== 第一次诊断自动核对通过（A/B/C/D 四组 + 关联核对全过；summary：$OUT_DIR/first-diagnosis-summary.json）=="
}

verify_assertions() {
    local _role _aid _uuid _alerts _v
    for _role in A B C D; do
        eval "_v=\"\${VERDICT_$_role:-}\""
        _aid="$(state_get "agents.$_role.id")"
        _uuid="$(state_get "agents.$_role.uuid")"
        # 告警 ↔ 节点（ID 关联）：该 agent 的告警必须挂在本演示规则下。
        _alerts="$(replay_alerts "$_role" "$_aid")"
        printf '%s' "$_alerts" | python3 "$BINDING_PY" alert "$STATE_FILE" "$_role" >/dev/null || die "$_role 组原告警不匹配"
        local _alert_hit
        _alert_hit="$(printf '%s' "$_alerts" | python3 -c '
import json, sys
lst = json.load(sys.stdin)
rule = int("'"$RULE_ID"'")
hit = [a for a in lst if int(a.get("rule_id", 0)) == rule]
res = {str(a.get("resource_id")) for a in hit}
gap = bool(hit) and all(a.get("state") == "firing" and a.get("evaluation_status") == "no_data"
                       and a.get("last_sample_unix", 0) > 0 and not a.get("resolved_at") for a in hit)
observed = any(a.get("state") == "resolved" and a.get("resolution_reason") == "observed"
               and a.get("resolved_at") for a in hit)
print(json.dumps({"gap": gap, "observed": observed, "n": len(hit), "states": sorted({a.get("state", "") for a in hit}),
                  "resource_ok": all(r == "'"$_uuid"'" for r in res) if res else False}))')"
        local _n _states _res_ok
        _n="$(printf '%s' "$_alert_hit" | jget n)"
        _states="$(printf '%s' "$_alert_hit" | jget states)"
        _res_ok="$(printf '%s' "$_alert_hit" | jget resource_ok)"
        if [ "${_n:-0}" -ge 1 ] && [ "$_res_ok" = "True" ]; then
            ok "${_role}：告警 ↔ 节点关联成立（rule_id=$RULE_ID agent_id=$_aid resource_id=${_uuid}，states=${_states}）"
        else
            fail "${_role}：告警关联缺口（命中 $_n 条，resource_ok=${_res_ok}）"
        fi
        # 验证 ↔ 节点（ID 关联）。
        local _tid _vres
        _tid="$(state_get "verification_task_ids.$_role")"
        if [ -n "$_tid" ] && [ "$_tid" != "0" ]; then
            _vres="$(api GET "/api/v1/verification-tasks/$_tid" | python3 "$BINDING_PY" detail "$STATE_FILE" "$_role")"
            if [ "$_vres" = "$_tid" ]; then
                ok "$_role 组已按告警编号、原节点与采样指标核对任务 #$_tid"
            else
                fail "$_role 组的复测与原告警不一致"
            fi
        else
            fail "${_role}：验证任务缺失（未创建）"
        fi
        # 结论断言。
        case "$_role" in
            A) [ "$_v" = "succeeded" ] && ok "A（改善组）结论 succeeded ✓" || fail "A（改善组）应为 succeeded，实际 ${_v:-无}" ;;
            B) [ "$_v" = "failed" ] && ok "B（对照组）结论 failed ✓" || fail "B（对照组）应为 failed，实际 ${_v:-无}" ;;
            C)
                [ "$(printf '%s' "$_alert_hit" | jget gap)" = "True" ] \
                    && ok "C 缺测时告警保持 firing，标记 no_data 且保留最后样本时间" \
                    || fail "C 缺测时告警应为 firing + no_data，且无恢复时间"
                [ "$_v" = "inconclusive" ] && ok "C（缺测组）结论 inconclusive ✓" || fail "C（缺测组）应为 inconclusive，实际 ${_v:-无}" ;;
            D)
                [ "$_v" = "failed" ] && ok "D（反例组）结论 failed ✓" || fail "D 回到限流后应为 failed，实际 ${_v:-无}。缺测时请保留原结果、恢复上报并重试原任务"
                # D 额外断言：告警已恢复 且 验证不是 succeeded。
                if [ "$(printf '%s' "$_alert_hit" | jget observed)" = "True" ]; then
                    ok "D：原告警已用新样本确认恢复，复测仍失败，不能只凭告警恢复判定处理有效"
                else
                    fail "D 缺少新样本恢复记录。请开启 ALERT_AUTO_RESOLVE 并重新回放，人工关闭不能代替恢复"
                fi
                ;;
        esac
    done
    # A 的新样本与前后对比（lift 后存在低于阈值的健康样本）。
    local _lifted_at _new_max
    _lifted_at="$(state_get lifted_at)"
    if [ -n "$_lifted_at" ] && [ "$_lifted_at" != "0" ]; then
        _new_max="$(api GET "/api/v1/projects/$PROJECT_ID/metrics?agent_id=$(state_get agents.A.id)&metric=$METRIC_THROTTLE&from=$_lifted_at&to=$(now_s)&limit=1000" | python3 -c '
import json, sys
d = json.load(sys.stdin)
rows = (d.get("data") or {}).get("list") or []
vals = [r.get("value", 0) for r in rows]
print(max(vals) if vals else "")' || true)"
        if [ -n "$_new_max" ] && python3 -c "import sys; sys.exit(0 if float('${_new_max:-999}') < $ALERT_THRESHOLD else 1)"; then
            ok "A 前后对比：撤除限制后新样本 max=${_new_max}% < 阈值 ${ALERT_THRESHOLD}%（回放数据的前后对比成立）"
        else
            fail "A 前后对比缺口：撤除限制后未见低于阈值的健康样本（max=${_new_max:-无}）"
        fi
    else
        note "A 前后对比缺口：lift 未执行（lifted_at 缺失）"
    fi
    # 诊断任务 ↔ 节点（ID 关联）。
    local _diag_id _dstats
    _diag_id="$(state_get diag_task_id)"
    if [ -n "$_diag_id" ] && [ "$_diag_id" != "0" ]; then
        _dstats="$(api GET "/api/v1/diagnosis-tasks/$_diag_id" | python3 -c '
import json, sys
d = json.load(sys.stdin)
t = (d.get("data") or {}).get("task") or {}
print(json.dumps({"agent_id": t.get("agent_id"), "status": t.get("status"), "template": t.get("template"),
                  "resource_id": t.get("resource_id"), "project_id": t.get("project_id"), "attempt_id": t.get("attempt_id")}))')"
        local _daid _dst
        _daid="$(printf '%s' "$_dstats" | jget agent_id)"
        _dst="$(printf '%s' "$_dstats" | jget status)"
        if [ "$_daid" = "$(state_get agents.A.id)" ] && [ "$(printf '%s' "$_dstats" | jget resource_id)" = "$(state_get agents.A.uuid)" ] && [ "$(printf '%s' "$_dstats" | jget project_id)" = "$PROJECT_ID" ]; then
            local _attempt
            _attempt="$(printf '%s' "$_dstats" | jget attempt_id)"
            [[ "$_attempt" =~ ^[1-9][0-9]*$ ]] || die "诊断尝试编号缺失"
            state_update "d['diagnosis_attempt_id'] = int('$_attempt')"
            ok "诊断任务 ↔ 节点关联成立（task_id=$_diag_id agent_id=$_daid template=$(printf '%s' "$_dstats" | jget template) status=${_dst}）"
        else
            fail "诊断任务关联缺口（agent_id=${_daid}，应为 $(state_get agents.A.id)）"
        fi
    else
        note "诊断任务缺口：未创建（--no-create 或前置失败）"
    fi
}

write_summary() {
    python3 - "$OUT_DIR/first-diagnosis-summary.json" "$STATE_FILE" "$OUT_DIR" "$FAILURES" <<'PYEOF'
import json, os, sys, datetime
out_path, state_path, out_dir, failures = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
state = json.load(open(state_path))
# 摘要留档脱敏：agent 接入令牌与管理员凭据不入 summary（state.json 已 0700）。
for agent in (state.get("agents") or {}).values():
    agent.pop("token", None)
state.pop("admin_token", None)
timeline = []
tp = os.path.join(out_dir, "timeline.log")
if os.path.isfile(tp):
    for line in open(tp, encoding="utf-8"):
        parts = line.rstrip("\n").split("|", 2)
        timeline.append({"ts": parts[0], "event": parts[1], "detail": parts[2] if len(parts) > 2 else ""})
summary = {
    "issue": "tuxbuddy/deploy#33",
    "fault_class": "cgroup-cpu-throttling",
    "generated_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "replay_notice": "回放数据 / 未启用 AI / 非现场实测（演示节点由脚本扮演，tags source=first-diagnosis-replay）",
    "server": state.get("server"),
    "project_id": state.get("project_id"),
    "rule_id": state.get("rule_id"),
    "agents": state.get("agents"),
    "diagnosis_task_id": state.get("diag_task_id"),
    "alert_ids": state.get("alert_ids"),
    "diagnosis_attempt_id": state.get("diagnosis_attempt_id"),
    "verification_task_ids": state.get("verification_task_ids"),
    "alert_ids": state.get("alert_ids"),
    "lifted_at": state.get("lifted_at", 0),
    "timeline_utc": timeline,
    "artifacts_dir": out_dir,
}
summary["failures"] = failures
summary["verdict"] = "PASS" if failures == 0 else "FAIL"
with open(out_path, "w") as f:
    json.dump(summary, f, ensure_ascii=False, indent=2)
print("summary ->", out_path)
PYEOF
}

cmd_down() {
    echo "== 停止与清理（含上次中断残留）=="
    stop_feeder
    if [ ! -f "$STATE_FILE" ]; then
        # 状态丢失：尝试按固定项目名兜底清理。
        require_auth
        PROJECT_ID="$(api GET "/api/v1/projects?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
hit = [p["id"] for p in (d.get("data") or {}).get("list") or [] if p.get("name") == "'"$DEMO_PROJECT"'"]
print(hit[0] if hit else "")')"
        [ -n "$PROJECT_ID" ] || { ok "未发现示例资源（${DEMO_PROJECT}），无需清理"; return; }
        ok "按项目名找回示例项目 id=${PROJECT_ID}（状态文件缺失，走兜底清理）"
    else
        require_auth
        PROJECT_ID="$(state_get project_id)"
    fi
    # 先人工关闭全部开口告警，再删规则 → 节点 → 项目。
    local _open_ids
    _open_ids="$(api GET "/api/v1/projects/$PROJECT_ID/alerts?state=firing&page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(" ".join(str(a["id"]) for a in (d.get("data") or {}).get("list") or []))' || true)"
    for _id in $_open_ids; do
        api POST "/api/v1/alerts/$_id/resolve" >/dev/null 2>&1 || true
    done
    [ -n "${_open_ids// /}" ] && ok "开口告警已人工关闭（${_open_ids}）" || ok "无开口告警"
    # 删除演示规则（按固定名，含上次中断残留）。
    local _rule_ids
    _rule_ids="$(api GET "/api/v1/projects/$PROJECT_ID/alert-rules?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(" ".join(str(r["id"]) for r in (d.get("data") or {}).get("list") or [] if r.get("name") == "'"$RULE_NAME"'"))' || true)"
    for _id in $_rule_ids; do
        api DELETE "/api/v1/alert-rules/$_id" >/dev/null 2>&1 || true
    done
    [ -n "${_rule_ids// /}" ] && ok "演示告警规则已删除（${_rule_ids}）" || ok "无演示规则"
    # 删除演示节点（按固定 MAC；含状态文件丢失场景的按项目全列兜底）。
    local _agent_ids
    _agent_ids="$(api GET "/api/v1/projects/$PROJECT_ID/instances?page_size=100" | python3 -c '
import json, sys
d = json.load(sys.stdin)
want = {"'"$NODE_A_MAC"'", "'"$NODE_B_MAC"'", "'"$NODE_C_MAC"'", "'"$NODE_D_MAC"'"}
print(" ".join(str(a["id"]) for a in (d.get("data") or {}).get("list") or [] if str(a.get("mac", "")).lower() in want))' || true)"
    for _id in $_agent_ids; do
        api DELETE "/api/v1/agents/$_id" >/dev/null 2>&1 || true
    done
    [ -n "${_agent_ids// /}" ] && ok "演示节点已删除（${_agent_ids}）" || ok "无演示节点"
    # 删除示例项目（节点清空后才被允许；历史告警/验证任务行随项目删除不再可达）。
    if api_try DELETE "/api/v1/projects/$PROJECT_ID" >/dev/null 2>&1; then
        ok "示例项目已删除（id=${PROJECT_ID}；其下告警/验证/诊断记录不再可达）"
    else
        fail "示例项目删除失败（仍有节点/仓库未清空；可手动检查项目 ${PROJECT_ID}）"
    fi
    rm -f "$STATE_FILE"
    flag_clear lifted; flag_clear c_stop; flag_clear stop; flag_clear no_diag; flag_clear d_back
    tl "down_done" "project=$PROJECT_ID"
    echo "== 清理完成；复跑：bash $0 up =="
}

echo "== first-diagnosis（${CMD}）：场景 ${FAULT_CLASS}，项目 ${DEMO_PROJECT}，服务端 $SERVER =="
tl "cmd_$CMD" "server=$SERVER"
note "cmd=$CMD server=$SERVER state=$STATE_FILE out=$OUT_DIR"

case "$CMD" in
    up)     cmd_up ;;
    status) cmd_status ;;
    lift)   cmd_lift ;;
    verify) cmd_verify ;;
    down)   cmd_down ;;
    *) die "未知子命令 $CMD" ;;
esac
