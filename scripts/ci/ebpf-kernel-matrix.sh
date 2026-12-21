#!/usr/bin/env bash
# ebpf-kernel-matrix.sh — 多内核 eBPF 集成测试矩阵（issue deploy#4，VM 级）。
#
# 为什么是 VM：容器共享宿主机内核，覆盖不了 4.19 / 5.10 / 6.x 的 eBPF 加载与
# 降级行为；本脚本用 QEMU 起云镜像档位（x86 档有 /dev/kvm 自动用 KVM 加速，
# 否则软件仿真 -accel tcg 兜底；加速策略随档位定义在
# scripts/ci/kernel-matrix-tiers.yaml —— arm64 档在 x86 宿主恒 tcg）：
#
#   old  Debian 11（内核 5.10，ringbuf 有 / BTF 视构建可能在）——「降级档」：
#        无 BTF 依赖的基线探针（sched_runqlat / blockio_latency，经典
#        tracepoint，4.19+）必须 attach；BTF 依赖探针按 sensor 结构化决策
#        降级，降级必须可见（doctor 决策 + probe.status 事件留证据）。
#   new  Ubuntu 24.04（内核 6.8）——「全量档」：doctor 判定可用的探针全部
#        attach（attach 失败即 FAIL——矩阵的职责就是抓这类内核相关回归）。
#   arm64 Ubuntu 24.04（内核 6.8，aarch64，issue deploy#11）——跨架构档：
#        qemu-system-aarch64 + virt 机型 + EFI 固件（arm64 云镜像仅 EFI 启动），
#        cloud-init seed 作 virtio 盘；期望按架构实况（manage-agent #47/#48：
#        vfs 运行期 vmstat-only、irq GICv3 ≥256 走 out_of_range 计数器，均
#        不败档），静态 expect 见档位源文件注释；nightly 由 workflow 独立
#        job 跑（--tier both 仍只含 x86 两档）。
#
# 启动就绪探测（arm64 首跑 run 49199700156 教训，失败要快且可诊断）：
#   vm_ssh_nowait 一律 `timeout 8` 有界返回 + SSH_OPTS 补 BatchMode /
#   ConnectTimeout=3 / ServerAlive*（ConnectTimeout 只管建连，管不了
#   「slirp 建连成功但固件期无 banner」的等待，故必须 timeout 兜底）；等待
#   循环按 SECONDS 绝对截止、每次失败 sleep 2——hostfwd 不 accept 或无 banner
#   时不再出现「循环体不执行、1500s 形同虚设」，故障 15~25min 自爆并 dump
#   console.log 尾部 + qemu-cmd.txt + 已等待时长（dump_boot_diag）。
# BOOT_DIAG=1 启动诊断模式：只起盘等 ssh（BOOT_DIAG_SSH_TIMEOUT，默认 600s）
#   → 成功采集 cmdline/lsblk/cloud-init/dmesg 到 evidence/<tier>/boot-diag.txt
#   后关机；失败即 dump 退出（证据含 console.log）；跳过传感器/场景解析与
#   矩阵验证、报告——用于 arm64 启动配方快速迭代（配方旋钮见档位源文件
#   qemu.accel.tcg 的 -cpu 与 qemu.extra_args）。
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
#      → assertions.txt 记 ok/FAIL CORRECTNESS 行（场景 SKIP 只记不败档）；
#   5) perf 常驻开销压测（PERF=1 选择性启用，manage-agent #52；默认关，
#      保持 vfs 校验类 dispatch 的纯净）：每档正确性场景之后追加一段 soak——
#      pre 环境基线 10s → -probe all 常驻（profile_oncpu -profile-duration 60s
#      到时限自动卸载 = 按需探针开销峰值窗）→ 无外部负载稳态（新档 300s =
#      判据2 的 5 分钟均值口径）→ 轻负载窗（loopback ping 洪泛 + fsync 突发，
#      与 irq 场景同款负载的节奏化轻量版）→ TTL 看门狗卸载全部常驻探针后的
#      回落观察窗 30s → SIGTERM 优雅退出。/proc/<pid>/{status,stat} + /proc/stat
#      每 10s 采样 → perf-sensor.csv（证据回传）。门槛判定在主机侧 assert_tier：
#      rss_peak ≤50MiB、cpu_steady ≤1%（单核稳态均值）、按需/TTL 卸载回落、
#      优雅退出——新档（全量档）硬判 FAIL PERF，旧档（降级档）同口径只记
#      info 对照不作硬判定（降级路径不同，产品门槛针对全量档；报告说明该选择）。
#
# 判定语义（逐探针对账，不硬编码数量等式——探针集合随上游演进自动适应）：
#   doctor(enabled)  + started 事件            → PASS-ATTACHED（真 attach）
#   首发 degraded 事件（任意 doctor 决策）      → PASS-DEGRADED（已 attach 的
#     运行期降级注记——#47 vmstat-only 等先于 started 发出，first-status-wins
#     取首发；run 49216178418 实证，不落「状态缺失」假 FAIL）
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
# OUT_DIR：sensor-*.jsonl、*-reconcile.txt、fio.log 等）；PERF=1 时另有
# perf-sensor.csv（10s/行采样曲线：elapsed,phase,rss,lck,utime,stime,cpu,sys）、
# perf.env（时间线参数 + 退出方式）、perf-probe.out{,.err}（soak 期事件流，
# 含 profile.artifact 卸载产物）、bpftool-prog-perf_after.txt（TTL 卸载后残留）；
# 串口启动日志 console.log，汇总 $OUT/evidence/matrix-report.md（含 perf 曲线
# 表与指标）与 matrix-result.json（各档 summary.json 的 perf 字段随 tiers[] 汇入）。
# 云镜像缓存在 $OUT/images/（不进 artifact）。
#
# 诚实声明：脚本与 workflow（nightly/manual，不在 PR 路径）已做结构化验证
# （bash -n / shellcheck / --dry-run / --self-test），VM 级真实运行以 CI 结果
# 为准；首跑（run 49067116670）已验证基建链路，判定语义按其证据重构。
#
# 档位定义外置（issue deploy#12）：镜像 URL / QEMU 形态 / 基线与期望探针 /
# 场景集 / perf 门槛与 soak 全部在 scripts/ci/kernel-matrix-tiers.yaml，
# 经 scripts/ci/kernel-matrix-tiers.py（list/get/dump/check）读取——增删档位
# 只改源文件，不改本脚本；--dump-tiers 输出机器可读视图供对账，--self-test
# 内置漂移闸（schema 校验 + dump/list 对账 + 逐档 dry-run 接受性 + 文案数字
# 对账 + expect/min_attached 夹具），matrix-result.json 记录源文件 sha256。
# 解析依赖 python3（PyYAML 优先，缺失回退 scripts/mini_yaml.py 的 MiniYaml，
# 与发行清单 check-release-consistency.py 同一实现，无新增系统依赖）。
#
# 用法：
#   scripts/ci/ebpf-kernel-matrix.sh --dry-run                       # 打印执行计划（不下载不启动）
#   scripts/ci/ebpf-kernel-matrix.sh --self-test                     # 用夹具验证判定语义（无需 QEMU）
#   scripts/ci/ebpf-kernel-matrix.sh                                 # 全部 default_run 档位（默认）
#   scripts/ci/ebpf-kernel-matrix.sh --tier new                      # 只跑一个档位（id 见档位源文件；both=默认）
#   scripts/ci/ebpf-kernel-matrix.sh --dump-tiers                    # 打印档位源文件机器可读视图（JSON）
#   scripts/ci/ebpf-kernel-matrix.sh --bundle dist/offline-bundle-x  # 传感器取自离线包
#   scripts/ci/ebpf-kernel-matrix.sh --sensor PATH                   # 直接指定 ebpf_sensor 二进制
#   scripts/ci/ebpf-kernel-matrix.sh --out DIR --ssh-timeout 1500 --probe-window 25
#   PERF=1 scripts/ci/ebpf-kernel-matrix.sh                            # 追加 perf 常驻开销压测阶段（#52）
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
DUMP_TIERS=0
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
# perf 压测阶段（issue manage-agent #52；--perf / PERF=1 选择性启用，默认关）
PERF="${PERF:-0}"
PERF_SOAK_S="${PERF_SOAK_S:-}"   # soak 秒数；缺省按档位源文件 perf.soak_s（new=420 / old=240）
# 启动诊断模式（arm64 首跑 run 49199700156 的配方迭代通道）：1=只起盘等 ssh
# 并采集启动证据（console/cmdline/seed 识别/cloud-init/dmesg），跳过矩阵验证
# 与报告；等 ssh 上限用更短的 BOOT_DIAG_SSH_TIMEOUT 快速自爆
BOOT_DIAG="${BOOT_DIAG:-0}"
BOOT_DIAG_SSH_TIMEOUT="${BOOT_DIAG_SSH_TIMEOUT:-600}"
# perf 时间线常量——与 REMOTE_TEST 远端段内的 PS/LL/SS/TL 硬编码保持一致
PROFILE_S=60            # profile_oncpu -profile-duration：按需采样到时限自动卸载
LOAD_LEN=60             # 轻负载窗（ping 洪泛 + fsync 突发）秒数
SAMPLE_S=10             # /proc 采样间隔（秒/行）
TAIL_S=30               # TTL 看门狗卸载后的回落观察窗秒数

log() { echo "[matrix] $*"; }
die() { echo "[matrix] $*" >&2; exit 1; }

usage() {
	cat >&2 <<'EOF'
用法: scripts/ci/ebpf-kernel-matrix.sh [--tier ID|both] [--out DIR]
                    [--bundle DIR | --sensor PATH] [--scenarios PATH] [--dry-run]
                    [--self-test] [--dump-tiers] [--keep-vm] [--ssh-timeout SEC]
                    [--probe-window SEC] [--port-base N] [--perf] [--perf-soak SEC]
  --tier          档位 id（档位定义见 scripts/ci/kernel-matrix-tiers.yaml：
                  old=Debian11/5.10 降级档 new=Ubuntu24.04/6.8 全量档
                  arm64=Ubuntu24.04/6.8 aarch64 跨架构档 #11）
                  | both（默认 = 源文件 default_run 档位，当前 old+new）
  --bundle DIR    离线安装包目录（agent/plugins/ebpf_sensor/ebpf_sensor 为传感器来源）
  --sensor PATH   直接指定 ebpf_sensor 二进制（优先于 --bundle）
  --scenarios PATH  correctness-scenarios.sh（正确性场景脚本；缺省
                  ../manage-agent/plugins/ebpf-sensor/scripts/correctness-scenarios.sh）
  --dry-run       只打印执行计划（镜像 URL / QEMU 命令 / VM 内步骤），不下载不启动
  --self-test     用内置夹具验证逐探针判定语义 + 档位源漂移闸（无需 QEMU/jq 之外依赖）
  --dump-tiers    打印档位源文件的机器可读视图（JSON）后退出，供对账/漂移检查
  --probe-window  SIGKILL 前的就绪等待窗口秒数（默认 25；TTL 45s 兜底）
  --keep-vm       验证后不关 VM（调试用；脚本收尾的 trap 仍会杀掉 QEMU 进程）
  --perf          perf 常驻开销压测阶段（issue manage-agent #52；等价 PERF=1，
                  每档 +5~9 分钟：RSS/CPU 门槛 + 按需探针卸载回落曲线）
  --perf-soak SEC perf soak 秒数（缺省按档位源文件 perf.soak_s；亦可用 PERF_SOAK_S 环境变量）

环境变量：
  BOOT_DIAG=1        启动诊断模式：只起盘等 ssh（上限 BOOT_DIAG_SSH_TIMEOUT，
                     默认 600s），采集 boot-diag 证据后退出，跳过矩阵验证与
                     报告——arm64 等启动配方快速迭代用（失败即 dump 退出）
  BOOT_DIAG_SSH_TIMEOUT SEC  启动诊断模式的等 ssh 上限（默认 600）
  PERF=1 / PERF_SOAK_S       同 --perf / --perf-soak
EOF
}

# 档位字段读取（#12：定义外置到 scripts/ci/kernel-matrix-tiers.yaml，
# 本脚本不再硬编码 case；python 侧错误已在 stderr，这里补上下文后退出）
tier_field() { # $1=档位 id $2=字段（见 kernel-matrix-tiers.py 的 GETTERS）
	python3 "$TIERS_PY" get "$1" "$2" \
		|| die "档位源读取失败：$1.$2（${TIERS_FILE}）"
}

tier_ids() { # 全部档位 id（文件顺序）
	python3 "$TIERS_PY" list
}

tier_image_url() { tier_field "$1" image_url; }
tier_label() { tier_field "$1" label; }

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
		--perf)         PERF=1; shift ;;
		--perf-soak)    [ $# -ge 2 ] || die "缺参数值：--perf-soak"; PERF_SOAK_S="$2"; shift 2 ;;
		--dry-run)      DRY_RUN=1; shift ;;
		--self-test)    SELF_TEST=1; shift ;;
		--dump-tiers)   DUMP_TIERS=1; shift ;;
		--keep-vm)      KEEP_VM=1; shift ;;
		-h|--help)      usage; exit 1 ;;
		*)              usage; die "未知参数：$1" ;;
	esac
done

# ---- 仓根与档位源（#12：档位定义外置，先于一切档位相关校验就位）----
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TIERS_FILE="$ROOT/scripts/ci/kernel-matrix-tiers.yaml"
TIERS_PY="$ROOT/scripts/ci/kernel-matrix-tiers.py"
[ -f "$TIERS_PY" ] || die "缺少档位源消费入口：$TIERS_PY"
[ -f "$TIERS_FILE" ] || die "缺少档位源文件：$TIERS_FILE"
if ! command -v python3 >/dev/null 2>&1; then
	die "缺少依赖：python3（档位源文件解析；PyYAML 可选，缺失回退 scripts/mini_yaml.py）"
fi

# --dump-tiers：档位源文件的机器可读视图（对账/漂移检查用），随后即退出
if [ "$DUMP_TIERS" = 1 ]; then
	python3 "$TIERS_PY" dump
	exit 0
fi

# 档位校验：id 以档位源文件为准（改矩阵只改源文件；拼写错误在此快速失败）
if [ "$TIER" != "both" ]; then
	# 进程替换而非管道：pipefail 下 grep -q 提前退出会让 tier_ids 吃 SIGPIPE 假失败
	if ! grep -qxF "$TIER" < <(tier_ids); then
		die "--tier 只支持 both 或档位源文件中的 id（可用：$(tier_ids | tr '\n' ' ')；源：${TIERS_FILE}）"
	fi
fi
# 本次执行的档位序列：both → 源文件 default_run 档位（文件顺序），否则单档
if [ "$TIER" = "both" ]; then
	RUN_TIERS="$(python3 "$TIERS_PY" default-list)"
else
	RUN_TIERS="$TIER"
fi
[ -n "$RUN_TIERS" ] || die "档位序列为空（default_run 至少要有一个档位）：$TIERS_FILE"

case "$PROBE_WINDOW" in
	''|*[!0-9]*) die "--probe-window 需要正整数秒" ;;
esac
case "$PERF" in
	0|1) ;;
	*) die "PERF 只支持 0|1（--perf 或 PERF=1 启用压测阶段）" ;;
esac
case "$PERF_SOAK_S" in
	'') ;;
	*[!0-9]*) die "--perf-soak/PERF_SOAK_S 需要正整数秒" ;;
esac
case "$BOOT_DIAG" in
	0|1) ;;
	*) die "BOOT_DIAG 只支持 0|1（启动诊断模式见 --help）" ;;
esac
case "$BOOT_DIAG_SSH_TIMEOUT" in
	''|*[!0-9]*) die "BOOT_DIAG_SSH_TIMEOUT 需要正整数秒" ;;
esac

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

# ---- QEMU 加速：档位源文件 accel 参数串（#12）----
# 有 /dev/kvm 且该档 accel.kvm 非空 → KVM；否则 tcg 兜底。accel.kvm 为空的
# 档位恒走 tcg（目标架构 ≠ 宿主架构时 KVM 不可用，如 arm64 档在 x86 runner）。
qemu_accel_args() { # $1=档位 id
	local kvm
	kvm="$(tier_field "$1" accel_kvm)"
	if [ -n "$kvm" ] && [ -c /dev/kvm ] && [ -w /dev/kvm ]; then
		echo "$kvm"
	else
		tier_field "$1" accel_tcg
	fi
}

# ---- EFI 固件解析（仅 firmware 候选非空的档位，如 arm64）----
# 按序取第一个存在的候选路径；候选列表为空 → 无输出（该档不需要固件参数）。
resolve_firmware() { # $1=档位 id → stdout固件路径（无则空）
	local c
	for c in $(tier_field "$1" firmware); do
		if [ -f "$c" ]; then
			echo "$c"
			return 0
		fi
	done
	return 0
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
#       $6=正确性场景负载秒（CORRECTNESS_DURATION）$7=正确性聚合窗口秒
#       $8=PERF标志 $9=perf soak秒 $10=正确性场景集（逗号分隔，档位源文件
#       scenarios；逗号避免经 ssh 命令串分词）。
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
PERF="${8:-0}"; SOAK_S="${9:-0}"
SCEN="${10:-blockio,vfs,irq}"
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
# buster（Debian 10，old419 档）整目录已迁 archive.debian.org：deb.debian.org /
# security.debian.org 的 buster 索引 404（run 49646728406 实证）——先原地重写
# sources.list 到 archive 池并放开过期 Release 校验，再走同一回退链。
if grep -qsE "^\s*(deb|deb-src).*buster" /etc/apt/sources.list; then
	{
		echo "==> buster 检出：sources.list 重写到 archive.debian.org（EOL 迁移）"
	} >> "$ART/apt-update.log" 2>&1
	# REMOTE_TEST 是单引号字符串：本段不得出现单引号（注释除外），sed 表达式全用双引号。
	sed -i -e "s#http\\(s\\?\\)://deb.debian.org/debian#archive.debian.org/debian#g" -e "s#http\\(s\\?\\)://security.debian.org\\(/debian-security\\)\\?/#archive.debian.org/debian-security/#g" /etc/apt/sources.list
	echo "Acquire::Check-Valid-Until \"false\";" > /etc/apt/apt.conf.d/99archive-eol
fi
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
	# buster 主池本就无独立 bpftool 包、linux-tools 是 Ubuntu 命名——归档修复后
	# 仍可能取不到。bpftool 只服务 prog/map 泄漏对拍（SIGKILL 后残留检查），
	# 属验证面而非场景面：缺位时按本档 degrade 语义降级——记录 unsupported、
	# 泄漏对拍跳过、场景照跑，不整体 fail（4.19 档核心价值是探针 attach 与
	# 场景对账证据）。BPFTOOL_DEGRADED 由主机侧断言消费（断言里降级必须可见）。
	if [ "${TIER:-}" = old419 ]; then
		BPFTOOL_DEGRADED=1
		echo "bpftool 不可用（apt 日志: $ART/apt-update.log / $ART/apt-bpftool.log）——old419 档按 degrade 语义降级：泄漏对拍跳过，场景照跑" | tee "$ART/bpftool-degraded.txt" >&2
	else
		echo "bpftool 不可用（apt 日志: $ART/apt-update.log / $ART/apt-bpftool.log）" >&2
		exit 3
	fi
fi
"$BPFTOOL" version > "$ART/bpftool-version.txt" 2>&1 || true
uname -r > "$ART/kernel.txt"
uname -m >> "$ART/kernel.txt"

ids() { grep -oE "^[0-9]+:" | tr -d ":"; }
snapshot() {
	if [ "${BPFTOOL_DEGRADED:-0}" = 1 ]; then
		printf "bpftool-unavailable (degraded, old419)\n" > "$ART/bpftool-prog-$1.txt"
		printf "bpftool-unavailable (degraded, old419)\n" > "$ART/bpftool-map-$1.txt"
		return
	fi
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
	echo "bpftool_degraded=${BPFTOOL_DEGRADED:-0}"
} > "$ART/summary.env"

RC=0
note() { echo "$1" >> "$ART/assertions.txt"; }
: > "$ART/assertions.txt"
# A1 仅记录数据（判定在主机侧：有 doctor 判可用的探针 attach 成功才算过）
note "info A1 prog baseline=$PROG_BASE_N during=$PROG_DUR_N after=$PROG_AFT_N; map baseline=$MAP_BASE_N during=$MAP_DUR_N after=$MAP_AFT_N; started=$STARTED failed=$FAILED skipped=$SKIPPED"
# A3: SIGKILL 后无残留 prog（残留 id 集合为空）；bpftool 降级时对拍未执行，
# 不得冒充「无残留」，记 skipped 行（主机侧 assert_tier 按 note 计数不计失败）
if [ "${BPFTOOL_DEGRADED:-0}" = 1 ]; then
	note "note A3 泄漏对拍 skipped：bpftool 不可用（old419 degrade；场景面照跑）"
elif [ -n "$PROG_RES" ]; then
	note "FAIL A3 残留 prog id: $(echo "$PROG_RES" | tr "\n" " ")"
	RC=6
else
	note "ok   A3 无残留 prog（baseline=${PROG_BASE_N} after=${PROG_AFT_N}）"
fi
# A4: SIGKILL 后无残留 map（同 A3 降级语义）
if [ "${BPFTOOL_DEGRADED:-0}" = 1 ]; then
	note "note A4 泄漏对拍 skipped：bpftool 不可用（old419 degrade；场景面照跑）"
elif [ -n "$MAP_RES" ]; then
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
echo "==> 正确性场景（correctness-scenarios.sh，PROBE=$(echo "$SCEN" | tr "," "/")，各 ${COR_DUR}s 负载）"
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
for CP in $(echo "$SCEN" | tr "," " "); do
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

# ---- perf 常驻开销压测（PERF=1 opt-in；issue manage-agent #52）----
# 时间线（SOAK_S 秒；PS/LL/SS/TL 常量与主机侧 PROFILE_S/LOAD_LEN/SAMPLE_S/
# TAIL_S 保持一致）：
#   (0,60]              profile_oncpu 按需采样活跃 + 全部常驻探针 → 开销峰值窗
#   (60,LOAD_START]     无外部负载常驻稳态（新档 300s = 判据2 的 5 分钟均值口径）
#   (LOAD_START,SOAK_S] 轻负载窗（loopback ping 洪泛 + fsync 突发，irq 场景同款负载）
#   (SOAK_S,+30]        TTL 看门狗卸载全部常驻探针后的回落观察窗
# 采样 /proc/<pid>/{status,stat} + /proc/stat 每 10s → perf-sensor.csv；随后
# SIGTERM 优雅退出（exit_mode 记 perf.env）。门槛判定统一在主机侧 assert_tier
# （远端只采集，同 A1-A4/CORRECTNESS 口径）。
if [ "${PERF:-0}" = "1" ]; then
	PS=60
	LL=60
	SS=10
	TL=30
	if [ "$SOAK_S" -lt $((PS + LL + 120)) ]; then
		SOAK_S=$((PS + LL + 120))
	fi
	LOAD_START=$((SOAK_S - LL))
	HZ="$(getconf CLK_TCK 2>/dev/null || echo 100)"
	echo "==> perf 压测 soak=${SOAK_S}s：profile ${PS}s → 稳态至 ${LOAD_START}s → 轻负载 ${LL}s → TTL 回落 ${TL}s"
	echo "elapsed_s,phase,rss_kb,vm_lck_kb,utime,stime,cpu_pct,sys_cpu_pct" > "$ART/perf-sensor.csv"

	# pre 行：传感器启动前 10s 环境基线（系统 CPU 对照；进程尚不存在，RSS/memlock=0）
	read -r _ a1 a2 a3 a4 a5 a6 a7 a8 _ <<< "$(head -1 /proc/stat)"
	pt=$((a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8))
	pbusy=$((pt - a4 - a5))
	sleep "$SS"
	read -r _ b1 b2 b3 b4 b5 b6 b7 b8 _ <<< "$(head -1 /proc/stat)"
	bt=$((b1 + b2 + b3 + b4 + b5 + b6 + b7 + b8))
	bbusy=$((bt - b4 - b5))
	pre_sys="$(awk -v x=$((bbusy - pbusy)) -v y=$((bt - pt)) "BEGIN{printf \"%.2f\", (y > 0 ? x * 100 / y : 0)}")"
	printf "0,pre,0,0,0,0,0,%s\n" "$pre_sys" >> "$ART/perf-sensor.csv"

	# 轻负载生成器（LOAD_START 起；窗口内 ping 洪泛 ≤10s + 4M fsync 写，节奏化）
	(
		sleep "$LOAD_START"
		load_end=$(( $(date +%s) + LL ))
		while :; do
			now=$(( $(date +%s) ))
			if [ "$now" -ge "$load_end" ]; then
				break
			fi
			remain=$((load_end - now))
			w=10
			if [ "$remain" -lt "$w" ]; then
				w=$remain
			fi
			if command -v ping >/dev/null 2>&1; then
				ping -f -w "$w" 127.0.0.1 >/dev/null 2>&1 || true
			fi
			dd if=/dev/zero of="$ART/perf-load.tmp" bs=1M count=4 conv=fsync status=none 2>/dev/null || true
			sleep 5
		done
		rm -f "$ART/perf-load.tmp"
	) &
	WL_PID=$!

	/usr/local/bin/ebpf_sensor -probe all -interval "${SS}s" -ttl "${SOAK_S}s" \
		-profile-duration "${PS}s" > "$ART/perf-probe.out" 2> "$ART/perf-probe.err" &
	PERF_SPID=$!

	# 采样循环：先睡后采——t=本行覆盖区间 [t-SS, t] 的末端秒（首行 t=SS 覆盖
	# [0,SS]，相位窗与真实墙钟对齐）；传感器进程消失即停（短 CSV 由主机侧
	# 「稳态采样不足」判 FAIL，不会静默漏判）。
	prev_u=0
	prev_s=0
	prev_cb=0
	prev_ct=0
	prev_wall=$(date +%s)
	t=0
	while [ "$t" -lt $((SOAK_S + TL)) ]; do
		sleep "$SS"
		t=$((t + SS))
		if [ ! -r "/proc/$PERF_SPID/stat" ]; then
			echo "perf: 传感器在 t=${t}s 前消失，提前结束采样"
			break
		fi
		now=$(date +%s)
		dt=$((now - prev_wall))
		if [ "$dt" -le 0 ]; then
			dt=1
		fi
		rss="$(grep "^VmRSS:" "/proc/$PERF_SPID/status" 2>/dev/null | tr -cd "0-9")"
		lck="$(grep "^VmLck:" "/proc/$PERF_SPID/status" 2>/dev/null | tr -cd "0-9")"
		_stat="$(cat "/proc/$PERF_SPID/stat")"
		_rest="${_stat##*) }"
		# shellcheck disable=SC2086  # /proc/pid/stat 按空白分词：去 pid/comm 后 utime/stime 为 12/13 字段
		set -- $_rest
		u="${12}"
		s="${13}"
		read -r _c c1 c2 c3 c4 c5 c6 c7 c8 _c9 _c10 <<< "$(head -1 /proc/stat)"
		ct=$((c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8))
		cb=$((ct - c4 - c5))
		if [ "$t" -le "$PS" ]; then
			phase=ondemand
		elif [ "$t" -le $((PS + 60)) ]; then
			phase=recovery
		elif [ "$t" -le "$LOAD_START" ]; then
			phase=steady
		elif [ "$t" -le "$SOAK_S" ]; then
			phase=load
		else
			phase=ttlunload
		fi
		cpu="$(awk -v x=$(( (u - prev_u) + (s - prev_s) )) -v hz="$HZ" -v d="$dt" "BEGIN{printf \"%.2f\", x * 100 / hz / d}")"
		scpu="$(awk -v x=$((cb - prev_cb)) -v y=$((ct - prev_ct)) "BEGIN{printf \"%.2f\", (y > 0 ? x * 100 / y : 0)}")"
		printf "%s,%s,%s,%s,%s,%s,%s,%s\n" "$t" "$phase" "${rss:-0}" "${lck:-0}" "$u" "$s" "$cpu" "$scpu" >> "$ART/perf-sensor.csv"
		prev_u=$u
		prev_s=$s
		prev_cb=$cb
		prev_ct=$ct
		prev_wall=$now
	done

	kill "$WL_PID" 2>/dev/null || true
	rm -f "$ART/perf-load.tmp"

	# TTL（SOAK_S）已由看门狗卸载全部常驻探针；随后 SIGTERM 走优雅卸载路径退出
	if kill -0 "$PERF_SPID" 2>/dev/null; then
		exit_mode=term
		kill -TERM "$PERF_SPID" 2>/dev/null || true
		_dl=$(( $(date +%s) + 60 ))
		while kill -0 "$PERF_SPID" 2>/dev/null; do
			if [ "$(date +%s)" -ge "$_dl" ]; then
				exit_mode=forced
				kill -9 "$PERF_SPID" 2>/dev/null || true
				break
			fi
			sleep 2
		done
	else
		exit_mode=died
	fi
	wait "$PERF_SPID" 2>/dev/null || true

	# TTL 卸载后残留对拍（info 证据：正确性场景在此之前运行过，不作门槛）
	snapshot perf_after
	PROG_PERF_RES=$(comm -13 <(ids < "$ART/bpftool-prog-baseline.txt" | sort) \
		<(ids < "$ART/bpftool-prog-perf_after.txt" | sort) | wc -l | tr -d " ")
	ROWS=$(($(wc -l < "$ART/perf-sensor.csv") - 1))
	{
		echo "tier=$TIER"
		echo "soak_s=$SOAK_S"
		echo "profile_s=$PS"
		echo "load_start=$LOAD_START"
		echo "sample_s=$SS"
		echo "tail_s=$TL"
		echo "hz=$HZ"
		echo "exit_mode=$exit_mode"
		echo "rows=$ROWS"
		echo "prog_res_after=$PROG_PERF_RES"
	} > "$ART/perf.env"
	note "info PERF params tier=$TIER soak=${SOAK_S}s profile=${PS}s load_start=${LOAD_START}s tail=${TL}s sample=${SS}s rows=$ROWS exit_mode=$exit_mode prog_res_after=$PROG_PERF_RES csv=perf-sensor.csv"
fi

cat "$ART/assertions.txt"
exit $RC
'

# ---- 启动诊断采集（BOOT_DIAG=1；经 ssh 管道 sudo bash -s）----
# 只采启动证据，回答「卡在哪一段启动」：
#   /proc/cmdline  内核 console= 配置（console.log 只有 UEFI 时先看这里）
#   lsblk          seed 盘 LABEL/FSTYPE 是否被内核探测（cidata 识别）
#   cloud-init     NoCloud 找到 seed 才会 done（--wait 90s 有界）
#   dmesg          内核启动输出的真实去向（尾部 80 行）
# REMOTE_TEST 同为单引号字符串：内部不能出现单引号，$() 留给远端展开。
# shellcheck disable=SC2016  # 单引号字符串即远端脚本本体，$() 刻意不在本机展开
BOOT_DIAG_REMOTE='
echo "== boot-diag $(date -u +%FT%TZ) =="
uname -r
uname -m
echo "--- /proc/cmdline"
cat /proc/cmdline
echo "--- lsblk（seed LABEL/FSTYPE 识别）"
lsblk -o NAME,SIZE,LABEL,FSTYPE 2>/dev/null || true
echo "--- cloud-init status（NoCloud 找到 seed 才会 done）"
timeout 90 cloud-init status --wait 2>&1 || true
echo "--- dmesg 尾部（内核 console 输出去向）"
sudo dmesg 2>/dev/null | tail -n 80
'

# ---- --self-test：用夹具验证逐探针判定语义 + 档位源漂移闸（无需 QEMU）----
# 夹具目录结构与真实 evidence 相同（doctor.json / probe.out / kernel.txt /
# summary.env / assertions.txt），直接走 assert_tier 同一代码路径；随后跑
# 档位源文件漂移闸（schema 校验 / dump-list 对账 / 逐档 dry-run 接受性 /
# 干跑文案数字对账）。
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

	# perf 夹具（issue #52）：perf-sensor.csv（pre+ondemand+recovery+steady+
	# load+ttlunload 各窗行数与真实时间线一致：recovery+steady=12 行 ≥10 的
	# 稳态样本下限）+ perf.env + perf-probe.out（profile_oncpu 启动事件，
	# $5=1 时附 profile.artifact 卸载产物）。
	#   $1=夹具名 $2=峰值 rss_kb（ondemand 行） $3=稳态 cpu_pct
	#   $4=exit_mode（term|forced） $5=是否附 profile.artifact（1|0）
	mk_perf() {
		local d="$root/$1/ebpf-matrix" csv t
		csv="$d/perf-sensor.csv"
		echo "elapsed_s,phase,rss_kb,vm_lck_kb,utime,stime,cpu_pct,sys_cpu_pct" > "$csv"
		echo "0,pre,0,0,0,0,0,1.20" >> "$csv"
		for t in 10 20 30 40 50 60; do
			echo "$t,ondemand,$2,10240,100,50,1.50,3.00" >> "$csv"
		done
		for t in 70 80 90 100 110 120; do
			echo "$t,recovery,29000,10240,150,80,$3,2.00" >> "$csv"
		done
		for t in 130 140 150 160 170 180; do
			echo "$t,steady,29000,10240,200,110,$3,2.00" >> "$csv"
		done
		for t in 190 200 210 220 230 240; do
			echo "$t,load,30000,10240,400,220,3.00,12.00" >> "$csv"
		done
		for t in 250 260 270; do
			echo "$t,ttlunload,28000,0,450,240,0.20,2.00" >> "$csv"
		done
		{
			echo "tier=new"
			echo "soak_s=240"
			echo "profile_s=60"
			echo "load_start=180"
			echo "sample_s=10"
			echo "tail_s=30"
			echo "hz=100"
			echo "exit_mode=$4"
			echo "rows=28"
			echo "prog_res_after=0"
		} > "$d/perf.env"
		echo '{"phase":"runner-started","probe":["sched","blockio","profile","offcpu"],"record":"probe.status"}' > "$d/perf-probe.out"
		echo '{"phase":"started","probe":"profile_oncpu","record":"probe.status"}' >> "$d/perf-probe.out"
		if [ "$5" = 1 ]; then
			echo '{"record":"profile.artifact","probe":"profile_oncpu","samples":1234}' >> "$d/perf-probe.out"
		fi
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
	# H: perf 全量档达标样例（RSS/CPU 达标 + profile 到时限卸载 + 优雅退出）→ new pass
	mk_fixture "perf-ok" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"blockio_latency","enabled":true,"quality":"valid","transport":"ringbuf"}]}' \
'{"phase":"runner-started","probe":["sched","blockio"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
{"phase":"started","probe":"blockio_latency","record":"probe.status"}
'
	mk_perf "perf-ok" 30000 0.40 term 1
	# I: perf 全量档超限样例（RSS/CPU 双超 + profile 未卸载 + 强杀退出）→ new 必 FAIL；
	#    同夹具跑 old 档 → 降级对照只记 info，不作硬判定（门槛语义回归）
	mk_fixture "perf-fail" \
'{"supported":true,"report":{"kernel_release":"5.10.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"blockio_latency","enabled":true,"quality":"valid","transport":"ringbuf"}]}' \
'{"phase":"runner-started","probe":["sched","blockio"],"record":"probe.status"}
{"phase":"started","probe":"sched_runqlat","record":"probe.status"}
{"phase":"started","probe":"blockio_latency","record":"probe.status"}
'
	mk_perf "perf-fail" 70000 2.50 forced 0

	# J: 全量档零 attach（min_attached 来自档位源文件 probes.min_attached=1）：
	#    doctor 判可用但 runner 未接入 → NOTE（动态判定不败档），仅
	#    min_attached 断言 FAIL——证明门槛读源文件而非硬编码 old/new 分支
	mk_fixture "zero-attach" \
'{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["profile"],"record":"probe.status"}
'

	# K/L: arm64 档 expect 对账（issue #11）——doctor/事件按档位源文件
	#    expect.attach 动态生成（改源文件夹具自动跟随；档位不存在时跳过，
	#    不被具体档位名绑架）：
	#    K: 全部 expect.attach 探针 enabled+started → 必 PASS
	#    L: 末位探针 disabled+skipped（模拟架构能力缺失）→ 动态判定只记
	#       PASS-DEGRADED，仅 expect 静态期望判 FAIL（证明 expect 生效）
	local arm_in_matrix=0
	# 进程替换避免 pipefail 下 grep -q 提前退出的竞态（同档位校验处）
	if grep -qxF arm64 < <(tier_ids); then
		arm_in_matrix=1
	fi
	if [ "$arm_in_matrix" = 1 ]; then
		local arm_sup arm_last arm_p arm_doc arm_ev v_doc v_ev
		arm_sup="$(tier_field arm64 expect_attach)"
		arm_last="${arm_sup##* }"
		arm_doc='{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"arm64","checks":[]},"probes":['
		arm_ev=""
		v_doc='{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"arm64","checks":[]},"probes":['
		v_ev=""
		for arm_p in $arm_sup; do
			arm_doc="$arm_doc{\"probe\":\"$arm_p\",\"enabled\":true,\"quality\":\"valid\"},"
			arm_ev="$arm_ev{\"phase\":\"started\",\"probe\":\"$arm_p\",\"record\":\"probe.status\"}
"
			if [ "$arm_p" = "$arm_last" ]; then
				v_doc="$v_doc{\"probe\":\"$arm_p\",\"enabled\":false,\"quality\":\"unsupported\",\"reason\":\"no arm64 tracepoint\"},"
				v_ev="$v_ev{\"phase\":\"skipped\",\"probe\":\"$arm_p\",\"reason\":\"no arm64 tracepoint\",\"record\":\"probe.status\"}
"
			else
				v_doc="$v_doc{\"probe\":\"$arm_p\",\"enabled\":true,\"quality\":\"valid\"},"
				v_ev="$v_ev{\"phase\":\"started\",\"probe\":\"$arm_p\",\"record\":\"probe.status\"}
"
			fi
		done
		#    M: vfs 首发 degraded（#47 vmstat-only 注记先于 started，run
		#       49216178418 实况）→ 不判「状态缺失」、PASS-DEGRADED 计入降级
		#       计数器、expect.attach 视 degraded 为 attach 达成 → 整档 PASS
		local d_doc d_ev
		d_doc='{"supported":true,"report":{"kernel_release":"6.8.0-test","arch":"arm64","checks":[]},"probes":['
		d_ev=""
		for arm_p in $arm_sup; do
			d_doc="$d_doc{\"probe\":\"$arm_p\",\"enabled\":true,\"quality\":\"valid\"},"
			if [ "$arm_p" = "vfs_pagefault" ]; then
				d_ev="$d_ev{\"phase\":\"degraded\",\"probe\":\"$arm_p\",\"reason\":\"attach exceptions:page_fault_user unavailable: memory.user_faults 归因记录缺失\",\"record\":\"probe.status\"}
{\"phase\":\"started\",\"probe\":\"$arm_p\",\"record\":\"probe.status\"}
"
			else
				d_ev="$d_ev{\"phase\":\"started\",\"probe\":\"$arm_p\",\"record\":\"probe.status\"}
"
			fi
		done
		mk_fixture "arm64-degraded-first" "${d_doc%,}]}" "$d_ev"
		printf '6.8.0-test\naarch64\n' > "$root/arm64-degraded-first/ebpf-matrix/kernel.txt"
		mk_fixture "arm64-expect-ok" "${arm_doc%,}]}" "$arm_ev"
		mk_fixture "arm64-expect-violation" "${v_doc%,}]}" "$v_ev"
		printf '6.8.0-test\naarch64\n' > "$root/arm64-expect-ok/ebpf-matrix/kernel.txt"
		printf '6.8.0-test\naarch64\n' > "$root/arm64-expect-violation/ebpf-matrix/kernel.txt"
	fi

	# old419 load_fail 夹具（deploy#17 复盘）：doctor 判 enabled 但编译产物
	# 在 4.19 结构性不可载（verifier 拒载 / 无 BTF）——档位源 expect.load_fail
	# 显式声明的探针按 PASS-DEGRADED 留档，未声明的仍 FAIL。
	mk_fixture "old419-loadfail-ok" \
'{"supported":true,"report":{"kernel_release":"4.19.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"},
{"probe":"irq_wakeup","enabled":true,"quality":"valid"},
{"probe":"reclaim_skbdrop","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched","irq","reclaim"],"record":"probe.status"}
{"phase":"failed","probe":"sched_runqlat","reason":"load BPF objects: assign values: field TpWakeup: program tp_wakeup: load program: permission denied: invalid indirect read from stack off -24+12 size 16","record":"probe.status"}
{"phase":"failed","probe":"reclaim_skbdrop","reason":"load BPF objects: assign values: field TpKfreeSkbDev: program tp_kfree_skb_dev: apply CO-RE relocations: load kernel spec: no BTF found for kernel version 4.19.0-27-amd64: not supported","record":"probe.status"}
{"phase":"failed","probe":"irq_wakeup","reason":"load BPF objects: assign values: field TpMigrate: program tp_migrate: load program: permission denied: variable stack access var_off=(0x0; 0x3f) off=-71 size=1","record":"probe.status"}
'
	mk_fixture "old419-loadfail-bad" \
'{"supported":true,"report":{"kernel_release":"4.19.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"sched_runqlat","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["sched"],"record":"probe.status"}
{"phase":"failed","probe":"sched_runqlat","reason":"load BPF objects: internal error: permission denied writing scratch file","record":"probe.status"}
'
	mk_fixture "old419-loadfail-notlisted" \
'{"supported":true,"report":{"kernel_release":"4.19.0-test","arch":"x86_64","checks":[]},"probes":[
{"probe":"offcpu","enabled":true,"quality":"valid"}]}' \
'{"phase":"runner-started","probe":["offcpu"],"record":"probe.status"}
{"phase":"failed","probe":"offcpu","reason":"load program: permission denied: variable stack access var_off=(0x0; 0x3f)","record":"probe.status"}
'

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
	# perf 门槛判定语义（issue #52）：新档硬判（RSS/CPU/卸载回落/退出方式），
	# 旧档同数据只记 info 对照（info PERF 不败档）
	check "perf-ok"   new pass "ok   PERF rss_peak"
	check "perf-fail" new fail "FAIL PERF rss_peak"
	check "perf-fail" new fail "FAIL PERF cpu_steady"
	check "perf-fail" new fail "FAIL PERF 退出方式=forced"
	check "perf-fail" old pass "info PERF 对照档"
	check "zero-attach" new fail "零 attach"
	# old419 load_fail（expect.load_fail 声明的结构性不可载）：
	check "old419-loadfail-ok"        old419 pass "load_fail"
	check "old419-loadfail-bad"       old419 fail "FAIL probe sched_runqlat"
	check "old419-loadfail-notlisted" old419 fail "FAIL probe offcpu"
	if [ "$arm_in_matrix" = 1 ]; then
		check "arm64-expect-ok" arm64 pass
		check "arm64-expect-violation" arm64 fail "档位预期 supported 探针被 doctor 判不可用"
		check "arm64-degraded-first" arm64 pass "PASS-DEGRADED vfs_pagefault"
	fi

	# M: ssh 等待有界自爆（stub 伪 ssh 挂死 + 伪 timeout 按期杀；对应
	#    run 49199700156：slirp 不转发/固件期无 banner → ssh 无限等 →
	#    until 循环体不执行、1500s 形同虚设）。断言：limit+探测上限内返回
	#    超时 rc=2，且诊断输出含 console/qemu-cmd（macOS 无 coreutils
	#    timeout，故 timeout 一并 stub——本测试同时验证 vm_ssh_nowait 的
	#    timeout 包裹与 wait_for_ssh 的 SECONDS 截止两条链路）。
	local stub_dir stub_path stub_out stub_rc stub_t0 stub_elapsed stub_qpid
	stub_dir="$(mktemp -d "${TMPDIR:-/tmp}/ebpf-matrix-stub.XXXXXX")"
	# exec 让 stub ssh 进程本体即 sleep——被 timeout 杀掉时不留孤儿子进程
	# 持有 stdout 管道（否则命令替换会等满 300s，自测挂死）
	printf '#!/bin/sh\nexec sleep 300\n' > "$stub_dir/ssh"
	cat > "$stub_dir/timeout" <<'STUBEOF'
#!/bin/sh
# 测试桩：按参数时限杀掉子进程（等价本测试所需 GNU timeout 行为）
limit="$1"; shift
"$@" &
c=$!
( sleep "$limit"; kill "$c" 2>/dev/null ) &
w=$!
wait "$c"; rc=$?
kill "$w" 2>/dev/null || true
exit "$rc"
STUBEOF
	chmod +x "$stub_dir/ssh" "$stub_dir/timeout"
	stub_path="$PATH"
	PATH="$stub_dir:$PATH"
	SSH_OPTS=(-o BatchMode=yes) # 探测用最小选项集（避开 bash 3.2 空数组 set -u 坑）
	sleep 300 & stub_qpid=$!
	CURRENT_QEMU_PID="$stub_qpid"
	stub_t0=$SECONDS
	stub_out="$(wait_for_ssh stub-tier 2222 4 "$root/stub-diag" 2>&1)" && stub_rc=0 || stub_rc=$?
	stub_elapsed=$((SECONDS - stub_t0))
	kill "$stub_qpid" 2>/dev/null || true
	wait "$stub_qpid" 2>/dev/null || true
	CURRENT_QEMU_PID=""
	PATH="$stub_path"
	unset SSH_OPTS
	if [ "$stub_rc" = 2 ] && [ "$stub_elapsed" -le 20 ]; then
		echo "self-test ok: ssh 等待 ${stub_elapsed}s 内超时自爆（rc=2）"
		pass=$((pass + 1))
	else
		echo "self-test FAIL: ssh 等待未按期自爆（rc=${stub_rc} elapsed=${stub_elapsed}s）：${stub_out}" >&2
		fail=$((fail + 1))
	fi
	case "$stub_out" in
		*"console.log"*"qemu-cmd.txt"*)
			echo "self-test ok: 超时路径 dump console/qemu-cmd 诊断"
			pass=$((pass + 1))
			;;
		*)
			echo "self-test FAIL: 超时路径诊断输出缺 console/qemu-cmd：${stub_out}" >&2
			fail=$((fail + 1))
			;;
	esac

	# ---- 档位源文件漂移闸（issue #12 判据2：CI 报告与源文件可对账）----
	# 1) schema/结构校验（必填字段 / 枚举 / id 唯一 / 架构-镜像对拍 / 场景集）
	if python3 "$TIERS_PY" check; then
		echo "self-test ok: 档位源文件 schema 校验"
		pass=$((pass + 1))
	else
		echo "self-test FAIL: 档位源文件 schema 校验未过（${TIERS_FILE}）" >&2
		fail=$((fail + 1))
	fi
	# 2) dump（--dump-tiers 的 JSON 视图）与 list 的档位 id 对账
	local dump_ids list_ids
	dump_ids="$(python3 "$TIERS_PY" dump 2>/dev/null | jq -r '.tiers[].id' 2>/dev/null)" || dump_ids=""
	list_ids="$(tier_ids 2>/dev/null)" || list_ids=""
	if [ -n "$dump_ids" ] && [ "$dump_ids" = "$list_ids" ]; then
		echo "self-test ok: dump/list 档位一致（$(printf '%s' "$dump_ids" | tr '\n' ' ')）"
		pass=$((pass + 1))
	else
		echo "self-test FAIL: dump/list 档位不一致：dump=[$dump_ids] list=[$list_ids]" >&2
		fail=$((fail + 1))
	fi
	# 3) 每个档位 id 都能被 --tier 接受（dry-run 级，不起 QEMU）——
	#    档位源新增 id 而脚本拒收（或反之）在此判红；同时校验非默认机型档
	#    （qemu.machine 非空，如 arm64 的 virt）的干跑 QEMU 行含 -machine
	local t t_dry qm_chk bl bl_txt
	for t in $list_ids; do
		t_dry="$(bash "$0" --dry-run --tier "$t" 2>/dev/null)" || t_dry=""
		if [ -n "$t_dry" ]; then
			echo "self-test ok: --dry-run --tier $t 被接受"
			pass=$((pass + 1))
		else
			echo "self-test FAIL: --dry-run --tier $t 被拒（档位源 ↔ 脚本接受性漂移）" >&2
			fail=$((fail + 1))
		fi
		qm_chk="$(tier_field "$t" qemu_machine)"
		if [ -n "$qm_chk" ]; then
			case "$t_dry" in
				*"-machine $qm_chk"*)
					echo "self-test ok: --tier $t 干跑含 -machine $qm_chk"
					pass=$((pass + 1))
					;;
				*)
					echo "self-test FAIL: --tier $t 干跑缺 -machine ${qm_chk}（改 qemu.machine 需同步干跑文案）" >&2
					fail=$((fail + 1))
					;;
			esac
		fi
		# 干跑文案的基线探针列表 == 本档 probes.baseline_attach（防「改源忘改文案」）
		bl="$(tier_field "$t" baseline_attach)"
		if [ -n "$bl" ]; then
			bl_txt="（$(printf '%s' "$bl" | tr ' ' '/')）"
			case "$t_dry" in
				*"$bl_txt"*)
					echo "self-test ok: --tier $t 干跑含基线探针 $bl_txt"
					pass=$((pass + 1))
					;;
				*)
					echo "self-test FAIL: --tier $t 干跑缺基线探针 ${bl_txt}（改 probes.baseline_attach 需同步干跑文案）" >&2
					fail=$((fail + 1))
					;;
			esac
		fi
	done
	# 4) perf 干跑文案的 soak 秒数 == 各 default_run 档 perf.soak_s
	local dry_perf s_txt
	dry_perf="$(bash "$0" --dry-run --perf 2>/dev/null)" || dry_perf=""
	for t in $(python3 "$TIERS_PY" default-list); do
		s_txt="$t=$(tier_field "$t" perf_soak)"
		case "$dry_perf" in
			*"$s_txt"*)
				echo "self-test ok: perf 干跑文案含 $s_txt"
				pass=$((pass + 1))
				;;
			*)
				echo "self-test FAIL: perf 干跑文案缺 ${s_txt}（改 perf.soak_s 需同步干跑文案）" >&2
				fail=$((fail + 1))
				;;
		esac
	done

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
# 不依赖「host 之后的参数仍按选项解析」的宽松行为）。
# `timeout 8` 有界返回（run 49199700156 教训：qemu user-net 在 vCPU 卡固件
# 时不处理 slirp → hostfwd 不 accept / 建连后固件期无 banner → ssh 无限等
# → until 循环体（含截止检查与 sleep）永不执行，1500s 形同虚设）。
# ConnectTimeout 只覆盖 TCP 建连，覆盖不了「建连成功但对端不说话」，故必须
# timeout 兜底；SSH_OPTS 侧另有 BatchMode（禁交互式口令提示）与
# ServerAlive*（已建立连接的死活探测）双保险。
vm_ssh_nowait() {
	local port="$1"; shift
	timeout 8 ssh "${SSH_OPTS[@]}" -n -p "$port" "ci@127.0.0.1" "$@"
}

# ---- 启动失败诊断 dump（stdout，调用方重定向到 stderr）：console 尾部 +
# QEMU 命令 + 已等待时长——挂死/超时路径都要留下「卡在哪一段启动」的证据
dump_boot_diag() { # $1=档位 $2=证据目录 $3=已等待秒数
	local tier="$1" dir="$2" waited="$3"
	echo "[$tier] 已等待 ${waited}s；QEMU pid=${CURRENT_QEMU_PID:-已退出}"
	echo "[$tier] console.log 尾部（$dir/console.log）："
	tail -n 40 "$dir/console.log" 2>/dev/null || echo "（无 console.log）"
	echo "[$tier] qemu-cmd.txt（$dir/qemu-cmd.txt）："
	cat "$dir/qemu-cmd.txt" 2>/dev/null || echo "（无 qemu-cmd.txt）"
}

# ---- 等待 ssh 就绪：SECONDS 绝对截止（不依赖迭代计数），单次探测有界 ----
# 返回 0=就绪；1=QEMU 提前退出；2=超时（两条失败路径都 dump 诊断后返回）。
wait_for_ssh() { # $1=档位 $2=端口 $3=上限秒 $4=证据目录
	local tier="$1" port="$2" limit="$3" dir="$4"
	local start=$SECONDS deadline=$((SECONDS + limit)) waited=0
	log "[$tier] 等待 ssh 就绪（上限 ${limit}s）"
	# 探测输出双丢弃：stdout 也可能被测试侧命令替换的管道牵连（持管道者等死）
	until vm_ssh_nowait "$port" true >/dev/null 2>&1; do
		waited=$((SECONDS - start))
		if ! kill -0 "$CURRENT_QEMU_PID" 2>/dev/null; then
			echo "[$tier] QEMU 进程提前退出，诊断：" >&2
			dump_boot_diag "$tier" "$dir" "$waited" >&2
			return 1
		fi
		if [ "$SECONDS" -ge "$deadline" ]; then
			echo "[$tier] ${limit}s 内 ssh 未就绪（实测 ${waited}s；tcg 慢或启动配方问题），诊断：" >&2
			dump_boot_diag "$tier" "$dir" "$waited" >&2
			return 2
		fi
		sleep 2
		waited=$((SECONDS - start))
	done
	log "[$tier] ssh 就绪（等了 ${waited}s）"
	return 0
}

run_tier() {
	local tier="$1" port="$2"
	local dir="$EVID/$tier"
	mkdir -p "$dir" "$OUT_DIR/images"
	local url img seed accel img_fmt qbin qmachine seed_kind fw_list fw extra
	url="$(tier_image_url "$tier")"
	img="$OUT_DIR/images/$(basename "$url")"
	seed="$OUT_DIR/images/seed-$tier.img"
	img_fmt="$(tier_field "$tier" image_format)"
	qbin="$(tier_field "$tier" qemu_binary)"
	qmachine="$(tier_field "$tier" qemu_machine)"
	seed_kind="$(tier_field "$tier" seed_attach)"
	extra="$(tier_field "$tier" qemu_extra)"
	CURRENT_QEMU_PID=""

	log "[$tier] $(tier_label "$tier")"

	# 1) 镜像（缓存 + 断点续传；格式按档位源文件 image.format，放大 6G 供
	#    VM 内 apt 安装用）。缓存在共享 images/ 目录（不进 evidence artifact
	#    ——首跑 1.4GB 的教训）。
	if [ ! -f "$img" ]; then
		log "[$tier] 下载镜像 $url"
		curl -fL --retry 3 -C - -o "$img" "$url"
	else
		log "[$tier] 复用已缓存镜像 $img"
	fi
	qemu-img resize -f "$img_fmt" "$img" +6G >/dev/null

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

	# 3) 启动 QEMU（串口进 console.log 便于排查启动失败）。binary / machine /
	#    加速 / seed 挂载 / EFI 固件均来自档位源文件——arm64 档即
	#    qemu-system-aarch64 + -machine virt + EFI 固件 + seed 作 virtio 盘。
	accel="$(qemu_accel_args "$tier")"
	fw_list="$(tier_field "$tier" firmware)"
	fw="$(resolve_firmware "$tier")"
	if [ -n "$fw_list" ] && [ -z "$fw" ]; then
		echo "[$tier] 找不到 EFI 固件（候选：${fw_list}；安装 qemu-efi-aarch64 或调整档位源文件 qemu.firmware）" >&2
		RUN_FAILURES=$((RUN_FAILURES + 1))
		return 0
	fi
	local seed_disp=""
	if [ "$seed_kind" = "virtio-disk" ]; then
		seed_disp="-drive file=$seed,format=raw,if=virtio"
	else
		seed_disp="-cdrom $seed"
	fi
	log "[$tier] 启动 QEMU（accel: $(echo "$accel" | cut -d' ' -f1)）"
	{
		echo "$qbin $accel${qmachine:+ -machine $qmachine}${fw:+ -bios $fw} -m $VM_MEM_MB -smp $VM_CPUS \\"
		echo "  -drive file=$img,format=$img_fmt,if=virtio $seed_disp \\"
		echo "  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22 -device virtio-net-pci,netdev=n0 \\"
		echo "  -display none -serial file:$dir/console.log"
	} > "$dir/qemu-cmd.txt"
	# 参数组装：accel/machine/bios 为档位源文件给出的参数串，按词展开
	# （set -- 后逐项 append，seed/镜像路径保持引号不拆词）
	# shellcheck disable=SC2086  # accel 为成对参数串
	set -- "$qbin" $accel
	if [ -n "$qmachine" ]; then
		set -- "$@" -machine "$qmachine"
	fi
	if [ -n "$fw" ]; then
		set -- "$@" -bios "$fw"
	fi
	set -- "$@" -m "$VM_MEM_MB" -smp "$VM_CPUS" -drive "file=$img,format=$img_fmt,if=virtio"
	if [ "$seed_kind" = "virtio-disk" ]; then
		set -- "$@" -drive "file=$seed,format=raw,if=virtio"
	else
		set -- "$@" -cdrom "$seed"
	fi
	set -- "$@" -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" \
		-device virtio-net-pci,netdev=n0 \
		-display none -serial "file:$dir/console.log"
	if [ -n "$extra" ]; then
		# 档位源文件 qemu.extra_args（启动配方试验位，如 -boot menu=off）
		# shellcheck disable=SC2086  # 参数串按词追加
		set -- "$@" $extra
		echo "  $extra" >> "$dir/qemu-cmd.txt"
	fi
	"$@" &
	CURRENT_QEMU_PID=$!

	# 4) 等 ssh：SECONDS 绝对截止 + 单探 timeout（见 wait_for_ssh；启动诊断
	#    模式用更短的 BOOT_DIAG_SSH_TIMEOUT 让配方问题快速自爆）
	local ssh_limit="$SSH_TIMEOUT" wrc=0
	if [ "$BOOT_DIAG" = 1 ]; then
		ssh_limit="$BOOT_DIAG_SSH_TIMEOUT"
	fi
	wait_for_ssh "$tier" "$port" "$ssh_limit" "$dir" || wrc=$?
	if [ "$wrc" -ne 0 ]; then
		RUN_FAILURES=$((RUN_FAILURES + 1))
		CURRENT_QEMU_PID=""
		return 0
	fi

	# 启动诊断模式（BOOT_DIAG=1）：只验证「能起盘 + ssh 就绪」，采集启动证据
	# 后关机退出——跳过传感器/场景与矩阵验证（arm64 启动配方快速迭代）
	if [ "$BOOT_DIAG" = 1 ]; then
		log "[$tier] BOOT_DIAG=1：采集启动诊断 → $dir/boot-diag.txt（跳过矩阵验证）"
		printf '%s\n' "$BOOT_DIAG_REMOTE" | vm_ssh "$port" "sudo bash -s" \
			> "$dir/boot-diag.txt" 2>&1 \
			|| log "[$tier] boot-diag 采集部分失败（见 $dir/boot-diag.txt）"
		if [ "$KEEP_VM" = 1 ]; then
			log "[$tier] --keep-vm：保留 VM（ssh: 127.0.0.1:${port}；停止: kill ${CURRENT_QEMU_PID}）"
		else
			vm_ssh_nowait "$port" "sudo shutdown -h now" >/dev/null 2>&1 || true
			sleep 3
			kill "$CURRENT_QEMU_PID" 2>/dev/null || true
			wait "$CURRENT_QEMU_PID" 2>/dev/null || true
		fi
		CURRENT_QEMU_PID=""
		return 0
	fi

	# 5) 二进制 + 场景脚本入 VM + 远端验证（单会话；参数经 bash -s -- 传入）
	scp "${SSH_OPTS[@]}" -P "$port" "$SENSOR_BIN" "ci@127.0.0.1:/tmp/ebpf_sensor" >/dev/null
	scp "${SSH_OPTS[@]}" -P "$port" "$SCENARIOS_SCRIPT" "ci@127.0.0.1:/tmp/correctness-scenarios.sh" >/dev/null
	# perf 压测（PERF=1）：soak 秒数缺省按档位源文件 perf.soak_s，可被
	# PERF_SOAK_S / --perf-soak 覆盖；soak 为 0 时远端 perf 段整体跳过。
	local perf_flag="$PERF" perf_soak=0
	if [ "$PERF" = 1 ]; then
		perf_soak="${PERF_SOAK_S:-}"
		if [ -z "$perf_soak" ]; then
			perf_soak="$(tier_field "$tier" perf_soak)"
		fi
	fi
	# 正确性场景集来自档位源文件 scenarios（逗号分隔传给远端，避免命令串分词）
	local scen_csv
	scen_csv="$(tier_field "$tier" scenarios | tr ' ' ',')"
	local perf_desc=""
	if [ "$PERF" = 1 ]; then
		perf_desc=" → perf 压测 soak ${perf_soak}s"
	fi
	log "[$tier] 运行 VM 内验证（doctor → probe → 就绪等待 ${PROBE_WINDOW}s → SIGKILL → bpftool 对拍 → 正确性场景 $(echo "$scen_csv" | tr ',' '/')${perf_desc}）"
	local tier_rc=0
	set +e
	printf '%s\n' "$REMOTE_TEST" | vm_ssh "$port" "sudo bash -s -- /tmp/ebpf_sensor 45 10s $tier $PROBE_WINDOW $CORRECTNESS_DURATION $CORRECTNESS_INTERVAL $perf_flag $perf_soak $scen_csv"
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
# phase_of 口径：first-status-wins——取该探针首个 probe.status 相位（历史
# 口径，不改判定基序）。首发 degraded 语义为「已 attach 的运行期降级」：
# manage-agent#47 vfs 的 page_fault_user 无 arm64 tracepoint → vmstat-only
# 注记先于 started 发出（run 49216178418 实证：degraded→started 两连发），
# offcpu 则是 started 先、degraded 后——两种次序都按首发判，但 degraded
# 不再落入 default→「状态缺失」的假 FAIL（同 offcpu 首相位坑）。
phase_of() { # $1=probe 名 $2=probe.out → started|failed|skipped|degraded|空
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
	# exp_lf 在循环内判定（expect.load_fail）——赋值必须在循环前（CI bash 5.x
	# set -u 下引用循环后才赋值的变量即 unbound，run 49659673069 实证）。
	local exp_lf
	exp_lf="$(tier_field "$tier" expect_load_fail)"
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
				# reason 必须先取：load_fail 判定要匹配它（原先挪到分支尾，case
				# 读到的是上一轮循环残留的 $rs——run 49661451190 实证 case 永不命中）。
				rs="$(reason_of "$nm" "$art/probe.out")"
				if [ "$en" = "true" ]; then
					# 档位源 expect.load_fail 显式声明 + 内核结构性 reason（与
					# correctness-scenarios.sh kernel_unsupported_reason 同口径）
					# → PASS-DEGRADED：4.19 档 verifier/BTF/ringbuf 能力缺口是
					# 档位台账的一部分（degrade 语义），不判败档；reason 留档
					# 可见，未来重编 4.19 兼容产物后从清单摘除即恢复硬判。
					# 条件用 case 判定（SC2337：grep -q|pipefail 竞态，r21 教训）。
					case " $exp_lf " in
						*" $nm "*)
							case "$rs" in
								*"unsupported by this kernel"*|*"no BTF"*|*"/sys/kernel/btf/vmlinux not found"*|*"CO-RE relocation"*|*"variable stack access"*|*"invalid indirect read from stack"*|*"not supported"*)
									verdict="PASS-DEGRADED"
									n_degraded=$((n_degraded + 1))
									rs="load_fail（档位源 expect.load_fail 声明的内核结构性不可载）：$rs"
									;;
								*)
									verdict="FAIL"
									n_fail=$((n_fail + 1))
									;;
							esac
							;;
						*)
							verdict="FAIL"
							n_fail=$((n_fail + 1))
							;;
					esac
				else
					verdict="PASS-DEGRADED"
					n_degraded=$((n_degraded + 1))
				fi
				;;
			skipped)
				verdict="PASS-DEGRADED"
				n_degraded=$((n_degraded + 1))
				;;
			degraded)
				# 首发 degraded = 已 attach 的运行期降级注记（#47 vmstat-only
				# 等）：计入既有降级计数器（不败档、不进 fail）——探针本体已
				# 挂载（first-status-wins 下其后的 started 不再取）；reason 取
				# 该 degraded 事件自带的降级说明
				verdict="PASS-DEGRADED"
				n_degraded=$((n_degraded + 1))
				rs="$(jq -r --arg p "$nm" 'select(.record=="probe.status" and ((.probe|type)=="string") and .probe==$p and .phase=="degraded") | .reason // ""' \
					"$art/probe.out" 2>/dev/null)" || rs=""
				if [ -z "$rs" ]; then rs="已 attach 的运行期降级（首发 degraded）"; fi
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

	# 档位附加预期（#12：全部读档位源文件 probes.*，不再硬编码 old/new 分支）：
	#   baseline_attach 无 BTF 依赖的基线探针必须 ATTACHED（任何 ≥4.19 内核
	#                   都应可用；降级档与 arm64 档在源文件中设置）
	#   min_attached    至少 attach 该数量（全量档 = 1：全部降级的 6.8 不叫全量档）
	local bl min_att bp
	bl="$(tier_field "$tier" baseline_attach)"
	if [ -n "$bl" ]; then
		for bp in $bl; do
			# started 或首发 degraded（已 attach 带降级）都算基线达成
			case "$(phase_of "$bp" "$art/probe.out")" in
				started|degraded)
					echo "PASS-BASELINE-ATTACH ${bp}（无 BTF 依赖，本档必须 attach）" >> "$art/assertions.txt"
					;;
				*)
					echo "FAIL 基线探针未 attach: ${bp}（无 BTF 依赖，任何 ≥4.19 内核都应可用）" >> "$art/assertions.txt"
					ok=0
					;;
			esac
		done
	fi
	min_att="$(tier_field "$tier" min_attached)"
	if [ "$min_att" -gt 0 ] && [ "$n_attached" -lt "$min_att" ]; then
		if [ "$n_attached" -eq 0 ]; then
			echo "FAIL 全量档零 attach：doctor 判可用探针无一 attached" >> "$art/assertions.txt"
		else
			echo "FAIL 档位 attach 数不足：${n_attached} < ${min_att}（档位源文件 probes.min_attached）" >> "$art/assertions.txt"
		fi
		ok=0
	fi

	# 档位静态期望（#12：档位源文件 expect.*；仅非空列表生效——旧/新两档为空，
	# 保持 doctor×事件 的动态判定语义；arm64 等档位按架构实况设置）：
	#   supported doctor 必须判可用（架构能力回归即红）
	#   attach     必须 attach 达成（started 事件；首发 degraded=已 attach 带
	#              降级同样满足——manage-agent#47 vmstat-only 实况）
	#   degrade    doctor 必须判不可用（结构化降级符合预期）
	local exp_s exp_a exp_d p p_en p_ph
	exp_s="$(tier_field "$tier" expect_supported)"
	exp_a="$(tier_field "$tier" expect_attach)"
	exp_d="$(tier_field "$tier" expect_degrade)"
	for p in $exp_s; do
		p_en="$(jq -r --arg p "$p" '.probes[] | select(.probe==$p) | .enabled' \
			"$art/doctor.json" 2>/dev/null)" || p_en=""
		if [ "$p_en" != "true" ]; then
			echo "FAIL 档位预期 supported 探针被 doctor 判不可用: ${p}（实际=${p_en:-未列出}，档位源文件 expect.supported）" >> "$art/assertions.txt"
			ok=0
		fi
	done
	for p in $exp_a; do
		p_ph="$(phase_of "$p" "$art/probe.out")"
		case "$p_ph" in
			started|degraded) ;; # degraded=已 attach 带降级（#47），视为 attach 达成
			*)
				echo "FAIL 档位预期 attach 探针未 attach: ${p}（事件=${p_ph:-none}，档位源文件 expect.attach）" >> "$art/assertions.txt"
				ok=0
				;;
		esac
	done
	for p in $exp_d; do
		p_en="$(jq -r --arg p "$p" '.probes[] | select(.probe==$p) | .enabled' \
			"$art/doctor.json" 2>/dev/null)" || p_en=""
		if [ "$p_en" != "false" ]; then
			echo "FAIL 档位预期降级探针 doctor 判定不符: ${p}（期望 enabled=false，实际=${p_en:-未列出}，档位源文件 expect.degrade）" >> "$art/assertions.txt"
			ok=0
		fi
	done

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

	# bpftool 泄漏对拍降级可见性（old419 degrade）：summary.env 的
	# bpftool_degraded=1 → info 行落 assertions.txt（降级必须可见，不许静默）。
	local bpftool_degraded
	bpftool_degraded="$(grep '^bpftool_degraded=' "$art/summary.env" 2>/dev/null | head -1 | cut -d= -f2)"
	if [ "${bpftool_degraded:-0}" = "1" ]; then
		echo "info 泄漏对拍降级：bpftool 不可用（old419 归档源无 bpftool 包），A3/A4 skipped；探针 attach 与场景对账不受影响" >> "$art/assertions.txt"
	fi

	# ---- perf 常驻开销压测判定（issue manage-agent #52；PERF=1 时远端产出）----
	# 证据：perf-sensor.csv（10s/行，phase=pre/ondemand/recovery/steady/load/
	# ttlunload）+ perf.env（时间线/退出方式）+ perf-probe.out（profile.artifact
	# 卸载产物）。门槛语义（#12：hard/info 由档位源文件 perf.gate 决定）：
	#   gate=hard（全量档）硬判——判据1 rss_peak≤50MiB；判据2 cpu_steady≤1%
	#   （单核，稳态窗 recovery+steady ≥300s 均值）；判据3 按需 profile_oncpu
	#   到时限卸载（profile.artifact）+ RSS 回落、TTL 卸载后 memlock 回落、
	#   SIGTERM 优雅退出、稳态采样不缺行；任一超限写 FAIL PERF 行（档位必败）。
	#   gate=info（降级档）同口径只记 info 对照——降级路径不同，产品门槛
	#   （1.0 发布门槛 #4）针对全量档；对照数值进 summary.json/perf 曲线供跨档比较。
	local perf_json=""
	if [ -f "$art/perf-sensor.csv" ] && [ -f "$art/perf.env" ]; then
		local pm kv kk vv
		local rows=0 rss_peak_kb=0 st_n=0 rss_steady_mean_kb=0 lck_steady_mean_kb=0
		local lck_after_max_kb=0 cpu_steady_pct=0 cpu_steady_max_pct=0
		local cpu_ondemand_max_pct=0 cpu_load_pct=0 sys_steady_pct=0 sys_load_pct=0
		local recover_s=-1
		local profile_s soak_s exit_mode
		profile_s="$(grep "^profile_s=" "$art/perf.env" | head -1 | cut -d= -f2)"
		soak_s="$(grep "^soak_s=" "$art/perf.env" | head -1 | cut -d= -f2)"
		exit_mode="$(grep "^exit_mode=" "$art/perf.env" | head -1 | cut -d= -f2)"
		[ -n "$profile_s" ] || profile_s=60
		[ -n "$soak_s" ] || soak_s=0
		[ -n "$exit_mode" ] || exit_mode=unknown
		# 指标两遍读 CSV：先按 phase 聚合均值/峰值，再找 profile 卸载后
		# 首个回落到稳态均值 1.05× 内的采样点（recover_s = 该点 t - profile_s）
		pm="$(awk -F, -v ps="$profile_s" '
			NR == 1 { next }
			{
				cnt++
				t[cnt] = $1 + 0; ph[cnt] = $2; rss[cnt] = $3 + 0
				lck[cnt] = $4 + 0; cpu[cnt] = $7 + 0; sys[cnt] = $8 + 0
			}
			END {
				peak = 0; st_n = 0; st_rss = 0; st_lck = 0; st_cpu = 0; st_sys = 0; st_max = 0
				on_n = 0; on_max = 0; ld_n = 0; ld_cpu = 0; ld_sys = 0; tu_lck = 0
				for (i = 1; i <= cnt; i++) {
					if (ph[i] == "pre") continue
					if (rss[i] > peak) peak = rss[i]
					if (ph[i] == "ondemand") { on_n++; if (cpu[i] > on_max) on_max = cpu[i] }
					else if (ph[i] == "recovery" || ph[i] == "steady") {
						st_n++; st_rss += rss[i]; st_lck += lck[i]; st_cpu += cpu[i]; st_sys += sys[i]
						if (cpu[i] > st_max) st_max = cpu[i]
					}
					else if (ph[i] == "load") { ld_n++; ld_cpu += cpu[i]; ld_sys += sys[i] }
					else if (ph[i] == "ttlunload") { if (lck[i] > tu_lck) tu_lck = lck[i] }
				}
				st_mean = (st_n > 0 ? st_rss / st_n : 0)
				rec = -1
				if (st_mean > 0) {
					for (i = 1; i <= cnt; i++) {
						if (t[i] > ps && ph[i] != "pre" && rss[i] <= st_mean * 1.05) {
							rec = t[i] - ps
							break
						}
					}
				}
				printf "rows=%d rss_peak_kb=%d st_n=%d rss_steady_mean_kb=%.0f lck_steady_mean_kb=%.0f lck_after_max_kb=%d cpu_steady_pct=%.2f cpu_steady_max_pct=%.2f cpu_ondemand_max_pct=%.2f cpu_load_pct=%.2f sys_steady_pct=%.2f sys_load_pct=%.2f recover_s=%d\n", \
					cnt, peak, st_n, st_mean, (st_n > 0 ? st_lck / st_n : 0), tu_lck, \
					(st_n > 0 ? st_cpu / st_n : 0), st_max, on_max, \
					(ld_n > 0 ? ld_cpu / ld_n : 0), (st_n > 0 ? st_sys / st_n : 0), \
					(ld_n > 0 ? ld_sys / ld_n : 0), rec
			}' "$art/perf-sensor.csv")"
		for kv in $pm; do
			kk="${kv%%=*}"
			vv="${kv#*=}"
			case "$kk" in
				rows) rows="$vv" ;;
				rss_peak_kb) rss_peak_kb="$vv" ;;
				st_n) st_n="$vv" ;;
				rss_steady_mean_kb) rss_steady_mean_kb="$vv" ;;
				lck_steady_mean_kb) lck_steady_mean_kb="$vv" ;;
				lck_after_max_kb) lck_after_max_kb="$vv" ;;
				cpu_steady_pct) cpu_steady_pct="$vv" ;;
				cpu_steady_max_pct) cpu_steady_max_pct="$vv" ;;
				cpu_ondemand_max_pct) cpu_ondemand_max_pct="$vv" ;;
				cpu_load_pct) cpu_load_pct="$vv" ;;
				sys_steady_pct) sys_steady_pct="$vv" ;;
				sys_load_pct) sys_load_pct="$vv" ;;
				recover_s) recover_s="$vv" ;;
			esac
		done
		local rss_peak_mib rss_mean_mib lck_mean_mib
		rss_peak_mib="$(awk -v k="$rss_peak_kb" "BEGIN{printf \"%.1f\", k / 1024}")"
		rss_mean_mib="$(awk -v k="$rss_steady_mean_kb" "BEGIN{printf \"%.1f\", k / 1024}")"
		lck_mean_mib="$(awk -v k="$lck_steady_mean_kb" "BEGIN{printf \"%.1f\", k / 1024}")"

		# 按需探针 profile_oncpu 的启动/到时限卸载证据（事件流在 perf-probe.out）
		local prof_started=0 prof_art=0 prof_reason=""
		if [ -f "$art/perf-probe.out" ]; then
			prof_started="$(jq -s '[.[] | select(.record=="probe.status" and .probe=="profile_oncpu" and .phase=="started")] | length' "$art/perf-probe.out" 2>/dev/null)" || prof_started=0
			prof_art="$(jq -s '[.[] | select(.record=="profile.artifact")] | length' "$art/perf-probe.out" 2>/dev/null)" || prof_art=0
			prof_reason="$(jq -r '[.[] | select(.record=="probe.status" and .probe=="profile_oncpu" and (.phase=="failed" or .phase=="skipped"))][0].reason // ""' "$art/perf-probe.out" 2>/dev/null)" || prof_reason=""
		fi
		[ -n "$prof_started" ] || prof_started=0
		[ -n "$prof_art" ] || prof_art=0

		echo "info PERF metrics rows=$rows rss_peak=${rss_peak_mib}MiB rss_steady_mean=${rss_mean_mib}MiB lck_steady_mean=${lck_mean_mib}MiB lck_after_max=${lck_after_max_kb}KB cpu_steady=${cpu_steady_pct}% cpu_steady_max=${cpu_steady_max_pct}% cpu_ondemand_max=${cpu_ondemand_max_pct}% cpu_load=${cpu_load_pct}% sys_steady=${sys_steady_pct}% sys_load=${sys_load_pct}% recover_s=$recover_s profile_started=$prof_started profile_unloaded=$prof_art exit_mode=$exit_mode" >> "$art/assertions.txt"

		local perf_ok=1
		local perf_gate
		perf_gate="$(tier_field "$tier" perf_gate)"
		if [ "$perf_gate" = "hard" ]; then
			# 判据2 前置：稳态采样不缺行（缺行=传感器中途退出，无法出 5 分钟均值）
			if [ "$st_n" -lt 10 ]; then
				echo "FAIL PERF 稳态采样不足：recovery/steady 行=$st_n < 10（传感器可能中途退出，明细 perf-sensor.csv）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			# 判据1：常驻态 RSS ≤ 50MiB
			if [ "$rss_peak_kb" -gt 51200 ]; then
				echo "FAIL PERF rss_peak=${rss_peak_mib}MiB > 50MiB（#52 判据1 常驻态 RSS）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			# 判据2：稳态 CPU ≤ 1%（单核，稳态窗均值）
			if awk -v c="$cpu_steady_pct" 'BEGIN{exit !(c > 1.0)}'; then
				echo "FAIL PERF cpu_steady=${cpu_steady_pct}% > 1%（#52 判据2 单核稳态均值，窗口=$((st_n * 10))s）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			# 判据3：按需探针到时限卸载 + 回落曲线
			if [ "$prof_started" -gt 0 ] && [ "$prof_art" -eq 0 ]; then
				echo "FAIL PERF profile_oncpu 已启动但无 profile.artifact（到时限卸载未发生，#52 判据3）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			if [ "$prof_started" -gt 0 ] && [ "$recover_s" -lt 0 ] \
				&& awk -v p="$rss_peak_kb" -v m="$rss_steady_mean_kb" 'BEGIN{exit !(m > 0 && p > m * 1.2)}'; then
				echo "FAIL PERF 按需探针卸载后 RSS 未回落（峰值 ${rss_peak_mib}MiB > 稳态均值 1.2×，#52 判据3）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			# 判据3：TTL 限时卸载后 memlock（BPF map 计费）回落
			if [ "$lck_steady_mean_kb" -gt 1024 ] && [ "$((lck_after_max_kb * 10))" -gt "$lck_steady_mean_kb" ]; then
				echo "FAIL PERF TTL 卸载后 memlock 未回落：lck_after_max=${lck_after_max_kb}KB vs 稳态均值 ${lck_steady_mean_kb}KB（#52 判据3）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			# 退出方式：SIGTERM 优雅卸载（forced/died = 卸载路径异常）
			if [ "$exit_mode" != "term" ]; then
				echo "FAIL PERF 退出方式=${exit_mode}（期望 term=SIGTERM 优雅卸载，#52 判据3）" >> "$art/assertions.txt"
				perf_ok=0
			fi
			if [ "$prof_started" -eq 0 ]; then
				echo "info PERF profile_oncpu 未启动（reason=${prof_reason:-无事件}）——按需探针回落曲线本档不适用" >> "$art/assertions.txt"
			fi
			if [ "$perf_ok" = 1 ]; then
				echo "ok   PERF rss_peak=${rss_peak_mib}MiB cpu_steady=${cpu_steady_pct}% recover_s=${recover_s}s exit_mode=${exit_mode}（#52 判据1/2/3 通过）" >> "$art/assertions.txt"
			fi
		else
			echo "info PERF 对照档（降级路径不同，不作硬判定） rss_peak=${rss_peak_mib}MiB cpu_steady=${cpu_steady_pct}% cpu_ondemand_max=${cpu_ondemand_max_pct}% cpu_load=${cpu_load_pct}% recover_s=${recover_s}s exit_mode=$exit_mode" >> "$art/assertions.txt"
			if [ "$prof_started" -eq 0 ]; then
				echo "info PERF profile_oncpu 未启动（reason=${prof_reason:-无事件}）——按需探针回落曲线本档不适用" >> "$art/assertions.txt"
			fi
		fi
		if [ "$perf_ok" = 0 ]; then
			ok=0
		fi
		perf_json="$(printf '{"rows":%s,"soak_s":%s,"rss_peak_kb":%s,"rss_steady_mean_kb":%s,"lck_steady_mean_kb":%s,"lck_after_max_kb":%s,"cpu_steady_pct":%s,"cpu_steady_max_pct":%s,"cpu_ondemand_max_pct":%s,"cpu_load_pct":%s,"sys_steady_pct":%s,"recover_s":%s,"profile_started":%s,"profile_unloaded":%s,"exit_mode":"%s","gate":"%s","gate_hard":%s}' \
			"$rows" "$soak_s" "$rss_peak_kb" "$rss_steady_mean_kb" "$lck_steady_mean_kb" \
			"$lck_after_max_kb" "$cpu_steady_pct" "$cpu_steady_max_pct" "$cpu_ondemand_max_pct" \
			"$cpu_load_pct" "$sys_steady_pct" "$recover_s" \
			"$([ "$prof_started" -gt 0 ] && echo true || echo false)" \
			"$([ "$prof_art" -gt 0 ] && echo true || echo false)" \
			"$exit_mode" \
			"$([ "$perf_gate" = hard ] && { [ "$perf_ok" = 1 ] && echo pass || echo fail; } || echo info)" \
			"$([ "$perf_gate" = hard ] && echo true || echo false)")"
	fi

	# 档位 summary.json（机器可读证据）
	{
		echo "{"
		echo "  \"tier\": \"$tier\","
		echo "  \"label\": \"$(tier_label "$tier")\","
		echo "  \"kernel\": \"$(head -1 "$art/kernel.txt")\","
		echo "  \"arch\": \"$(tail -1 "$art/kernel.txt")\","
		echo "  \"supported\": $(jq -r '.supported' "$art/doctor.json"),"
		echo "  \"attached\": $n_attached,"
		echo "  \"degraded\": $n_degraded,"
		echo "  \"failed\": $n_fail,"
		echo "  \"noted\": $n_note,"
		echo "  \"correctness_ok\": $n_cor_ok,"
		echo "  \"correctness_fail\": $n_cor_fail,"
		if [ -n "$perf_json" ]; then
			echo "  \"perf\": $perf_json,"
		fi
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

# ---- --self-test：只需 jq + python3（判定逻辑与 QEMU 无关）----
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
	FIRST_TIER="$(printf '%s\n' "$RUN_TIERS" | head -1)"
	echo "QEMU 加速: $(qemu_accel_args "$FIRST_TIER")"
	echo "VM 规格: ${VM_CPUS} vCPU / ${VM_MEM_MB}MB / ssh 经 hostfwd 127.0.0.1:${PORT_BASE}(+1)"
	echo "ssh 等待上限: ${SSH_TIMEOUT}s；探针 TTL 45s / 聚合窗口 10s / 就绪窗口 ${PROBE_WINDOW}s；SIGKILL 后 bpftool prog/map 对拍"
	if [ "$BOOT_DIAG" = 1 ]; then
		echo "启动诊断模式（BOOT_DIAG=1）: 等 ssh 上限 ${BOOT_DIAG_SSH_TIMEOUT}s → 采集 boot-diag 证据后退出（跳过矩阵验证与报告）"
	fi
	echo "传感器: $SENSOR_BIN"
	echo "判定语义: 逐探针对账（doctor 决策 × probe.status 事件），无数量等式；"
	echo "  started→PASS-ATTACHED；degraded(已 attach 的运行期降级)→PASS-DEGRADED；failed/skipped→按 doctor 决策 PASS-DEGRADED 或 FAIL；"
	echo "  doctor 判可用+runner 已实现+无事件→FAIL(状态缺失)；runner 未实现→NOTE。"
	echo "  旧档额外要求基线探针（sched_runqlat/blockio_latency）ATTACHED。"
	echo "正确性场景阶段（排在 SIGKILL/残留对拍之后，每档）:"
	echo "  脚本: ${SCENARIOS_SCRIPT}（scp 到 VM /tmp/correctness-scenarios.sh，SENSOR_BIN=VM 内传感器）"
	echo "  前置: apt 装 fio（失败仅降级脚本内置 dd 回退，记 info 行不判失败）；losetup/python3/ping 云镜像自带"
	echo "  场景: PROBE=$(tier_field "$FIRST_TIER" scenarios | tr ' ' '/') 各 DURATION=${CORRECTNESS_DURATION}s 负载 + ${CORRECTNESS_INTERVAL}s 聚合窗口"
	echo "        （尾窗 flush=2×INTERVAL+2=12s；三场景合计 ≈3 分钟/档，两档 +6 分钟）"
	echo "  对账: blockio→/proc/diskstats 差值+撞键计数；vfs→pgmajfault 差值+标签护栏；"
	echo "        irq→/proc/softirqs+/proc/interrupts 差值逐 vec/IRQ"
	echo "  判定: 场景脚本 exit 0→ok CORRECTNESS（含 SKIP，不败档）；exit 1/2→FAIL CORRECTNESS（档位必败）；"
	echo "        主机侧 assert_tier 计 correctness_ok/correctness_fail 进 summary.json"
	echo "  证据: evidence/<tier>/ebpf-matrix/correctness-<probe>.txt + correctness/<probe>/"
	if [ "$PERF" = 1 ]; then
		echo "perf 常驻开销压测阶段（PERF=1，排在正确性场景之后，每档追加；默认关）:"
		echo "  时间线: pre 环境基线 10s → -probe all（profile_oncpu ${PROFILE_S}s 到时限自动卸载=按需探针峰值窗）→"
		echo "          无负载稳态（新档 soak=420 时 [60,360]s = 300s，即判据2 的 5 分钟均值口径；旧档 soak=240 对照）→"
		echo "          轻负载窗 ${LOAD_LEN}s（loopback ping 洪泛 + fsync 突发）→ TTL 看门狗卸载回落 ${TAIL_S}s → SIGTERM 退出"
		echo "  采样: /proc/<pid>/{status,stat} + /proc/stat 每 ${SAMPLE_S}s → perf-sensor.csv（+ perf.env / perf-probe.out）"
		echo "  门槛: rss_peak≤50MiB、cpu_steady≤1%（单核稳态均值）、按需/TTL 卸载回落、优雅退出——"
		echo "        新档（全量档）硬判 FAIL PERF（败档）；旧档（降级档）同口径只记 info 对照（降级路径不同）"
		echo "  soak 秒数: new=420 / old=240${PERF_SOAK_S:+（--perf-soak/PERF_SOAK_S 覆盖为 ${PERF_SOAK_S}）}"
	else
		echo "perf 压测阶段: 跳过（PERF=0；--perf 或 PERF=1 启用，工作流 workflow_dispatch 的 perf 输入）"
	fi
	i=0
	for t in $RUN_TIERS; do
		i=$((i + 1))
		echo "---- 档位 $i: $(tier_label "$t") ----"
		echo "  镜像: $(tier_image_url "$t")（缓存到 $OUT_DIR/images/，qemu-img resize +6G）"
		echo "  cloud-init: cloud-localds 生成 seed（临时 ed25519 key，ci 用户免密 sudo）"
		# QEMU 形态（binary/machine/加速/固件/seed 挂载）来自档位源文件
		qm_dry="$(tier_field "$t" qemu_machine)"
		fw_cand_dry="$(tier_field "$t" firmware)"
		fw_res_dry="$(resolve_firmware "$t")"
		mq_dry=""
		if [ -n "$qm_dry" ]; then mq_dry="-machine $qm_dry "; fi
		bios_dry=""
		if [ -n "$fw_cand_dry" ]; then
			bios_dry="-bios ${fw_res_dry:-<未安装，候选: $fw_cand_dry>} "
		fi
		sd_dry="-cdrom <seed>"
		if [ "$(tier_field "$t" seed_attach)" = "virtio-disk" ]; then
			sd_dry="-drive file=<seed>,format=raw,if=virtio"
		fi
		fmt_dry="$(tier_field "$t" image_format)"
		echo "  QEMU: $(tier_field "$t" qemu_binary) $(qemu_accel_args "$t") ${mq_dry}${bios_dry}-m ${VM_MEM_MB} -smp ${VM_CPUS} \\"
		echo "        -drive file=<image>,format=$fmt_dry,if=virtio $sd_dry -display none \\"
		echo "        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$((PORT_BASE + i - 1))-:22 -device virtio-net-pci,netdev=n0 \\"
		echo "        -serial file:<证据目录>/console.log"
		echo "  VM 内: cloud-init 就绪 + 时间同步 → 装 bpftool → 基线快照 → -doctor →"
		echo "         -probe all -ttl 45s → 就绪等待（逐探针终态事件，≤${PROBE_WINDOW}s）→"
		echo "         during 快照 → SIGKILL → after 快照 → 残留 id 对拍（非空即败）→"
		echo "         装 fio（失败降级）→ 正确性场景 $(tier_field "$t" scenarios | tr ' ' '/')（各 ${CORRECTNESS_DURATION}s 负载，尾窗 12s）→"
		echo "         ok/FAIL CORRECTNESS 行进 assertions.txt（SKIP 不败档）→ 证据回传"
	done
	echo "== 计划结束（真实执行建议在 CI nightly/manual：.github/workflows/ebpf-kernel-matrix.yaml）=="
	exit 0
fi

# ---- 真实执行的依赖 ----
if ! command -v jq >/dev/null 2>&1; then
	die "缺少依赖：jq（CI ubuntu runner 自带；本机调试需安装）"
fi
if ! command -v timeout >/dev/null 2>&1; then
	die "缺少依赖：timeout（vm_ssh_nowait 有界探测；GNU coreutils，CI ubuntu 自带；macOS 需 coreutils/gtimeout）"
fi
# 启动诊断模式不跑矩阵验证 → 传感器与场景脚本不必在场（快速迭代启动配方）
if [ "$BOOT_DIAG" != 1 ]; then
	SENSOR_BIN="$(resolve_sensor)"
	log "传感器: $SENSOR_BIN"
	resolve_scenarios
	log "正确性场景脚本: $SCENARIOS_SCRIPT"
else
	log "BOOT_DIAG=1：跳过传感器/场景解析（启动诊断模式）"
fi

# 共享的临时 ssh key（放在 OUT_DIR，不进 evidence artifact）
mkdir -p "$OUT_DIR"
SSH_KEY="$OUT_DIR/matrix-key"
if [ ! -f "$SSH_KEY" ]; then
	ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C ebpf-kernel-matrix -q
fi
PUBKEY="$(cat "$SSH_KEY.pub")"

# BatchMode=yes 禁交互式提示（口令/主机密钥问询会无限等）；ConnectTimeout=3
# 只管 TCP 建连（loopback 即时，3s 足够）；ServerAlive* 对已建连接做死活探测
# （15s×3≈45s 判死）——与 vm_ssh_nowait 的 timeout 8 共同保证探测有界返回
SSH_OPTS=(-i "$SSH_KEY"
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o BatchMode=yes -o ConnectTimeout=3
	-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o LogLevel=ERROR)


# ---- 执行（档位序列来自档位源文件：both → default_run 档位）----
i=0
for t in $RUN_TIERS; do
	i=$((i + 1))
	run_tier "$t" "$((PORT_BASE + i - 1))"
done

# 启动诊断模式：不生成矩阵报告——证据就是各档 evidence/<tier>/ 下的
# console.log / qemu-cmd.txt / boot-diag.txt（workflow artifact 照常上传）
if [ "$BOOT_DIAG" = 1 ]; then
	log "BOOT_DIAG=1 完成（证据: $EVID/<档位>/{console.log,qemu-cmd.txt,boot-diag.txt}）"
	if [ "$RUN_FAILURES" -gt 0 ]; then
		echo "[matrix] 有 $RUN_FAILURES 个档位启动失败（退出码 2，证据已落盘）" >&2
		exit 2
	fi
	log "全部档位启动就绪"
	exit 0
fi

# ---- 汇总（markdown + json）----
{
	echo "# eBPF 内核矩阵证据汇总"
	echo
	echo "生成时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')；传感器: $(basename "$SENSOR_BIN")；就绪窗口: ${PROBE_WINDOW}s"
	echo
		echo "| 档位 | 内核 | supported | attach | 降级 | FAIL | NOTE | 正确性 ok | 正确性 FAIL | perf rss_peak / cpu_steady | 判定 |"
		echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
		for t in $(tier_ids); do
		art="$EVID/$t/ebpf-matrix"
		if [ -f "$art/summary.json" ]; then
			jq -r '"| " + .label + " | " + .kernel + " | " + (.supported|tostring) + " | " + (.attached|tostring) + " | " + (.degraded|tostring) + " | " + (.failed|tostring) + " | " + (.noted|tostring) + " | " + ((.correctness_ok // 0)|tostring) + " | " + ((.correctness_fail // 0)|tostring) + " | " + (if .perf then (((.perf.rss_peak_kb / 102.4 | round) / 10 | tostring) + "MiB / " + (.perf.cpu_steady_pct | tostring) + "% (" + .perf.gate + ")") else "—" end) + " | " + .verdict + " |"' "$art/summary.json"
		fi
	done
		echo
		for t in $(tier_ids); do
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
			# perf 压测曲线（PERF=1 时产出；issue #52 报告数据源）
			if [ -f "$art/perf-sensor.csv" ]; then
				echo "### perf 压测曲线（perf-sensor.csv 原样；phase: pre=环境基线 / ondemand=profile 活跃 / recovery=卸载后 / steady=常驻稳态 / load=轻负载 / ttlunload=TTL 卸载后）"
				echo
				echo '```csv'
				cat "$art/perf-sensor.csv"
				echo '```'
				echo
				if [ -f "$art/summary.json" ] && jq -e '.perf' "$art/summary.json" >/dev/null 2>&1; then
					echo "### perf 指标与门槛（#52：rss_peak≤50MiB、cpu_steady≤1%；新档硬判 / 旧档 info 对照）"
					echo
					echo '```json'
					jq '.perf' "$art/summary.json"
					echo '```'
					echo
				fi
			fi
		fi
	done
} > "$EVID/matrix-report.md"

{
	# 档位源指纹（#12 判据2：CI 报告与源文件可对账——sha256 变了即档位定义改过）
	TIER_SRC_SHA="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TIERS_FILE")"
	printf '{"schema":"ebpf-kernel-matrix/v1","generated":"%s","failures":%s,"tiers_source":{"path":"%s","sha256":"%s"},"tiers":[' \
		"$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$RUN_FAILURES" "${TIERS_FILE#"$ROOT"/}" "$TIER_SRC_SHA"
	first=1
	for t in $(tier_ids); do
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
