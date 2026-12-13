#!/usr/bin/env bash
# ebpf-kernel-matrix.sh — 多内核 eBPF 集成测试矩阵（issue manage#4，VM 级）。
#
# 为什么是 VM：容器共享宿主机内核，覆盖不了 4.19 / 5.10 / 6.x 的 eBPF 加载与
# 降级行为；本脚本用 QEMU 起 2 个云镜像档位（有 /dev/kvm 自动用 KVM 加速，
# 否则软件仿真 -accel tcg 兜底）：
#
#   old  Debian 11（内核 5.10，ringbuf 有 / BTF 视构建可能在）——「降级档」：
#        无 BTF 依赖的基线探针（sched_runqlat / blockio_latency，经典
#        tracepoint，4.19+）必须 attach；BTF 依赖探针按 sensor 结构化决策
#        降级，降级必须可见（doctor 决策 + probe.status 事件留证据）。
#   new  Ubuntu 24.04（内核 6.8）——「全量档」：doctor 判定可用的探针全部
#        attach（attach 失败即 FAIL——矩阵的职责就是抓这类内核相关回归）。
#
# 每个 VM 内的验证（对应 issue 验收）：
#   1) ebpf_sensor -doctor        → 能力探测 JSON（bpf_syscall/btf/ringbuf/…）
#                                    与每探针 enabled/quality/transport/reason 决策；
#   2) ebpf_sensor -probe all -ttl → 探针 attach，按行输出 probe.status；
#      就绪等待：直到每个「doctor 判可用且 runner 已实现」的探针都产出终态
#      事件（started/failed/skipped），或窗口（--probe-window，默认 25s）用尽；
#   3) kill -9（SIGKILL，刻意不走优雅卸载路径）→ bpftool prog/map 与基线对拍，
#      断言无残留（残留 id 非空即失败，退出码非零）；
#   4) 正确性场景对账（correctness-scenarios.sh，manage-agent #46/#47/#48，
#      位于兄弟仓检出 plugins/ebpf-sensor/scripts/，随传感器二进制一起 scp 进
#      VM）：fio 经 apt 安装（装不上降级脚本内置 dd 回退，不判失败）→
#      PROBE=blockio/vfs/irq 逐场景跑 DURATION=30s 负载 → 分别与
#      /proc/diskstats、pgmajfault、/proc/softirqs+/proc/interrupts 差值对账
#      → assertions.txt 记 ok/FAIL CORRECTNESS 行（场景 SKIP 只记不败档）。
#
# 判定语义（逐探针对账，不硬编码数量等式——探针集合随上游演进自动适应）：
#   doctor(enabled)  + started 事件            → PASS-ATTACHED（真 attach）
#   doctor(enabled)  + failed(reason) 事件     → FAIL（预期 attach 却加载失败）
#   doctor(enabled)  + 无事件且 runner 已实现   → FAIL（窗口内状态缺失）
#   doctor(enabled)  + 无事件且 runner 未实现   → NOTE（上游未接入，不对账）
#   doctor(disabled) + skipped/failed(reason)  → PASS-DEGRADED（结构化降级）
#   doctor(disabled) + 无事件                  → PASS-DEGRADED（记录 doctor reason）
#   事件出现 doctor 未列出的探针               → NOTE（口径漂移提示）
# runner「已实现」判定：runner-started 事件的短名列表（sched/blockio/…）与
# doctor plan 名做前缀匹配（sched_runqlat ⊂ sched…）。旧档额外要求两个基线
# 探针 ATTACHED；全量档要求至少 1 个 attach 且无 FAIL。
#
# 正确性场景判定（assertions.txt 的 CORRECTNESS 行由主机侧 assert_tier 解析，
# 与 attach/degraded/fail/note 计数并列进 summary.json 的
# correctness_ok/correctness_fail）：
#   ok   CORRECTNESS <probe> … → correctness_ok（含场景 SKIP，不败档）
#   FAIL CORRECTNESS <probe> … → correctness_fail，档位必败
#   info/NOTE CORRECTNESS …    → 仅证据（如 fio 装不上降级 dd 回退的说明）
# 场景脚本退出码：0=全过（SKIP 不计失败）→ok；1=对账 FAIL→FAIL；2=环境错→FAIL。
#
# 证据（artifact）：$OUT/evidence/<tier>/ebpf-matrix/ 下 doctor.json / probe.out /
# bpftool-{prog,map}-{baseline,during,after}.txt / kernel.txt / assertions.txt /
# correctness-<probe>.txt（场景日志+对账明细）与 correctness/<probe>/（场景
# OUT_DIR：sensor-*.jsonl、*-reconcile.txt、fio.log 等），
# 串口启动日志 console.log，汇总 $OUT/evidence/matrix-report.md 与 matrix-result.json。
# 云镜像缓存在 $OUT/images/（不进 artifact）。
#
# 诚实声明：脚本与 workflow（nightly/manual，不在 PR 路径）已做结构化验证
# （bash -n / shellcheck / --dry-run / --self-test），VM 级真实运行以 CI 结果
# 为准；首跑（run 49067116670）已验证基建链路，判定语义按其证据重构。
#
# 用法：
#   scripts/ci/ebpf-kernel-matrix.sh --dry-run                       # 打印执行计划（不下载不启动）
#   scripts/ci/ebpf-kernel-matrix.sh --self-test                     # 用夹具验证判定语义（无需 QEMU）
#   scripts/ci/ebpf-kernel-matrix.sh                                 # 全部档位（默认）
#   scripts/ci/ebpf-kernel-matrix.sh --tier new                      # 只跑一个档位（old|new|both）
#   scripts/ci/ebpf-kernel-matrix.sh --bundle dist/offline-bundle-x  # 传感器取自离线包
#   scripts/ci/ebpf-kernel-matrix.sh --sensor PATH                   # 直接指定 ebpf_sensor 二进制
#   scripts/ci/ebpf-kernel-matrix.sh --out DIR --ssh-timeout 1500 --probe-window 25
#
# 退出码：0 = 全部档位通过；1 = 用法/依赖/传感器缺失或自测失败；
#         2 = 存在档位验证失败（证据已落盘，assertions.txt 标明哪项）。
set -euo pipefail

TIER=both
OUT_DIR=""
BUNDLE_DIR=""
SENSOR_BIN=""
DRY_RUN=0
SELF_TEST=0
KEEP_VM=0
SSH_TIMEOUT=1500     # tcg 软件仿真下云镜像首次启动 + cloud-init 可慢至十几分钟
PROBE_WINDOW=25      # SIGKILL 前的就绪等待窗口（秒）：tcg 下探针加载约慢 10 倍
CORRECTNESS_DURATION=30  # 正确性场景每场景负载秒数（blockio/irq 为时长型；三场景
                         # 合计 ≈3 分钟/档，两档 +6 分钟，60m job 上限内余量充足）
CORRECTNESS_INTERVAL=5   # 正确性场景探针聚合窗口秒（脚本 flush=2×INTERVAL+2=12s）
SCENARIOS_SCRIPT=""      # correctness-scenarios.sh 路径（--scenarios；缺省兄弟仓检出）
PORT_BASE=2222
VM_CPUS=2
VM_MEM_MB=2048
RUN_FAILURES=0
CURRENT_QEMU_PID=""

log() { echo "[matrix] $*"; }
die() { echo "[matrix] $*" >&2; exit 1; }

usage() {
	cat >&2 <<'EOF'
用法: scripts/ci/ebpf-kernel-matrix.sh [--tier old|new|both] [--out DIR]
                    [--bundle DIR | --sensor PATH] [--scenarios PATH] [--dry-run]
                    [--self-test] [--keep-vm] [--ssh-timeout SEC]
                    [--probe-window SEC] [--port-base N]
  --tier          old（Debian 11 / 5.10 降级档）| new（Ubuntu 24.04 / 6.8 全量档）| both（默认）
  --bundle DIR    离线安装包目录（agent/plugins/ebpf_sensor/ebpf_sensor 为传感器来源）
  --sensor PATH   直接指定 ebpf_sensor 二进制（优先于 --bundle）
  --scenarios PATH  correctness-scenarios.sh（正确性场景脚本；缺省
                  ../manage-agent/plugins/ebpf-sensor/scripts/correctness-scenarios.sh）
  --dry-run       只打印执行计划（镜像 URL / QEMU 命令 / VM 内步骤），不下载不启动
  --self-test     用内置夹具验证逐探针判定语义（无需 QEMU/jq 之外的依赖）
  --probe-window  SIGKILL 前的就绪等待窗口秒数（默认 25；TTL 45s 兜底）
  --keep-vm       验证后不关 VM（调试用；脚本收尾的 trap 仍会杀掉 QEMU 进程）
EOF
}

tier_image_url() {
	case "$1" in
		old) echo "https://cloud.debian.org/images/cloud/bullseye/latest/debian-11-generic-amd64.qcow2" ;;
		new) echo "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img" ;;
		*) return 1 ;;
	esac
}

tier_label() {
	case "$1" in
		old) echo "debian-11 (kernel 5.10) 降级档" ;;
		new) echo "ubuntu-24.04 (kernel 6.8) 全量档" ;;
		*) return 1 ;;
	esac
}

while [ $# -gt 0 ]; do
	case "$1" in
		--tier)         [ $# -ge 2 ] || die "缺参数值：--tier"; TIER="$2"; shift 2 ;;
		--out)          [ $# -ge 2 ] || die "缺参数值：--out"; OUT_DIR="$2"; shift 2 ;;
		--bundle)       [ $# -ge 2 ] || die "缺参数值：--bundle"; BUNDLE_DIR="$2"; shift 2 ;;
		--sensor)       [ $# -ge 2 ] || die "缺参数值：--sensor"; SENSOR_BIN="$2"; shift 2 ;;
		--scenarios)    [ $# -ge 2 ] || die "缺参数值：--scenarios"; SCENARIOS_SCRIPT="$2"; shift 2 ;;
		--ssh-timeout)  [ $# -ge 2 ] || die "缺参数值：--ssh-timeout"; SSH_TIMEOUT="$2"; shift 2 ;;
		--probe-window) [ $# -ge 2 ] || die "缺参数值：--probe-window"; PROBE_WINDOW="$2"; shift 2 ;;
		--port-base)    [ $# -ge 2 ] || die "缺参数值：--port-base"; PORT_BASE="$2"; shift 2 ;;
		--dry-run)      DRY_RUN=1; shift ;;
		--self-test)    SELF_TEST=1; shift ;;
		--keep-vm)      KEEP_VM=1; shift ;;
		-h|--help)      usage; exit 1 ;;
		*)              usage; die "未知参数：$1" ;;
	esac
done

case "$TIER" in
	old|new|both) ;;
	*) die "--tier 只支持 old|new|both" ;;
esac
case "$PROBE_WINDOW" in
	''|*[!0-9]*) die "--probe-window 需要正整数秒" ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT/dist/ebpf-kernel-matrix}"
EVID="$OUT_DIR/evidence"

# ---- 传感器来源解析（--sensor > --bundle > 兄弟仓 build.sh 产物）----
# 注意：set -e 下禁用 `[ -f x ] && { ... }` 形态（条件为假会让整段退出），一律用 if。
resolve_sensor() {
	if [ -n "$SENSOR_BIN" ]; then
		if [ ! -f "$SENSOR_BIN" ]; then
			die "--sensor 不存在：$SENSOR_BIN"
		fi
		echo "$SENSOR_BIN"
		return 0
	fi
	if [ -n "$BUNDLE_DIR" ]; then
		if [ ! -d "$BUNDLE_DIR" ]; then
			die "--bundle 目录不存在：$BUNDLE_DIR"
		fi
		for c in "$BUNDLE_DIR/agent/plugins/ebpf_sensor/ebpf_sensor" \
			"$BUNDLE_DIR/agent/ebpf_sensor"; do
			if [ -f "$c" ]; then
				echo "$c"
				return 0
			fi
		done
		die "离线包里找不到 ebpf_sensor（$BUNDLE_DIR/agent/**）——用 scripts/build-offline-bundle.sh --ebpf-sensor 组装"
	fi
	local fallback="$ROOT/../manage-agent/bin/plugins/ebpf_sensor/ebpf_sensor"
	if [ -f "$fallback" ]; then
		echo "$fallback"
		return 0
	fi
	die "找不到 ebpf_sensor 二进制：传 --sensor/--bundle，或先在 manage-agent 仓跑 plugins/ebpf-sensor/build.sh"
}

# ---- 正确性场景脚本解析（--scenarios > 兄弟仓 manage-agent 检出）----
# 该脚本在 manage-agent 仓（plugins/ebpf-sensor/scripts/，origin/main ≥ 35c7487），
# workflow 的 manage-agent 检出未 pin ref（默认分支），本地默认路径同布局。
resolve_scenarios() {
	if [ -z "$SCENARIOS_SCRIPT" ]; then
		SCENARIOS_SCRIPT="$ROOT/../manage-agent/plugins/ebpf-sensor/scripts/correctness-scenarios.sh"
	fi
	if [ ! -f "$SCENARIOS_SCRIPT" ]; then
		die "找不到 correctness-scenarios.sh：传 --scenarios PATH，或检出兄弟仓 manage-agent（默认分支 ≥ 35c7487 含该脚本）"
	fi
}

# ---- QEMU 加速：有 /dev/kvm 用 KVM，否则软件仿真（tcg，慢但可跑）----
qemu_accel_args() {
	if [ -c /dev/kvm ] && [ -w /dev/kvm ]; then
		echo "-enable-kvm -cpu host"
	else
		# thread=multi：tcg 多线程（MTTCG），x86 目标支持
		echo "-accel tcg,thread=multi -cpu max"
	fi
}

cleanup_qemu() {
	if [ -n "$CURRENT_QEMU_PID" ] && kill -0 "$CURRENT_QEMU_PID" 2>/dev/null; then
		log "清理 QEMU（pid=${CURRENT_QEMU_PID}）"
		kill "$CURRENT_QEMU_PID" 2>/dev/null || true
		wait "$CURRENT_QEMU_PID" 2>/dev/null || true
	fi
}
trap cleanup_qemu EXIT

# ---- VM 内脚本（经 ssh 管道送入 `sudo bash -s -- <args>`）----
# 参数：$1=传感器路径 $2=TTL秒 $3=聚合窗口 $4=档位 $5=就绪窗口秒
#       $6=正确性场景负载秒（CORRECTNESS_DURATION）$7=正确性聚合窗口秒。
# 全程在同一 ssh 会话内完成：传感器后台进程生命周期保持在会话内，SIGKILL
# 与 bpftool 对拍同会话执行，避免 logout 的会话清理干扰。
# probe.status 为 Go encoding/json 输出（map 键按字典序、紧凑无空格）：
#   {"phase":"started","probe":"sched_runqlat","record":"probe.status"}
#   {"phase":"failed","probe":"oom_events","reason":"...","record":"probe.status"}
#   {"phase":"skipped","probe":"tcp_retrans","reason":"...","record":"probe.status"}
#   {"phase":"runner-started","probe":["sched","blockio",...],"record":"probe.status"}
# 逐探针终态事件（started/failed/skipped）与 doctor plan 同名；runner-started
# 的 probe 是数组（runner 实现集，短名），用于「已实现」前缀判定。
# 远端只负责采集 + 残留对拍（A3/A4 硬失败）；A1/A2 判定统一在主机侧做
# （首跑教训：数量等式在 doctor/runner 探针集合不一致时必然误报）。
# shellcheck disable=SC2016  # 单引号字符串即远端脚本本体，$1/$ART 等刻意不在本机展开
REMOTE_TEST='
set -u
SENSOR="$1"; TTL_S="$2"; INTERVAL="$3"; TIER="$4"; WINDOW="$5"
COR_DUR="$6"; COR_INT="$7"
ART=/var/tmp/ebpf-matrix
mkdir -p "$ART"
exec 2>"$ART/remote.err"

echo "==> 等系统就绪（cloud-init + 时间同步，避免 apt Release 校验失败）"
timeout 120 cloud-init status --wait >/dev/null 2>&1 || true
for _i in $(seq 1 30); do
	if timedatectl show -p Nynchronized 2>/dev/null | grep -q yes; then
		break
	fi
	sleep 2
done

echo "==> 安装 bpftool（套件级回退：security 池 → deb.debian.org 冻结池 → ubuntu linux-tools）"
# bullseye 已进 LTS/归档：security.debian.org 的 Packages 索引仍引用旧 point-release
# 的 .deb，但池里已 404（重跑 49071083159 实证，重试无法自愈）。deb.debian.org 上
# 的 bullseye / bullseye-updates 池是完整冻结的，按套件显式取版本必可取到；ubuntu
# 无 bpftool 包，回退 linux-tools；末轮 update+--fix-missing 兜底。
apt-get update > "$ART/apt-update.log" 2>&1 || true
BPFTOOL_OK=0
for _cand in bpftool "bpftool/bullseye-updates" "bpftool/bullseye"; do
	if apt-get install -y "$_cand" >> "$ART/apt-bpftool.log" 2>&1; then
		BPFTOOL_OK=1
		break
	fi
done
if [ "$BPFTOOL_OK" != 1 ]; then
	apt-get install -y linux-tools-common linux-tools-generic >> "$ART/apt-bpftool.log" 2>&1 || true
fi
if [ "$BPFTOOL_OK" != 1 ]; then
	apt-get update >> "$ART/apt-update.log" 2>&1 || true
	apt-get install -y --fix-missing bpftool >> "$ART/apt-bpftool.log" 2>&1 && BPFTOOL_OK=1
fi
BPFTOOL="$(command -v bpftool || ls /usr/lib/linux-tools/*/bpftool 2>/dev/null | head -1)"
if [ -z "$BPFTOOL" ]; then
	echo "bpftool 不可用（apt 日志: $ART/apt-update.log / $ART/apt-bpftool.log）" >&2
	exit 3
fi
"$BPFTOOL" version > "$ART/bpftool-version.txt" 2>&1
uname -r > "$ART/kernel.txt"
uname -m >> "$ART/kernel.txt"

ids() { grep -oE "^[0-9]+:" | tr -d ":"; }
snapshot() {
	"$BPFTOOL" prog show > "$ART/bpftool-prog-$1.txt" 2>&1
	"$BPFTOOL" map show  > "$ART/bpftool-map-$1.txt"  2>&1
}

echo "==> 基线快照"
snapshot baseline
PROG_BASE_N=$(ids < "$ART/bpftool-prog-baseline.txt" | wc -l)
MAP_BASE_N=$(ids < "$ART/bpftool-map-baseline.txt" | wc -l)

echo "==> ebpf_sensor -doctor"
install -m 0755 "$SENSOR" /usr/local/bin/ebpf_sensor
/usr/local/bin/ebpf_sensor -doctor > "$ART/doctor.json"

echo "==> 计算预期出事件的探针集（doctor 判可用 × runner-started 前缀匹配）"
# python3 解析（云镜像自带）；python3 缺失时用 grep/sed 取 doctor 判可用集
if command -v python3 >/dev/null 2>&1; then
	python3 - "$ART/doctor.json" "$ART/probe.out.expect" <<PYEOF
import json, sys
doc = json.load(open(sys.argv[1]))
enabled = [p["probe"] for p in doc["probes"] if p.get("enabled")]
open(sys.argv[2], "w").write("\n".join(enabled) + ("\n" if enabled else ""))
PYEOF
else
	# REMOTE_TEST 是单引号字符串：这里不能出现单引号，全用双引号表达
	grep -B1 "\"enabled\": true" "$ART/doctor.json" \
		| grep -oE "\"probe\": \"[^\"]+\"" | tr -d "\" " | cut -d: -f2 \
		> "$ART/probe.out.expect" || true
fi

echo "==> 启动探针（-probe all -ttl ${TTL_S}s，就绪窗口 ${WINDOW}s 后 SIGKILL）"
: > "$ART/probe.out"
/usr/local/bin/ebpf_sensor -probe all -interval "$INTERVAL" -ttl "${TTL_S}s" \
	> "$ART/probe.out" 2> "$ART/probe.err" &
SENSOR_PID=$!

# 就绪等待：预期探针逐一出现终态事件（started/failed/skipped）即核对掉；
# 窗口用尽仍缺的留给主机侧判「状态缺失」。轮询在探针全就绪时提前结束。
deadline=$(( $(date +%s) + WINDOW ))
while :; do
	unresolved=0
	if [ -s "$ART/probe.out.expect" ]; then
		while IFS= read -r p; do
			[ -n "$p" ] || continue
			if ! grep "\"probe\":\"$p\"" "$ART/probe.out" 2>/dev/null \
				| grep -qE "\"phase\":\"(started|failed|skipped)\""; then
				unresolved=$((unresolved + 1))
			fi
		done < "$ART/probe.out.expect"
	fi
	[ "$unresolved" -eq 0 ] && break
	[ "$(date +%s)" -ge "$deadline" ] && break
	sleep 2
done

snapshot during
PROG_DUR_N=$(ids < "$ART/bpftool-prog-during.txt" | wc -l)
MAP_DUR_N=$(ids < "$ART/bpftool-map-during.txt" | wc -l)
STARTED=$(grep -c "\"phase\":\"started\"" "$ART/probe.out" || true)
SKIPPED=$(grep -c "\"phase\":\"skipped\"" "$ART/probe.out" || true)
FAILED=$(grep -c "\"phase\":\"failed\"" "$ART/probe.out" || true)

echo "==> SIGKILL ${SENSOR_PID}（就绪等待结束/超时；不走优雅卸载，验证内核侧自动回收）"
kill -9 "$SENSOR_PID" 2>/dev/null || true
sleep 2
snapshot after
PROG_AFT_N=$(ids < "$ART/bpftool-prog-after.txt" | wc -l)
MAP_AFT_N=$(ids < "$ART/bpftool-map-after.txt" | wc -l)
PROG_RES=$(comm -13 <(ids < "$ART/bpftool-prog-baseline.txt" | sort) <(ids < "$ART/bpftool-prog-after.txt" | sort))
MAP_RES=$(comm -13 <(ids < "$ART/bpftool-map-baseline.txt" | sort) <(ids < "$ART/bpftool-map-after.txt" | sort))

{
	echo "kernel=$(head -1 "$ART/kernel.txt")"
	echo "arch=$(tail -1 "$ART/kernel.txt")"
	echo "tier=$TIER"
	echo "window=$WINDOW"
	echo "started=$STARTED"
	echo "skipped=$SKIPPED"
	echo "failed=$FAILED"
	echo "prog_baseline=$PROG_BASE_N"
	echo "prog_during=$PROG_DUR_N"
	echo "prog_after=$PROG_AFT_N"
	echo "map_baseline=$MAP_BASE_N"
	echo "map_during=$MAP_DUR_N"
	echo "map_after=$MAP_AFT_N"
} > "$ART/summary.env"

RC=0
note() { echo "$1" >> "$ART/assertions.txt"; }
: > "$ART/assertions.txt"
# A1 仅记录数据（判定在主机侧：有 doctor 判可用的探针 attach 成功才算过）
note "info A1 prog baseline=$PROG_BASE_N during=$PROG_DUR_N after=$PROG_AFT_N; map baseline=$MAP_BASE_N during=$MAP_DUR_N after=$MAP_AFT_N; started=$STARTED failed=$FAILED skipped=$SKIPPED"
# A3: SIGKILL 后无残留 prog（残留 id 集合为空）
if [ -n "$PROG_RES" ]; then
	note "FAIL A3 残留 prog id: $(echo "$PROG_RES" | tr "\n" " ")"
	RC=6
else
	note "ok   A3 无残留 prog（baseline=${PROG_BASE_N} after=${PROG_AFT_N}）"
fi
# A4: SIGKILL 后无残留 map
if [ -n "$MAP_RES" ]; then
	note "FAIL A4 残留 map id: $(echo "$MAP_RES" | tr "\n" " ")"
	RC=6
else
	note "ok   A4 无残留 map（baseline=${MAP_BASE_N} after=${MAP_AFT_N}）"
fi

# ---- 正确性场景对账（blockio/vfs/irq，刻意排在 SIGKILL/残留对拍之后）----
# 位置语义：主验证的 bpftool baseline/during/after 三快照在场景负载之前已
# 固化，场景期间新起的传感器实例不影响残留判定；场景脚本自带启停与清理
# （SIGTERM 优雅停 + loop 设备 detach），租约文件对 SIGKILL 的死持有者
# 按 pid 存活校验自动回收（manage-agent internal/lease），可再次 Acquire。
# 场景脚本退出码语义：0=全过（SKIP 不计失败）→ ok 行；1=对账 FAIL → FAIL 行；
# 2=环境错误（缺 python3/传感器等，VM 内不应发生）→ FAIL 行。
# 翻译出的 ok/FAIL CORRECTNESS 行进 assertions.txt，主机侧 assert_tier 计入
# correctness_ok/correctness_fail（FAIL 必败档、SKIP 不计）——本会话退出码
# 只保留 A3/A4 残留语义，正确性判定统一走主机侧，保证 summary.json 完整。
echo "==> 正确性场景（correctness-scenarios.sh，PROBE=blockio/vfs/irq，各 ${COR_DUR}s 负载）"
# fio：blockio 场景首选负载；装不上只降级脚本内置 dd 回退（不判失败）。
FIO_OK=0
if apt-get install -y fio >> "$ART/apt-fio.log" 2>&1; then
	FIO_OK=1
else
	apt-get update >> "$ART/apt-update.log" 2>&1 || true
	apt-get install -y --fix-missing fio >> "$ART/apt-fio.log" 2>&1 && FIO_OK=1
fi
if [ "$FIO_OK" = 1 ]; then
	note "info CORRECTNESS prereq fio 已安装（blockio 走 fio-direct 负载）"
else
	note "info CORRECTNESS prereq fio 不可用（apt 日志 $ART/apt-fio.log），blockio 降级 dd 回退——不判失败"
fi
for CP in blockio vfs irq; do
	COD="$ART/correctness/$CP"
	mkdir -p "$COD"
	COR_LOG="$ART/correctness-$CP.txt"
	echo "== correctness probe=$CP duration=${COR_DUR}s interval=${COR_INT}s sensor=/usr/local/bin/ebpf_sensor" > "$COR_LOG"
	SENSOR_BIN=/usr/local/bin/ebpf_sensor PROBE="$CP" DURATION="$COR_DUR" INTERVAL="$COR_INT" \
		OUT_DIR="$COD" bash /tmp/correctness-scenarios.sh >> "$COR_LOG" 2>&1
	CRC=$?
	# 对账明细（脚本只把摘要行打到 stdout，逐项 INFO/WARN/FAIL 在 reconcile 文件里）
	for f in "$COD"/*-reconcile.txt; do
		if [ -f "$f" ]; then
			echo "--- $(basename "$f")" >> "$COR_LOG"
			cat "$f" >> "$COR_LOG"
		fi
	done
	# PASS/FAIL/WARN/SKIP 计数取脚本尾行「== 结果: PASS=n FAIL=n …」
	RES="$(grep -o "PASS=[0-9]* FAIL=[0-9]* WARN=[0-9]* SKIP=[0-9]*" "$COR_LOG" | tail -1)"
	if [ "$CRC" -eq 0 ]; then
		note "ok   CORRECTNESS $CP ${RES:-PASS=0 FAIL=0 WARN=0 SKIP=0}（明细 correctness-$CP.txt）"
	elif [ "$CRC" -eq 1 ]; then
		note "FAIL CORRECTNESS $CP ${RES:-}（对账失败，明细 correctness-$CP.txt）"
	else
		ERRMSG="$(grep "ERROR:" "$COR_LOG" | tail -1)"
		note "FAIL CORRECTNESS $CP 环境错误 rc=${CRC}：${ERRMSG:-见 correctness-$CP.txt}"
	fi
done

cat "$ART/assertions.txt"
exit $RC
'

# ---- --self-test：用夹具验证逐探针判定语义（无需 QEMU）----
# 夹具目录结构与真实 evidence 相同（doctor.json / probe.out / kernel.txt /
# summary.env / assertions.txt），直接走 assert_tier 同一代码路径。
self_test() {
	local root pass=0 fail=0
	root="$(mktemp -d "${TMPDIR:-/tmp}/ebpf-matrix-selftest.XXXXXX")"

	mk_fixture() { # $1=名 $2=doctor.json 内容 $3=probe.out 内容
		mkdir -p "$root/$1/ebpf-matrix"
		printf '%s' "$2" > "$root/$1/ebpf-matrix/doctor.json"
		printf '%s' "$3" > "$root/$1/ebpf-matrix/probe.out"
		echo "6.8.0-test" > "$root/$1/ebpf-matrix/kernel.txt"
		echo "x86_64" >> "$root/$1/ebpf-matrix/kernel.txt"
		echo "kernel=test" > "$root/$1/ebpf-matrix/summary.env"
		: > "$root/$1/ebpf-matrix/assertions.txt"
	}

	# A: 全量档回归样例（首跑实况）：3 started + 3 failed（doctor 判可用）→ 必 FAIL
	mk_fixture "regression-fail" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"blockio_latency","enabled":true,"quality":"valid","transport":"ringbuf"},
{"probe":"tcp_retrans","enabled":true,"quality":"valid"},
{"probe":"oom_events","enabled":true,"quality":"valid","transport":"ringbuf"},
{"probe":"reclaim_skbdrop","enabled":true,"quality":"valid"},
{"probe":"vfs_pagefault","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched","blockio","tcp","oom","reclaim","vfs"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
{"phase":"failed","probe":"blockio_latency","reason":"load BPF objects: verifier permission denied","record":"probe.status"}
{"phase":"started","probe":"tcp_retrans","record":"probe.status"}
{"phase":"failed","probe":"oom_events","reason":"load BPF objects: bad CO-RE relocation","record":"probe.status"}
{"phase":"failed","probe":"reclaim_skbdrop","reason":"load BPF objects: bad CO-RE relocation","record":"probe.status"}
{"phase":"started","probe":"vfs_pagefault","record":"probe.status"}
'
	# B: 降级档好样例：基线两探针 attach，tcp 结构化降级，其余 attach → 必 PASS
	mk_fixture "degrade-ok" \
'{"supported":true,"report":{"kernel_release":"5.10.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"blockio_latency","enabled":true,"quality":"valid","transport":"ringbuf"},
{"probe":"tcp_retrans","enabled":false,"quality":"unsupported","reason":"btf missing"},
{"probe":"oom_events","enabled":true,"quality":"valid","transport":"ringbuf"}]}' \
'{"phase":"runner-started","probe":["sched","blockio","tcp","oom"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
{"phase":"started","probe":"blockio_latency","record":"probe.status"}
{"phase":"skipped","probe":"tcp_retrans","reason":"btf missing","record":"probe.status"}
{"phase":"started","probe":"oom_events","record":"probe.status"}
'
	# C: 状态缺失：doctor 判可用、runner 已实现（短名前缀命中）但无事件 → 必 FAIL
	mk_fixture "missing-status" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"tcp_retrans","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched","tcp"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
'
	# D: runner 未接入：doctor 判可用但 runner-started 无对应短名 → NOTE 不 FAIL
	mk_fixture "not-implemented" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"irq_wakeup","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
'
	# E: 降级档坏样例：基线探针之一被降级（无 BTF 依赖的探针不许降级）→ 必 FAIL
	mk_fixture "degrade-bad" \
'{"supported":true,"report":{"kernel_release":"5.10.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"blockio_latency","enabled":false,"quality":"unsupported","reason":"no usable event transport"}]}' \
'{"phase":"runner-started","probe":["sched","blockio"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
{"phase":"skipped","probe":"blockio_latency","reason":"no usable event transport","record":"probe.status"}
'
	# F: 正确性场景 FAIL 行 → 探针侧全绿也必 FAIL（assert_tier 解析 CORRECTNESS 行）
	mk_fixture "correctness-fail" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
'
	echo "FAIL CORRECTNESS vfs PASS=0 FAIL=1 WARN=0 SKIP=0（对账失败，明细 correctness-vfs.txt）" \
		> "$root/correctness-fail/ebpf-matrix/assertions.txt"
	# G: 正确性场景 SKIP（场景脚本 exit 0 含 SKIP）→ 只计数不败档
	mk_fixture "correctness-skip" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
'
	echo "ok   CORRECTNESS blockio PASS=0 FAIL=0 WARN=0 SKIP=1（明细 correctness-blockio.txt）" \
		> "$root/correctness-skip/ebpf-matrix/assertions.txt"

	check() { # $1=夹具名 $2=期望档位 $3=期望结果(pass|fail) $4=需包含的断言子串（可空）
		local rc=0
		assert_tier "$2" "$root/$1" >/dev/null 2>&1 || rc=$?
		local got=fail
		if [ "$rc" = 0 ]; then
			got=pass
		fi
		if [ "$got" != "$3" ]; then
			echo "self-test FAIL: $1 期望 $3 实际 ${got}（rc=${rc}）" >&2
			fail=$((fail + 1))
			return 0
		fi
		if [ -n "${4:-}" ] && ! grep -q "$4" "$root/$1/ebpf-matrix/assertions.txt"; then
			echo "self-test FAIL: $1 断言缺「$4」" >&2
			fail=$((fail + 1))
			return 0
		fi
		echo "self-test ok: $1 → $got"
		pass=$((pass + 1))
	}

	check "regression-fail" new fail "FAIL probe blockio_latency"
	check "regression-fail" new fail "FAIL probe oom_events"
	check "degrade-ok"      old pass "PASS-DEGRADED tcp_retrans"
	check "degrade-ok"      old pass "PASS-ATTACHED blockio_latency"
	check "missing-status"  new fail "状态缺失"
	check "not-implemented" new pass "runner 未接入"
	check "degrade-bad"     old fail "基线探针未 attach"
	check "correctness-fail" new fail "FAIL 正确性场景"
	check "correctness-skip" new pass "ok   CORRECTNESS blockio"

	rm -rf "$root"
	if [ "$fail" -gt 0 ]; then
		echo "self-test：$pass 过 / $fail 挂" >&2
		exit 1
	fi
	echo "self-test：$pass 项全部符合预期"
	exit 0
}

vm_ssh() {
	local port="$1"; shift
	ssh "${SSH_OPTS[@]}" -p "$port" "ci@127.0.0.1" "$@"
}

# 等待/关机用的无命令调用：-n 显式放在 destination 之前（不吃 stdin、
# 不依赖「host 之后的参数仍按选项解析」的宽松行为）
vm_ssh_nowait() {
	local port="$1"; shift
	ssh "${SSH_OPTS[@]}" -n -p "$port" "ci@127.0.0.1" "$@"
}

run_tier() {
	local tier="$1" port="$2"
	local dir="$EVID/$tier"
	mkdir -p "$dir" "$OUT_DIR/images"
	local url img seed accel
	url="$(tier_image_url "$tier")"
	img="$OUT_DIR/images/$(basename "$url")"
	seed="$OUT_DIR/images/seed-$tier.img"
	CURRENT_QEMU_PID=""

	log "[$tier] $(tier_label "$tier")"

	# 1) 镜像（缓存 + 断点续传；qcow2 放大 6G 供 VM 内 apt 安装用）。
	#    缓存在共享 images/ 目录（不进 evidence artifact——首跑 1.4GB 的教训）。
	if [ ! -f "$img" ]; then
		log "[$tier] 下载镜像 $url"
		curl -fL --retry 3 -C - -o "$img" "$url"
	else
		log "[$tier] 复用已缓存镜像 $img"
	fi
	qemu-img resize -f qcow2 "$img" +6G >/dev/null

	# 2) cloud-init seed（临时 key；ci 用户免密 sudo）
	{
		echo "#cloud-config"
		echo "users:"
		echo "  - name: ci"
		echo "    sudo: ALL=(ALL) NOPASSWD:ALL"
		echo "    shell: /bin/bash"
		echo "    ssh_authorized_keys:"
		echo "      - $PUBKEY"
		echo "ssh_pwauth: false"
	} > "$dir/user-data"
	echo "instance-id: ebpf-matrix-$tier-$(date +%s)" > "$dir/meta-data"
	cloud-localds "$seed" "$dir/user-data" "$dir/meta-data"

	# 3) 启动 QEMU（串口进 console.log 便于排查启动失败）
	accel="$(qemu_accel_args)"
	log "[$tier] 启动 QEMU（accel: $(echo "$accel" | cut -d' ' -f1)）"
	{
		echo "qemu-system-x86_64 $accel -m $VM_MEM_MB -smp $VM_CPUS \\"
		echo "  -drive file=$img,format=qcow2,if=virtio -cdrom $seed \\"
		echo "  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22 -device virtio-net-pci,netdev=n0 \\"
		echo "  -display none -serial file:$dir/console.log"
	} > "$dir/qemu-cmd.txt"
	# shellcheck disable=SC2086  # accel/-cpu 为成对参数，按词展开
	qemu-system-x86_64 $accel -m "$VM_MEM_MB" -smp "$VM_CPUS" \
		-drive "file=$img,format=qcow2,if=virtio" \
		-cdrom "$seed" \
		-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 \
		-display none -serial "file:$dir/console.log" &
	CURRENT_QEMU_PID=$!

	# 4) 等 ssh（tcg 下可能很慢；-n 显式置于 destination 前）
	log "[$tier] 等待 ssh 就绪（上限 ${SSH_TIMEOUT}s）"
	local waited=0
	until vm_ssh_nowait "$port" true 2>/dev/null; do
		if ! kill -0 "$CURRENT_QEMU_PID" 2>/dev/null; then
			echo "[$tier] QEMU 进程提前退出，console.log 尾部：" >&2
			tail -30 "$dir/console.log" >&2 || true
			RUN_FAILURES=$((RUN_FAILURES + 1))
			CURRENT_QEMU_PID=""
			return 0
		fi
		if [ "$waited" -ge "$SSH_TIMEOUT" ]; then
			echo "[$tier] ${SSH_TIMEOUT}s 内 ssh 未就绪（tcg 慢或镜像问题），console.log 尾部：" >&2
			tail -30 "$dir/console.log" >&2 || true
			RUN_FAILURES=$((RUN_FAILURES + 1))
			CURRENT_QEMU_PID=""
			return 0
		fi
		sleep 5
		waited=$((waited + 5))
	done
	log "[$tier] ssh 就绪（等了 ${waited}s）"

	# 5) 二进制 + 场景脚本入 VM + 远端验证（单会话；参数经 bash -s -- 传入）
	scp "${SSH_OPTS[@]}" -P "$port" "$SENSOR_BIN" "ci@127.0.0.1:/tmp/ebpf_sensor" >/dev/null
	scp "${SSH_OPTS[@]}" -P "$port" "$SCENARIOS_SCRIPT" "ci@127.0.0.1:/tmp/correctness-scenarios.sh" >/dev/null
	log "[$tier] 运行 VM 内验证（doctor → probe → 就绪等待 ${PROBE_WINDOW}s → SIGKILL → bpftool 对拍 → 正确性场景 blockio/vfs/irq）"
	local tier_rc=0
	set +e
	printf '%s\n' "$REMOTE_TEST" | vm_ssh "$port" "sudo bash -s -- /tmp/ebpf_sensor 45 10s $tier $PROBE_WINDOW $CORRECTNESS_DURATION $CORRECTNESS_INTERVAL"
	tier_rc=$?
	set -e

	# 6) 证据回传
	scp "${SSH_OPTS[@]}" -P "$port" -r "ci@127.0.0.1:/var/tmp/ebpf-matrix" "$dir/" >/dev/null 2>&1 \
		|| log "[$tier] 警告：部分证据回传失败（remote.err / console.log 仍可能可用）"

	# 7) 关机（--keep-vm 保留 VM 供调试；trap 兜底杀 QEMU 进程）
	if [ "$KEEP_VM" = 1 ]; then
		log "[$tier] --keep-vm：保留 VM（ssh: 127.0.0.1:${port}；停止: kill ${CURRENT_QEMU_PID}）"
	else
		vm_ssh_nowait "$port" "sudo shutdown -h now" >/dev/null 2>&1 || true
		sleep 3
		kill "$CURRENT_QEMU_PID" 2>/dev/null || true
		wait "$CURRENT_QEMU_PID" 2>/dev/null || true
	fi
	CURRENT_QEMU_PID=""

	# 8) 远端硬失败（残留即败）记账；判定统一在主机侧（继续下一档位，最后统一退出码）
	if [ "$tier_rc" -ne 0 ]; then
		echo "[$tier] VM 内验证失败（退出码 ${tier_rc}），断言明细: $dir/ebpf-matrix/assertions.txt，远端 stderr: $dir/ebpf-matrix/remote.err" >&2
		RUN_FAILURES=$((RUN_FAILURES + 1))
		return 0
	fi
	if ! assert_tier "$tier" "$dir"; then
		RUN_FAILURES=$((RUN_FAILURES + 1))
	fi
	return 0
}

# ---- 主机侧逐探针对账（判定语义见文件头；与 doctor/runner 探针集合解耦）----
# 事件 phase/reason 查询：单名 probe 事件（runner-started 的 probe 是数组，
# 类型守卫会滤掉）。jq 全量读完再取首行——管道接 head 会在 pipefail 下吃
# SIGPIPE 假失败。
phase_of() { # $1=probe 名 $2=probe.out → started|failed|skipped|空
	local all
	all="$(jq -r --arg p "$1" 'select(.record=="probe.status" and ((.probe|type)=="string") and .probe==$p) | .phase' \
		"$2" 2>/dev/null)" || all=""
	printf '%s' "${all%%$'\n'*}"
}
reason_of() { # $1=probe 名 $2=probe.out → 该探针首个 failed/skipped 的 reason
	local all
	all="$(jq -r --arg p "$1" 'select(.record=="probe.status" and ((.probe|type)=="string") and .probe==$p and ((.phase=="failed") or (.phase=="skipped"))) | .reason // ""' \
		"$2" 2>/dev/null)" || all=""
	printf '%s' "${all%%$'\n'*}"
}
implemented_fast() { # $1=probe 名 $2=shorts 文件（每行一个短名）→ 0=已实现
	local s
	while IFS= read -r s; do
		[ -n "$s" ] || continue
		case "$1" in "$s"*) return 0 ;; esac
	done < "$2"
	return 1
}

assert_tier() {
	local tier="$1" dir="$2"
	local art="$dir/ebpf-matrix"
	if [ ! -f "$art/doctor.json" ]; then
		echo "[$tier] 缺 doctor.json 证据" >&2
		return 1
	fi
	local ok=1
	local shorts="$art/runner-shorts.txt"
	jq -r 'select(.record=="probe.status" and .phase=="runner-started") | .probe[]' "$art/probe.out" 2>/dev/null \
		| sort -u > "$shorts" || true

	# 逐 doctor 探针判定；同时收集 summary.json 的 probes 数组
	local nm en qual tr ph rs verdict impl
	local probes_json="" n_attached=0 n_degraded=0 n_fail=0 n_note=0 first=1
	while IFS=$'\t' read -r nm en qual tr rs; do
		ph="$(phase_of "$nm" "$art/probe.out")"
		verdict=""
		case "$ph" in
			started)
				verdict="PASS-ATTACHED"
				n_attached=$((n_attached + 1))
				;;
			failed)
				impl=0
				if implemented_fast "$nm" "$shorts"; then impl=1; fi
				if [ "$en" = "true" ]; then
					verdict="FAIL"
					n_fail=$((n_fail + 1))
				else
					verdict="PASS-DEGRADED"
					n_degraded=$((n_degraded + 1))
				fi
				rs="$(reason_of "$nm" "$art/probe.out")"
				;;
			skipped)
				verdict="PASS-DEGRADED"
				n_degraded=$((n_degraded + 1))
				;;
			*)
				# 无事件：runner 未实现 → NOTE；已实现且 doctor 判可用 → FAIL（状态缺失）
				impl=0
				if implemented_fast "$nm" "$shorts"; then impl=1; fi
				if [ "$impl" = 1 ] && [ "$en" = "true" ]; then
					verdict="FAIL"
					n_fail=$((n_fail + 1))
					rs="状态缺失：等待窗口内无 started/failed/skipped 事件"
				elif [ "$en" != "true" ]; then
					verdict="PASS-DEGRADED"
					n_degraded=$((n_degraded + 1))
					if [ -z "$rs" ]; then rs="doctor 判不可用且 runner 未运行该探针"; fi
				else
					verdict="NOTE"
					n_note=$((n_note + 1))
					rs="runner 未接入该探针（-probe all 未包含），不对账"
				fi
				;;
		esac
		# 断言行（reason 去掉制表/换行防串行）
		local flat_reason
		flat_reason="$(printf '%s' "$rs" | tr '\t\n' '  ')"
		case "$verdict" in
			PASS-ATTACHED) echo "PASS-ATTACHED $nm (quality=$qual transport=$tr)" >> "$art/assertions.txt" ;;
			PASS-DEGRADED) echo "PASS-DEGRADED $nm (reason=$flat_reason)" >> "$art/assertions.txt" ;;
			FAIL)          echo "FAIL probe $nm: $flat_reason" >> "$art/assertions.txt" ;;
			NOTE)          echo "NOTE probe $nm: $flat_reason" >> "$art/assertions.txt" ;;
		esac
		# set -e 下不能用 `[ ... ] && ok=0`（条件为假会让整段退出）
		if [ "$verdict" = FAIL ]; then
			ok=0
		fi
		# summary.json 片段（reason 里去双引号防 JSON 破坏）
		local json_reason
		json_reason="$(printf '%s' "$flat_reason" | tr -d '"')"
		if [ "$first" = 1 ]; then first=0; else probes_json="$probes_json,"; fi
		probes_json="$probes_json{\"probe\":\"$nm\",\"doctor_enabled\":$en,\"event\":\"${ph:-none}\",\"verdict\":\"$verdict\",\"reason\":\"$json_reason\"}"
	done < <(jq -r '.probes[] | [.probe, (.enabled|tostring), ((.quality // "") | tostring), ((.transport // "") | tostring), ((.reason // "") | tostring)] | @tsv' "$art/doctor.json" 2>/dev/null)

	# 反向口径漂移：事件里出现 doctor 未列出的探针 → NOTE
	local ev_names doctor_names
	ev_names="$(jq -r 'select(.record=="probe.status" and ((.probe|type)=="string")) | .probe' "$art/probe.out" 2>/dev/null | sort -u)"
	doctor_names="$(jq -r '.probes[].probe' "$art/doctor.json" 2>/dev/null | sort -u)"
	comm -23 <(printf '%s\n' "$ev_names" | sort -u) <(printf '%s\n' "$doctor_names" | sort -u) \
		| while IFS= read -r extra; do
			[ -n "$extra" ] || continue
			echo "NOTE probe $extra: 事件存在但 doctor 未列出（命名口径漂移？）" >> "$art/assertions.txt"
		done

	# 档位附加预期：
	#   旧档：无 BTF 依赖的基线探针必须 ATTACHED（任何 ≥4.19 内核都应可用）
	#   全量档：至少 1 个 attach（全部降级的 6.8 不叫全量档）
	if [ "$tier" = old ]; then
		local bp
		for bp in sched_runqlat blockio_latency; do
			if [ "$(phase_of "$bp" "$art/probe.out")" = "started" ]; then
				echo "PASS-BASELINE-ATTACH ${bp}（无 BTF 依赖，降级档也必须 attach）" >> "$art/assertions.txt"
			else
				echo "FAIL 基线探针未 attach: ${bp}（无 BTF 依赖，任何 ≥4.19 内核都应可用）" >> "$art/assertions.txt"
				ok=0
			fi
		done
	fi
	if [ "$tier" = new ] && [ "$n_attached" -eq 0 ]; then
		echo "FAIL 全量档零 attach：doctor 判可用探针无一 attached" >> "$art/assertions.txt"
		ok=0
	fi

	# 正确性场景对账行（远端 correctness-scenarios.sh 翻译，见文件头判定语义）：
	# FAIL CORRECTNESS 必败档；ok CORRECTNESS（含场景 SKIP）只计数不败档；
	# 无 CORRECTNESS 行（自测夹具/旧证据）不生效——grep -c 无匹配输出 0。
	local n_cor_ok n_cor_fail
	n_cor_ok="$(grep -cE "^ok +CORRECTNESS " "$art/assertions.txt" 2>/dev/null || true)"
	n_cor_fail="$(grep -cE "^FAIL CORRECTNESS " "$art/assertions.txt" 2>/dev/null || true)"
	n_cor_ok="${n_cor_ok:-0}"
	n_cor_fail="${n_cor_fail:-0}"
	if [ "$n_cor_fail" -gt 0 ]; then
		echo "FAIL 正确性场景：${n_cor_fail} 项对账失败（ok=${n_cor_ok}，明细见 correctness-*.txt）" >> "$art/assertions.txt"
		ok=0
	fi

	# 档位 summary.json（机器可读证据）
	{
		echo "{"
		echo "  \"tier\": \"$tier\","
		echo "  \"label\": \"$(tier_label "$tier")\","
		echo "  \"kernel\": \"$(head -1 "$art/kernel.txt")\","
		echo "  \"supported\": $(jq -r '.supported' "$art/doctor.json"),"
		echo "  \"attached\": $n_attached,"
		echo "  \"degraded\": $n_degraded,"
		echo "  \"failed\": $n_fail,"
		echo "  \"noted\": $n_note,"
		echo "  \"correctness_ok\": $n_cor_ok,"
		echo "  \"correctness_fail\": $n_cor_fail,"
		echo "  \"verdict\": \"$(if [ "$ok" = 1 ]; then echo pass; else echo fail; fi)\","
		echo "  \"probes\": [$probes_json]"
		echo "}"
	} > "$art/summary.json"

	if [ "$ok" = 1 ]; then
		log "[$tier] 主机侧断言通过（attach=$n_attached degraded=$n_degraded fail=$n_fail note=${n_note} correctness_ok=${n_cor_ok} correctness_fail=${n_cor_fail}）"
		return 0
	fi
	echo "[$tier] 主机侧断言失败（attach=$n_attached degraded=$n_degraded fail=$n_fail note=${n_note} correctness_ok=${n_cor_ok} correctness_fail=${n_cor_fail}）" >&2
	return 1
}

# ---- --self-test：只需 jq（判定逻辑与 QEMU 无关）----
if [ "$SELF_TEST" = 1 ]; then
	if ! command -v jq >/dev/null 2>&1; then
		die "缺少依赖：jq（--self-test 需要；CI ubuntu runner 自带）"
	fi
	self_test
fi

# ---- dry-run：只打印计划（不要求 jq / 传感器在场）----
if [ "$DRY_RUN" = 1 ]; then
	if ! SENSOR_BIN="$(resolve_sensor 2>/dev/null)"; then
		SENSOR_BIN="<待运行时解析：--sensor / --bundle / 兄弟仓 plugins/ebpf-sensor/build.sh 产物>"
	fi
	if [ -z "$SCENARIOS_SCRIPT" ]; then
		SCENARIOS_SCRIPT="$ROOT/../manage-agent/plugins/ebpf-sensor/scripts/correctness-scenarios.sh"
	fi
	if [ ! -f "$SCENARIOS_SCRIPT" ]; then
		SCENARIOS_SCRIPT="<待运行时解析：--scenarios / 兄弟仓 manage-agent/plugins/ebpf-sensor/scripts/correctness-scenarios.sh>"
	fi
	echo "== eBPF 内核矩阵执行计划（dry-run，不下载不启动）=="
	echo "输出目录: ${OUT_DIR}（镜像缓存 $OUT_DIR/images/，不进 artifact）"
	echo "QEMU 加速: $(qemu_accel_args)"
	echo "VM 规格: ${VM_CPUS} vCPU / ${VM_MEM_MB}MB / ssh 经 hostfwd 127.0.0.1:${PORT_BASE}(+1)"
	echo "ssh 等待上限: ${SSH_TIMEOUT}s；探针 TTL 45s / 聚合窗口 10s / 就绪窗口 ${PROBE_WINDOW}s；SIGKILL 后 bpftool prog/map 对拍"
	echo "传感器: $SENSOR_BIN"
	echo "判定语义: 逐探针对账（doctor 决策 × probe.status 事件），无数量等式；"
	echo "  started→PASS-ATTACHED；failed/skipped→按 doctor 决策 PASS-DEGRADED 或 FAIL；"
	echo "  doctor 判可用+runner 已实现+无事件→FAIL(状态缺失)；runner 未实现→NOTE。"
	echo "  旧档额外要求基线探针（sched_runqlat/blockio_latency）ATTACHED。"
	echo "正确性场景阶段（排在 SIGKILL/残留对拍之后，每档）:"
	echo "  脚本: ${SCENARIOS_SCRIPT}（scp 到 VM /tmp/correctness-scenarios.sh，SENSOR_BIN=VM 内传感器）"
	echo "  前置: apt 装 fio（失败仅降级脚本内置 dd 回退，记 info 行不判失败）；losetup/python3/ping 云镜像自带"
	echo "  场景: PROBE=blockio/vfs/irq 各 DURATION=${CORRECTNESS_DURATION}s 负载 + ${CORRECTNESS_INTERVAL}s 聚合窗口"
	echo "        （尾窗 flush=2×INTERVAL+2=12s；三场景合计 ≈3 分钟/档，两档 +6 分钟）"
	echo "  对账: blockio→/proc/diskstats 差值+撞键计数；vfs→pgmajfault 差值+标签护栏；"
	echo "        irq→/proc/softirqs+/proc/interrupts 差值逐 vec/IRQ"
	echo "  判定: 场景脚本 exit 0→ok CORRECTNESS（含 SKIP，不败档）；exit 1/2→FAIL CORRECTNESS（档位必败）；"
	echo "        主机侧 assert_tier 计 correctness_ok/correctness_fail 进 summary.json"
	echo "  证据: evidence/<tier>/ebpf-matrix/correctness-<probe>.txt + correctness/<probe>/"
	i=0
	for t in old new; do
		if [ "$TIER" = both ] || [ "$TIER" = "$t" ]; then
			i=$((i + 1))
			echo "---- 档位 $i: $(tier_label "$t") ----"
			echo "  镜像: $(tier_image_url "$t")（缓存到 $OUT_DIR/images/，qemu-img resize +6G）"
			echo "  cloud-init: cloud-localds 生成 seed（临时 ed25519 key，ci 用户免密 sudo）"
			echo "  QEMU: qemu-system-x86_64 $(qemu_accel_args) -m ${VM_MEM_MB} -smp ${VM_CPUS} \\"
			echo "        -drive file=<image>,format=qcow2,if=virtio -cdrom <seed> -display none \\"
			echo "        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$((PORT_BASE + i - 1))-:22 -device virtio-net-pci,netdev=n0 \\"
			echo "        -serial file:<证据目录>/console.log"
			echo "  VM 内: cloud-init 就绪 + 时间同步 → 装 bpftool → 基线快照 → -doctor →"
			echo "         -probe all -ttl 45s → 就绪等待（逐探针终态事件，≤${PROBE_WINDOW}s）→"
			echo "         during 快照 → SIGKILL → after 快照 → 残留 id 对拍（非空即败）→"
			echo "         装 fio（失败降级）→ 正确性场景 blockio/vfs/irq（各 ${CORRECTNESS_DURATION}s 负载，尾窗 12s）→"
			echo "         ok/FAIL CORRECTNESS 行进 assertions.txt（SKIP 不败档）→ 证据回传"
		fi
	done
	echo "== 计划结束（真实执行建议在 CI nightly/manual：.github/workflows/ebpf-kernel-matrix.yaml）=="
	exit 0
fi

# ---- 真实执行的依赖 ----
if ! command -v jq >/dev/null 2>&1; then
	die "缺少依赖：jq（CI ubuntu runner 自带；本机调试需安装）"
fi
SENSOR_BIN="$(resolve_sensor)"
log "传感器: $SENSOR_BIN"
resolve_scenarios
log "正确性场景脚本: $SCENARIOS_SCRIPT"

# 共享的临时 ssh key（放在 OUT_DIR，不进 evidence artifact）
mkdir -p "$OUT_DIR"
SSH_KEY="$OUT_DIR/matrix-key"
if [ ! -f "$SSH_KEY" ]; then
	ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C ebpf-kernel-matrix -q
fi
PUBKEY="$(cat "$SSH_KEY.pub")"

SSH_OPTS=(-i "$SSH_KEY"
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o ConnectTimeout=8 -o ServerAliveInterval=15 -o LogLevel=ERROR)


# ---- 执行 ----
i=0
for t in old new; do
	if [ "$TIER" = both ] || [ "$TIER" = "$t" ]; then
		i=$((i + 1))
		run_tier "$t" "$((PORT_BASE + i - 1))"
	fi
done

# ---- 汇总（markdown + json）----
{
	echo "# eBPF 内核矩阵证据汇总"
	echo
	echo "生成时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')；传感器: $(basename "$SENSOR_BIN")；就绪窗口: ${PROBE_WINDOW}s"
	echo
	echo "| 档位 | 内核 | supported | attach | 降级 | FAIL | NOTE | 正确性 ok | 正确性 FAIL | 判定 |"
	echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
	for t in old new; do
		art="$EVID/$t/ebpf-matrix"
		if [ -f "$art/summary.json" ]; then
			jq -r '"| " + .label + " | " + .kernel + " | " + (.supported|tostring) + " | " + (.attached|tostring) + " | " + (.degraded|tostring) + " | " + (.failed|tostring) + " | " + (.noted|tostring) + " | " + ((.correctness_ok // 0)|tostring) + " | " + ((.correctness_fail // 0)|tostring) + " | " + .verdict + " |"' "$art/summary.json"
		fi
	done
	echo
	for t in old new; do
		art="$EVID/$t/ebpf-matrix"
		if [ -d "$art" ]; then
			echo "## $(tier_label "$t")"
			echo
			echo "### 逐探针对账"
			echo
			if [ -f "$art/summary.json" ]; then
				echo "| 探针 | doctor 判定 | 事件 | 结论 | 原因 |"
				echo "| --- | --- | --- | --- | --- |"
				jq -r '.probes[] | "| " + .probe + " | " + (.doctor_enabled|tostring) + " | " + .event + " | " + .verdict + " | " + ((.reason // "") | .[0:80]) + " |"' "$art/summary.json"
			fi
			echo
			echo "### 断言明细"
			echo
			echo '```'
			cat "$art/assertions.txt" 2>/dev/null || echo "（无断言记录）"
			echo '```'
			echo
		fi
	done
} > "$EVID/matrix-report.md"

{
	printf '{"schema":"ebpf-kernel-matrix/v1","generated":"%s","failures":%s,"tiers":[' \
		"$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$RUN_FAILURES"
	first=1
	for t in old new; do
		if [ -f "$EVID/$t/ebpf-matrix/summary.json" ]; then
			if [ "$first" = 1 ]; then
				first=0
			else
				echo ","
			fi
			cat "$EVID/$t/ebpf-matrix/summary.json"
		fi
	done
	echo "]}"
} > "$EVID/matrix-result.json"

log "证据: $EVID/matrix-report.md / matrix-result.json"
if [ "$RUN_FAILURES" -gt 0 ]; then
	echo "[matrix] 有 $RUN_FAILURES 个档位失败（证据已保留，退出码 2）" >&2
	exit 2
fi
log "全部档位通过"
