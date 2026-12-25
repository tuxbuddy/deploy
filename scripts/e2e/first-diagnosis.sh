#!/usr/bin/env bash
# 第一次诊断演示 e2e（tuxbuddy/deploy#33）：让新用户在隔离示例里完成
#   「服务很慢，CPU 使用率却不高」的第一次 Linux 告警诊断与复测。
#
# 场景：容器被 cgroup CPU 配额限流而主机整体空闲。稳定故障编号沿用
#   ai-service 故障夹具类别名 cgroup-cpu-throttling（年度故障集可对应）。
#
# 形态：脚本面向【已安装的 manage-service】工作，不自带栈——compose /
#   k8s / 二进制部署都能用。脚本扮演 4 个演示节点（回放档），把标明来源的
#   脱敏回放数据经 agent 接入面 HTTP API 推给控制面；创建的资源全部带固定
#   标识（独立项目 first-diagnosis-demo），不改任何已有规则或纳管节点。
#
# 子命令：
#   up       创建示例项目/4 个演示节点/告警规则，启动回放 feeder，等告警触发
#   status   显示阶段与控制台入口
#   lift     撤除示例限制（A 节点数据源切到健康回放；先等 A 的验证基线采到）
#   verify   自动核对告警/诊断/验证的主机与任务关联（只凭 ID），断言
#            A 改善 / B 不变 / C 缺测 / D 告警恢复但验证不成立，出 UTC
#            时间线 summary JSON；缺失环节如实标注缺口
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
# 回放档（默认）全程关闭 AI：规则 auto_diagnose=false、不调用任何 AI 面。
# 实跑档（--live）：需要 Docker/容器运行时 + cgroup v2 + 提权，缺能力直接
#   报缺失原因退出，不静默退化成回放（当前版本未实现，见 live_plan）。
#
# API 依据（读 manage-service 源码确认，只读）：
#   POST /api/v1/auth/login                              控制台登录
#   POST /api/v1/projects                                建项目
#   POST /api/v1/projects/:id/agents/import              手工资产导入（MAC 锚）
#   POST /api/v1/agent-register-tokens                   一次性注册令牌
#   POST /api/v1/agents/register                         节点注册（MAC 认领入项目）
#   POST /api/v1/agents/:agent_id/heartbeat              心跳（X-Agent-Token）
#   POST /api/v1/agents/:agent_id/metrics                指标上报 {"samples":[...]}
#   POST/GET /api/v1/projects/:id/alert-rules            告警规则
#   GET /api/v1/projects/:id/alerts · GET /api/v1/alerts/:id  告警实例
#   POST /api/v1/projects/:id/diagnosis-tasks            诊断任务（agent 拉取/回报）
#   POST /api/v1/projects/:id/verification-tasks         验证任务（#117 窗口锚定）
#   GET /api/v1/verification-tasks/:id                   验证详情（verdict/证据）
#
# 约定沿用 outage-drill.sh / drilldown-inject.sh：ok/fail 只 echo、UTC 时间线、
# summary JSON、cleanup 收尾、set -euo pipefail。
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_ROOT="$ROOT/scripts/e2e/out"

# ---- 固定标识（幂等与清理的锚点；不要改，down 按这些标识回收）----
DEMO_PROJECT="first-diagnosis-demo"
FAULT_CLASS="cgroup-cpu-throttling"        # 稳定故障编号（ai-service corpus class）
METRIC_THROTTLE="cpu.cgroup_throttled_ratio"
METRIC_HOST_CPU="cpu.host_usage_percent"
METRIC_RUNQLAT="sched.runqlat_p99_ms"
RULE_NAME="demo-cpu-throttling"
NODE_A_HOST="demo-throttle-a"
NODE_B_HOST="demo-throttle-b"
NODE_C_HOST="demo-throttle-c"
NODE_D_HOST="demo-throttle-d"
NODE_A_IP="10.83.0.11"
NODE_B_IP="10.83.0.12"
NODE_C_IP="10.83.0.13"
NODE_D_IP="10.83.0.14"

# ---- 节奏参数（回放档）----
TICK_SEC=10             # 回放采样周期
HEARTBEAT_SEC=30        # 演示节点心跳周期（保持控制台「在线」观感）
BASELINE_WINDOW=120     # 验证基线窗（演示短窗：10 分钟内看到结论）
VERIFY_AFTER=60         # 基线 → 验证窗间隔
VERIFY_WINDOW=120       # 验证窗长
UP_ALERT_TIMEOUT=300    # up 阶段等告警触发的上限
THROTTLED=45            # 限流态 cpu.cgroup_throttled_ratio（%）
HOST_CPU=8              # 主机整体 CPU（%）：始终低——「主机空闲」反证
RUNQLAT_MS=0.8          # 主机 runqlat P99（ms）：始终低——排除主机饱和

# ---- D 节点时间线（feeder 内部，秒）：限流 → 短暂回落 → 回到限流 ----
D_THROTTLE0_SEC=150     # 开局限流时长（等告警触发并确认）
D_DIP_SEC=240           # 回落时长（≥2 轮评估未命中 → 告警自动恢复）

SERVER="${FIRST_DIAG_SERVER:-http://127.0.0.1:18080}"
ADMIN_USER="${FIRST_DIAG_ADMIN_USER:-admin}"
ADMIN_PASSWORD="${FIRST_DIAG_ADMIN_PASSWORD:-}"
ADMIN_TOKEN="${FIRST_DIAG_ADMIN_TOKEN:-}"
# 骨架提交：凭据仅检视是否在场（取值不回显），up 阶段消费。
CRED_MODE="none"
if [ -n "$ADMIN_TOKEN" ]; then CRED_MODE="token"
elif [ -n "$ADMIN_PASSWORD" ]; then CRED_MODE="password"
fi
LIVE=0

STATE_DIR="${FIRST_DIAG_STATE_DIR:-/tmp/manage-first-diagnosis}"
STATE_FILE="$STATE_DIR/state.json"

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
    sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        up|status|lift|verify|down) CMD="$1"; shift ;;
        --server) SERVER="${2:?--server 需要 URL}"; shift 2 ;;
        --live) LIVE=1; shift ;;
        --help|-h) usage ;;
        *) echo "未知参数：${1}（支持 up|status|lift|verify|down --server URL --live）" >&2; exit 1 ;;
    esac
done
[ -n "${CMD:-}" ] || { echo "缺少子命令：up|status|lift|verify|down" >&2; exit 1; }

command -v curl >/dev/null || die "需要 curl"
command -v python3 >/dev/null || die "需要 python3（JSON 取数）"

mkdir -p "$OUT_DIR"

# 实跑档（未实现，先立契约：缺能力必须显式报原因，不静默退化成回放）。
live_plan() {
    cat <<'EOF'
实跑档（--live）需要的能力/环境/资源（规划，当前版本未实现）：
  - 容器运行时（Docker 或兼容 CLI）+ cgroup v2 + 对目标容器的提权（cpu.max 写入）
  - 目标：在一台受管节点上对一个示例容器压低 cpu.max 制造真实节流，
    lift 阶段恢复 cpu.max；时长上限约 15 分钟（基线 120s + 验证窗 180s + 评估周期冗余）
  - 缺能力时行为：打印缺失项并退出，不静默退化成回放
EOF
}

case "$CMD" in
    up) ;;
    status) ;;
    lift) ;;
    verify) ;;
    down) ;;
    *) die "未知子命令 $CMD" ;;
esac

if [ "$LIVE" = 1 ]; then live_plan; die "实跑档未实现（本次会话交付回放档）"; fi

echo "== first-diagnosis（$CMD）：场景 $FAULT_CLASS，项目 $DEMO_PROJECT =="
echo "   演示节点：$NODE_A_HOST（改善）$NODE_B_HOST（不变）$NODE_C_HOST（缺测）$NODE_D_HOST（反例）"
echo "   节点 IP：$NODE_A_IP $NODE_B_IP $NODE_C_IP $NODE_D_IP"
echo "   指标面：告警指标 $METRIC_THROTTLE；反证指标 $METRIC_HOST_CPU / $METRIC_RUNQLAT"
echo "   告警规则：$RULE_NAME（above ${THROTTLED}%）；反证常量 host_cpu=${HOST_CPU}% runqlat=${RUNQLAT_MS}ms"
echo "   回放节奏 ${TICK_SEC}s，心跳 ${HEARTBEAT_SEC}s；管理员 ${ADMIN_USER}（凭据形态 ${CRED_MODE}，取值不回显）"
echo "   验证窗口：基线 ${BASELINE_WINDOW}s / 间隔 ${VERIFY_AFTER}s / 验证 ${VERIFY_WINDOW}s（演示短窗）"
echo "   D 时间线：限流 ${D_THROTTLE0_SEC}s → 回落 ${D_DIP_SEC}s → 回到限流（告警自动恢复需 ALERT_AUTO_RESOLVE）"
echo "   up 等告警上限 ${UP_ALERT_TIMEOUT}s"
tl "cmd_$CMD" "server=$SERVER"
note "cmd=$CMD server=$SERVER state=$STATE_FILE out=$OUT_DIR"
# TODO(#33)：up/status/lift/verify/down 主体在后续提交实现（本提交先立骨架与契约）。
echo "（骨架提交：子命令主体后续提交实现）"
