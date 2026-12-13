#!/usr/bin/env bash
# ebpf-kernel-matrix.sh — 多内核 eBPF 集成测试矩阵（issue manage#4，VM 级）。
#
# 为什么是 VM：容器共享宿主机内核，覆盖不了 4.19 / 5.10 / 6.x 的 eBPF 加载与
# 降级行为；本脚本用 QEMU 起 2 个云镜像档位（有 /dev/kvm 自动用 KVM 加速，
# 否则软件仿真 -accel tcg 兜底）：
#
#   old  Debian 11（内核 5.10，ringbuf 有 / BTF 视构建可能在）——「降级档」：
#        sched/blockio（经典 tracepoint，无 BTF 依赖，4.19+）必须 attach；
#        tcp / oom 退出事件等 BTF 依赖探针按 sensor 结构化决策降级，降级必须
#        可见（doctor JSON + probe.status skipped 事件留证据）。
#   new  Ubuntu 24.04（内核 6.8）——「全量档」：四个探针（sched/blockio/tcp/oom）
#        全部 attach 并产出事件。
#
# 每个 VM 内的验证（对应 issue 验收）：
#   1) ebpf_sensor -doctor        → 能力探测 JSON（bpf_syscall/btf/ringbuf/…）
#                                    与每探针 enabled/quality/transport/reason 决策；
#   2) ebpf_sensor -probe all -ttl → 探针 attach，按行输出 probe.status 与事件；
#   3) kill -9（SIGKILL，刻意不走优雅卸载路径）→ bpftool prog/map 与基线对拍，
#      断言无残留（残留 id 非空即失败，退出码非零）。
#
# 证据（artifact）：$OUT/evidence/<tier>/ebpf-matrix/ 下 doctor.json / probe.out /
# bpftool-{prog,map}-{baseline,during,after}.txt / kernel.txt / assertions.txt，
# 串口启动日志 console.log，汇总 $OUT/evidence/matrix-report.md 与 matrix-result.json。
#
# 诚实声明：脚本与 workflow（nightly/manual，不在 PR 路径）已做结构化验证
# （bash -n / shellcheck / --dry-run），首次真实运行需在 CI 完成——开发机无
# QEMU 云镜像启动条件；UNRUN 状态以 CI 首跑结果为准。
#
# 用法：
#   scripts/ci/ebpf-kernel-matrix.sh --dry-run                       # 打印执行计划（不下载不启动）
#   scripts/ci/ebpf-kernel-matrix.sh                                 # 全部档位（默认）
#   scripts/ci/ebpf-kernel-matrix.sh --tier new                      # 只跑一个档位（old|new|both）
#   scripts/ci/ebpf-kernel-matrix.sh --bundle dist/offline-bundle-x  # 传感器取自离线包
#   scripts/ci/ebpf-kernel-matrix.sh --sensor PATH                   # 直接指定 ebpf_sensor 二进制
#   scripts/ci/ebpf-kernel-matrix.sh --out DIR --ssh-timeout 1500
#
# 退出码：0 = 全部档位通过；1 = 用法/依赖/传感器缺失；2 = 存在档位验证失败
#         （证据已落盘，assertions.txt / matrix-result.json 标明哪项）。
set -euo pipefail

TIER=both
OUT_DIR=""
BUNDLE_DIR=""
SENSOR_BIN=""
DRY_RUN=0
KEEP_VM=0
SSH_TIMEOUT=1500     # tcg 软件仿真下云镜像首次启动 + cloud-init 可慢至十几分钟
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
                    [--bundle DIR | --sensor PATH] [--dry-run] [--keep-vm]
                    [--ssh-timeout SEC] [--port-base N]
  --tier        old（Debian 11 / 5.10 降级档）| new（Ubuntu 24.04 / 6.8 全量档）| both（默认）
  --bundle DIR  离线安装包目录（agent/plugins/ebpf_sensor/ebpf_sensor 为传感器来源）
  --sensor PATH 直接指定 ebpf_sensor 二进制（优先于 --bundle）
  --dry-run     只打印执行计划（镜像 URL / QEMU 命令 / VM 内步骤），不下载不启动
  --keep-vm     验证后不关 VM（调试用；脚本收尾的 trap 仍会杀掉 QEMU 进程）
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
		--tier)        [ $# -ge 2 ] || die "缺参数值：--tier"; TIER="$2"; shift 2 ;;
		--out)         [ $# -ge 2 ] || die "缺参数值：--out"; OUT_DIR="$2"; shift 2 ;;
		--bundle)      [ $# -ge 2 ] || die "缺参数值：--bundle"; BUNDLE_DIR="$2"; shift 2 ;;
		--sensor)      [ $# -ge 2 ] || die "缺参数值：--sensor"; SENSOR_BIN="$2"; shift 2 ;;
		--ssh-timeout) [ $# -ge 2 ] || die "缺参数值：--ssh-timeout"; SSH_TIMEOUT="$2"; shift 2 ;;
		--port-base)   [ $# -ge 2 ] || die "缺参数值：--port-base"; PORT_BASE="$2"; shift 2 ;;
		--dry-run)     DRY_RUN=1; shift ;;
		--keep-vm)     KEEP_VM=1; shift ;;
		-h|--help)     usage; exit 1 ;;
		*)             usage; die "未知参数：$1" ;;
	esac
done

case "$TIER" in
	old|new|both) ;;
	*) die "--tier 只支持 old|new|both" ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT/dist/ebpf-kernel-matrix}"
EVID="$OUT_DIR/evidence"
mkdir -p "$EVID"

# ---- 传感器来源解析（--sensor > --bundle > 兄弟仓 build.sh 产物）----
# 注意：set -e 下禁用 `[ -f x ] && { ... }` 形态（条件为假会让整段退出），
# 一律用 if。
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

# ---- dry-run：只打印计划（不检查依赖、不下载、不启动）----
if [ "$DRY_RUN" = 1 ]; then
	echo "== eBPF 内核矩阵执行计划（dry-run，不下载不启动）=="
	echo "输出目录: $OUT_DIR"
	echo "QEMU 加速: $(qemu_accel_args)"
	echo "VM 规格: ${VM_CPUS} vCPU / ${VM_MEM_MB}MB / ssh 经 hostfwd 127.0.0.1:${PORT_BASE}(+1)"
	echo "ssh 等待上限: ${SSH_TIMEOUT}s；探针 TTL 45s / 聚合窗口 10s；SIGKILL 后 bpftool prog/map 对拍"
	if ! SENSOR_BIN="$(resolve_sensor 2>/dev/null)"; then
		SENSOR_BIN="<待运行时解析：--sensor / --bundle / 兄弟仓 plugins/ebpf-sensor/build.sh 产物>"
	fi
	echo "传感器: $SENSOR_BIN"
	i=0
	for t in old new; do
		if [ "$TIER" = both ] || [ "$TIER" = "$t" ]; then
			i=$((i + 1))
			echo "---- 档位 $i: $(tier_label "$t") ----"
			echo "  镜像: $(tier_image_url "$t")（下载到档位 images/，qemu-img resize +6G）"
			echo "  cloud-init: cloud-localds 生成 seed（临时 ed25519 key，ci 用户免密 sudo）"
			echo "  QEMU: qemu-system-x86_64 $(qemu_accel_args) -m ${VM_MEM_MB} -smp ${VM_CPUS} \\"
			echo "        -drive file=<image>,format=qcow2,if=virtio -cdrom <seed> -display none \\"
			echo "        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$((PORT_BASE + i - 1))-:22 -device virtio-net-pci,netdev=n0 \\"
			echo "        -serial file:<证据目录>/console.log"
			echo "  VM 内: 装 bpftool → 基线 prog/map 快照 → -doctor → -probe all -ttl 45s →"
			echo "         10s 后 during 快照 → SIGKILL → after 快照 → 残留 id 对拍（非空即败）"
			echo "  断言: new=四探针全部 enabled 且 started；old=sched/blockio 必须 attach，"
			echo "        BTF 依赖探针降级必须有结构化记录（doctor 决策 + probe.status）；证据回传 evidence/$t/"
		fi
	done
	echo "== 计划结束（真实执行建议在 CI nightly/manual：.github/workflows/ebpf-kernel-matrix.yaml）=="
	exit 0
fi

# ---- VM 内验证脚本（经 ssh 管道送入 `sudo bash -s -- <args>`）----
# 参数：$1=传感器路径 $2=TTL秒 $3=聚合窗口 $4=档位。
# 全程在同一 ssh 会话内完成：传感器后台进程生命周期保持在会话内，SIGKILL
# 与 bpftool 对拍同会话执行，避免 logout 的会话清理干扰。
# probe.status 行为 Go encoding/json 输出（map 键按字典序、紧凑无空格）：
#   {"phase":"started","probe":"sched",...} / {"phase":"skipped","probe":"tcp","reason":...}
# shellcheck disable=SC2016  # 单引号字符串即远端脚本本体，$1/$ART 等刻意不在本机展开
REMOTE_TEST='
set -u
SENSOR="$1"; TTL_S="$2"; INTERVAL="$3"; TIER="$4"
ART=/var/tmp/ebpf-matrix
mkdir -p "$ART"
exec 2>"$ART/remote.err"

echo "==> 安装 bpftool（bpftool 包缺失时回退 linux-tools）"
apt-get update -qq || true
apt-get install -y -qq bpftool >/dev/null 2>&1 || \
	apt-get install -y -qq linux-tools-common linux-tools-generic >/dev/null
BPFTOOL="$(command -v bpftool || ls /usr/lib/linux-tools/*/bpftool 2>/dev/null | head -1)"
if [ -z "$BPFTOOL" ]; then
	echo "bpftool 不可用" >&2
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

ENABLED=$(grep -c "\"enabled\": true" "$ART/doctor.json")
echo "==> doctor 判定可用探针数: $ENABLED"
if [ "$ENABLED" -lt 2 ]; then
	echo "可用探针不足 2（sched/blockio 为无 BTF 依赖的基线探针，任何 >=4.19 内核都应可用）" >&2
	exit 4
fi

echo "==> 启动探针（-probe all -ttl ${TTL_S}s，10s 后 SIGKILL）"
/usr/local/bin/ebpf_sensor -probe all -interval "$INTERVAL" -ttl "${TTL_S}s" \
	> "$ART/probe.out" 2> "$ART/probe.err" &
SENSOR_PID=$!
sleep 10
snapshot during
PROG_DUR_N=$(ids < "$ART/bpftool-prog-during.txt" | wc -l)
MAP_DUR_N=$(ids < "$ART/bpftool-map-during.txt" | wc -l)
STARTED=$(grep -c "\"phase\":\"started\"" "$ART/probe.out" || true)
SKIPPED=$(grep -c "\"phase\":\"skipped\"" "$ART/probe.out" || true)

echo "==> SIGKILL $SENSOR_PID（不走优雅卸载，验证内核侧自动回收）"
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
	echo "enabled=$ENABLED"
	echo "started=$STARTED"
	echo "skipped=$SKIPPED"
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
# A1: attach 期确实多出了 BPF 程序（探针真的加载了）
if [ "$PROG_DUR_N" -le "$PROG_BASE_N" ]; then
	note "FAIL A1 attach: prog during($PROG_DUR_N) <= baseline($PROG_BASE_N)"
	RC=5
else
	note "ok   A1 attach: prog baseline=$PROG_BASE_N during=$PROG_DUR_N"
fi
# A2: started 事件数 == doctor 可用探针数（结构化状态一致）
if [ "$STARTED" -ne "$ENABLED" ]; then
	note "FAIL A2 started($STARTED) != enabled($ENABLED)"
	RC=5
else
	note "ok   A2 started==enabled==$ENABLED (skipped=$SKIPPED)"
fi
# A3: SIGKILL 后无残留 prog（残留 id 集合为空）
if [ -n "$PROG_RES" ]; then
	note "FAIL A3 残留 prog id: $(echo "$PROG_RES" | tr "\n" " ")"
	RC=6
else
	note "ok   A3 无残留 prog（baseline=$PROG_BASE_N after=$PROG_AFT_N）"
fi
# A4: SIGKILL 后无残留 map
if [ -n "$MAP_RES" ]; then
	note "FAIL A4 残留 map id: $(echo "$MAP_RES" | tr "\n" " ")"
	RC=6
else
	note "ok   A4 无残留 map（baseline=$MAP_BASE_N after=$MAP_AFT_N）"
fi
cat "$ART/assertions.txt"
exit $RC
'

# ---- 真实执行的依赖（dry-run 不要求）----
for tool in qemu-system-x86_64 qemu-img cloud-localds ssh scp ssh-keygen curl jq; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		die "缺少依赖：${tool}（CI ubuntu runner: apt install qemu-system-x86 cloud-image-utils jq；本机调试需等价工具）"
	fi
done
SENSOR_BIN="$(resolve_sensor)"
log "传感器: $SENSOR_BIN"

# 共享的临时 ssh key（落在证据目录，跑完随证据保留）
SSH_KEY="$EVID/matrix-key"
if [ ! -f "$SSH_KEY" ]; then
	ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C ebpf-kernel-matrix -q
fi
PUBKEY="$(cat "$SSH_KEY.pub")"

SSH_OPTS=(-i "$SSH_KEY"
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o ConnectTimeout=8 -o ServerAliveInterval=15 -o LogLevel=ERROR)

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
	mkdir -p "$dir/images"
	local url img seed accel
	url="$(tier_image_url "$tier")"
	img="$dir/images/$(basename "$url")"
	seed="$dir/images/seed.img"
	CURRENT_QEMU_PID=""

	log "[$tier] $(tier_label "$tier")"

	# 1) 镜像（缓存 + 断点续传；qcow2 放大 6G 供 VM 内 apt 安装用）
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

	# 4) 等 ssh（tcg 下可能很慢；-n 防 ssh 吞脚本 stdin）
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

	# 5) 二进制入 VM + 远端验证（单会话；参数经 bash -s -- 传入）
	scp "${SSH_OPTS[@]}" -P "$port" "$SENSOR_BIN" "ci@127.0.0.1:/tmp/ebpf_sensor" >/dev/null
	log "[$tier] 运行 VM 内验证（doctor → probe → SIGKILL → bpftool 对拍）"
	local tier_rc=0
	set +e
	printf '%s\n' "$REMOTE_TEST" | vm_ssh "$port" "sudo bash -s -- /tmp/ebpf_sensor 45 10s $tier"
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

	# 8) 档位失败记账（继续下一档位，最后统一非零退出）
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

# 主机侧断言：doctor 决策 ↔ 档位预期 ↔ probe.status 事件一致，产出档位 summary.json
assert_tier() {
	local tier="$1" dir="$2"
	local art="$dir/ebpf-matrix"
	if [ ! -f "$art/doctor.json" ]; then
		echo "[$tier] 缺 doctor.json 证据" >&2
		return 1
	fi
	local ok=1 p en

	# 全档位通用：sched/blockio（经典 tracepoint，无 BTF 依赖）必须 enabled
	for p in sched blockio; do
		en="$(jq -r --arg p "$p" '[.probes[] | select(.probe==$p)][0].enabled' "$art/doctor.json")"
		if [ "$en" != "true" ]; then
			echo "[$tier] FAIL: $p 探针未启用（无 BTF 依赖，任何 >=4.19 内核都应可用）" >&2
			ok=0
		fi
	done

	# started/skipped 事件与 doctor 决策一致（降级必须结构化可见）。
	# grep -q 用 < <(...) 供数（pipefail 下管道尾 grep -q 有竞态，SC2337）。
	for p in sched blockio tcp oom; do
		en="$(jq -r --arg p "$p" '[.probes[] | select(.probe==$p)][0].enabled' "$art/doctor.json")"
		if grep -q '"phase":"skipped"' < <(grep '"probe":"'"$p"'"' "$art/probe.out" 2>/dev/null) && [ "$en" = "true" ]; then
			echo "[$tier] FAIL: doctor 判定 $p 可用但 probe.status 为 skipped" >&2
			ok=0
		fi
		# 降级档：BTF 依赖探针允许降级，但必须有 enabled/quality/reason 结构化记录
		if [ "$tier" = old ] && [ "$en" = "false" ]; then
			jq -r --arg p "$p" '[.probes[] | select(.probe==$p)][0] | "\($p) 降级: quality=\(.quality) reason=\(.reason)"' \
				"$art/doctor.json" | sed "s/^/[$tier] /"
		fi
	done

	# 全量档：四探针必须全部 enabled 且 started
	if [ "$tier" = new ]; then
		for p in sched blockio tcp oom; do
			en="$(jq -r --arg p "$p" '[.probes[] | select(.probe==$p)][0].enabled' "$art/doctor.json")"
			if [ "$en" != "true" ]; then
				echo "[$tier] FAIL: 全量档 $p 未启用（内核 6.8 应全量支持）" >&2
				ok=0
			fi
			if ! grep -q '"phase":"started"' < <(grep '"probe":"'"$p"'"' "$art/probe.out" 2>/dev/null); then
				echo "[$tier] FAIL: 全量档 $p 无 started 事件" >&2
				ok=0
			fi
		done
	fi

	# 档位 summary.json（机器可读证据）
	{
		echo "{"
		echo "  \"tier\": \"$tier\","
		echo "  \"label\": \"$(tier_label "$tier")\","
		echo "  \"kernel\": \"$(head -1 "$art/kernel.txt")\","
		echo "  \"supported\": $(jq -r .supported "$art/doctor.json"),"
		echo "  \"probes\": $(jq -c .probes "$art/doctor.json")"
		echo "}"
	} > "$art/summary.json"

	if [ "$ok" = 1 ]; then
		log "[$tier] 主机侧断言通过"
		return 0
	fi
	echo "[$tier] 主机侧断言失败" >&2
	return 1
}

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
	echo "生成时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')；传感器: $(basename "$SENSOR_BIN")"
	echo
	echo "| 档位 | 内核 | supported | 探针决策 | 远端断言 |"
	echo "| --- | --- | --- | --- | --- |"
	for t in old new; do
		art="$EVID/$t/ebpf-matrix"
		if [ -f "$art/doctor.json" ]; then
			ok_n="$(grep -c '^ok' "$art/assertions.txt" 2>/dev/null || true)"
			fail_n="$(grep -c '^FAIL' "$art/assertions.txt" 2>/dev/null || true)"
			echo "| $(tier_label "$t") | $(head -1 "$art/kernel.txt") | $(jq -r .supported "$art/doctor.json") | $(jq -r '[.probes[] | "\(.probe):\(.enabled)"] | join(" ")' "$art/doctor.json") | ${ok_n:-0} ok / ${fail_n:-0} fail |"
		fi
	done
	echo
	for t in old new; do
		art="$EVID/$t/ebpf-matrix"
		if [ -d "$art" ]; then
			echo "## $(tier_label "$t")"
			echo
			echo '```'
			cat "$art/assertions.txt" 2>/dev/null || echo "（无断言记录）"
			echo '```'
			echo
			echo "降级明细（doctor 决策）:"
			echo '```json'
			jq -c '.probes[]' "$art/doctor.json" 2>/dev/null || echo "（无）"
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
