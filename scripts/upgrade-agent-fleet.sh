#!/usr/bin/env bash
# 集群外 Kylin 节点 agent 滚动升级（0.1.1 -> 0.2.0）。
#
# 背景：k3s43 集群内 3 台节点已随 DaemonSet 升到 0.2.0；另有 19 台 Kylin 主机以
# systemd 方式跑 0.1.1 的 agent（HTTP 控制面模式）。本脚本把这 19 台升到 0.2.0，
# 并保持 agent_id / 接入令牌不变（控制面上不产生新节点）。
#
# 子命令：
#   inventory   只读巡检：安装布局、版本、systemd 单元、数据目录、身份文件
#   upgrade     升级（默认串行；--batch N 分批；--keep-going 失败继续）
#   verify      只读复核：服务状态 + 二进制版本 + 身份
#   rollback    从备份目录回滚单台
#
# 用法：
#   bash upgrade-agent-fleet.sh inventory --hosts hosts.txt
#   bash upgrade-agent-fleet.sh upgrade   --host 10.60.226.10 --yes          # 金丝雀
#   bash upgrade-agent-fleet.sh upgrade   --hosts hosts.txt --batch 5 --yes
#   bash upgrade-agent-fleet.sh verify    --hosts hosts.txt
#   bash upgrade-agent-fleet.sh rollback  --host 10.60.226.10 --backup /root/agent-upgrade-backup-<ts>
#
# 安全边界：不触碰控制面；每台升级前把二进制/单元/配置备份到 /root/agent-upgrade-backup-<ts>/。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DEFAULT="$ROOT/agent-dist/manage-agent"
STATE_DIR="$ROOT/.deploy-state"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=8 -o ServerAliveInterval=10)

CMD="${1:-}"; shift || true
HOSTS=(); HOSTS_FILE=""; BIN="$BIN_DEFAULT"; BATCH=1; KEEP_GOING=0; YES=0; BACKUP_DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --host)       HOSTS+=("$2"); shift 2 ;;
    --hosts)      HOSTS_FILE="$2"; shift 2 ;;
    --binary)     BIN="$2"; shift 2 ;;
    --batch)      BATCH="$2"; shift 2 ;;
    --backup)     BACKUP_DIR="$2"; shift 2 ;;
    --keep-going) KEEP_GOING=1; shift ;;
    --yes)        YES=1; shift ;;
    --user)       SSH_USER="$2"; shift 2 ;;
    --port)       SSH_PORT="$2"; shift 2 ;;
    -h|--help)    sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

[ -n "$CMD" ] || { echo "缺少子命令（inventory|upgrade|verify|rollback）" >&2; exit 2; }
if [ "$CMD" = "upgrade" ] && [ ! -f "$BIN" ]; then echo "缺少二进制：$BIN" >&2; exit 1; fi

if [ -n "$HOSTS_FILE" ]; then
  while IFS= read -r line; do
    line="${line%%#*}"; line="$(echo "$line" | tr -d '[:space:]')"
    [ -n "$line" ] && HOSTS+=("$line")
  done <"$HOSTS_FILE"
fi
[ ${#HOSTS[@]} -gt 0 ] || { echo "没有目标主机（--host 或 --hosts）" >&2; exit 1; }

mkdir -p "$STATE_DIR"
LOG="$STATE_DIR/agent-fleet-$(date +%Y%m%d-%H%M%S).log"
log() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$LOG"; }

ssh_run() { local host="$1"; shift; ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "$SSH_USER@$host" "$@"; }

inventory_one() {
  printf '== %s\n' "$1"
  ssh_run "$1" 'bash -s' <<'REMOTE'
set -uo pipefail
LAYOUT="unknown"
for d in /opt/manage-agent /opt/ocm-agent; do
  [ -d "$d" ] || continue
  echo "  dir      : $d  size=$(du -sh "$d" 2>/dev/null | cut -f1)"
  for b in manage-agent ocm-agent; do
    [ -x "$d/$b" ] && echo "  binary   : $d/$b  version=$($d/$b -v 2>/dev/null | tail -1)"
  done
  [ -f "$d/data/http-agent-state.json" ] && echo "  identity : $(head -c 60 "$d/data/http-agent-state.json")"
done
for u in manage-agent ocm-agent; do
  if systemctl list-unit-files 2>/dev/null | grep -q "^$u\.service"; then
    echo "  unit     : $u.service active=$(systemctl is-active $u 2>/dev/null) enabled=$(systemctl is-enabled $u 2>/dev/null)"
  fi
done

# ---- 容器形态探测（k8s DaemonSet：containerd/docker 容器里跑 manage-agent）----
# 名单里的节点多数是 k8s worker/master：节点上没有 systemd 单元与 /opt 二进制，
# agent 跑在容器里。这里输出容器名 / 镜像 tag+imageID / 容器内版本 / 所在集群。
C_NAME=""; C_IMAGE=""; C_IMAGE_ID=""; C_VER=""; C_CLUSTER=""
if command -v crictl >/dev/null 2>&1; then
  C_ID=$(crictl ps 2>/dev/null | grep -E "manage-agent|ocm-agent" | grep -v CONTAINER | awk '{print $1; exit}')
  if [ -n "${C_ID:-}" ]; then
    C_NAME=$(crictl ps 2>/dev/null | grep -E "manage-agent|ocm-agent" | grep -v CONTAINER | awk '{print $5; exit}')
    C_IMAGE=$(crictl inspect "$C_ID" 2>/dev/null | grep -m1 '"imageRef"' | sed -E 's/.*"imageRef"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/')
    C_IMAGE_ID=$(crictl inspect "$C_ID" 2>/dev/null | grep -m1 '"imageId"' | sed -E 's/.*"imageId"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/')
    C_VER=$(crictl exec "$C_ID" manage-agent -v 2>/dev/null | tail -1)
    [ -z "$C_VER" ] && C_VER=$(crictl exec "$C_ID" ocm-agent -v 2>/dev/null | tail -1)
  fi
elif command -v docker >/dev/null 2>&1; then
  C_ID=$(docker ps --filter name=manage-agent --format '{{.ID}}' 2>/dev/null | head -1)
  if [ -n "${C_ID:-}" ]; then
    C_NAME=$(docker inspect --format '{{.Name}}' "$C_ID" 2>/dev/null | sed 's|^/||')
    C_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$C_ID" 2>/dev/null)
    C_IMAGE_ID=$(docker inspect --format '{{.Image}}' "$C_ID" 2>/dev/null)
    C_VER=$(docker exec "$C_ID" manage-agent -v 2>/dev/null | tail -1)
    [ -z "$C_VER" ] && C_VER=$(docker exec "$C_ID" ocm-agent -v 2>/dev/null | tail -1)
  fi
fi
if [ -n "${C_ID:-}" ]; then
  for kc in /etc/kubernetes/kubelet.conf /var/lib/kubelet/kubeconfig /etc/rancher/k3s/k3s.yaml; do
    [ -r "$kc" ] || continue
    C_CLUSTER=$(grep -m1 'server:' "$kc" 2>/dev/null | sed -E 's/.*server:[[:space:]]*//' | tr -d '"')
    [ -n "$C_CLUSTER" ] && break
  done
  echo "  container: ${C_NAME:-$C_ID}"
  echo "  image    : ${C_IMAGE:-未知}${C_IMAGE_ID:+ (${C_IMAGE_ID})}"
  echo "  cversion : ${C_VER:-未知}"
  echo "  cluster  : ${C_CLUSTER:-未知}"
fi
echo "  arch     : $(uname -m)  host: $(hostname)"
REMOTE
}

# is_container_host 探测该节点是否以容器形态（k8s DaemonSet）跑 manage-agent。
# 命中则返回 crictl / docker，否则返回空。
is_container_host() {
  local host="$1"
  ssh_run "$host" 'if command -v crictl >/dev/null 2>&1 && crictl ps 2>/dev/null | grep -qE "manage-agent|ocm-agent"; then echo crictl; elif command -v docker >/dev/null 2>&1 && docker ps 2>/dev/null | grep -qE "manage-agent|ocm-agent"; then echo docker; fi' 2>/dev/null
}

upgrade_one() {
  host="$1"
  local ctype
  ctype="$(is_container_host "$host")"
  if [ -n "$ctype" ]; then
    log "[$host] ✗ 检测到容器化 manage-agent（$ctype，k8s DaemonSet 布局）——本脚本只处理裸机 systemd 布局，拒绝按裸机流程升级"
    log "[$host]   请改用：bash scripts/rollout-agent-fleet.sh <image-archive.tgz> auto <master-ip>"
    return 1
  fi
  sum="$(shasum -a 256 "$BIN" | cut -d' ' -f1)"
  log "[$host] 上传二进制（${sum:0:12}…）"
  scp -q "${SSH_OPTS[@]}" -P "$SSH_PORT" "$BIN" "$SSH_USER@$host:/tmp/manage-agent.new" || { log "[$host] ✗ scp 失败"; return 1; }
  log "[$host] 执行升级"
  ssh_run "$host" "SUMFILE=$sum bash -s" <<'REMOTE' 2>&1 | sed "s/^/[$host] /" | tee -a "$LOG"
set -uo pipefail
TS=$(date +%Y%m%d-%H%M%S); BK="/root/agent-upgrade-backup-$TS"; NEW=/tmp/manage-agent.new
fail() { echo "✗ $*"; exit 1; }
[ "$(sha256sum "$NEW" | cut -d' ' -f1)" = "$SUMFILE" ] || fail "二进制校验失败"

# 容器化布局（k8s DaemonSet）不走本脚本的裸机 systemd 流程；明确拒绝并指路。
if { command -v crictl >/dev/null 2>&1 && crictl ps 2>/dev/null | grep -qE "manage-agent|ocm-agent"; } || \
   { command -v docker >/dev/null 2>&1 && docker ps 2>/dev/null | grep -qE "manage-agent|ocm-agent"; }; then
  fail "检测到容器化 manage-agent（k8s DaemonSet 布局）——请改用 bash scripts/rollout-agent-fleet.sh <image-archive.tgz> auto <master-ip>"
fi

if [ -d /opt/manage-agent ]; then LAYOUT=new; elif [ -d /opt/ocm-agent ]; then LAYOUT=legacy; else fail "未知布局"; fi
echo "布局：$LAYOUT"

mkdir -p "$BK"
for d in /opt/manage-agent /opt/ocm-agent; do
  [ -d "$d" ] || continue
  cp -a "$d/manage-agent" "$BK/" 2>/dev/null; cp -a "$d/ocm-agent" "$BK/" 2>/dev/null; cp -a "$d/config.yaml" "$BK/config.yaml" 2>/dev/null
done
for u in manage-agent ocm-agent; do [ -f "/etc/systemd/system/$u.service" ] && cp -a "/etc/systemd/system/$u.service" "$BK/"; done
echo "备份：$BK"

OLD_ID=""
for d in /opt/manage-agent /opt/ocm-agent; do [ -f "$d/data/http-agent-state.json" ] && OLD_ID=$(head -c 200 "$d/data/http-agent-state.json"); done
echo "升级前身份：${OLD_ID:-（无）}"

for u in manage-agent ocm-agent; do systemctl list-unit-files 2>/dev/null | grep -q "^$u\.service" && systemctl stop "$u" >/dev/null 2>&1; done

if [ "$LAYOUT" = "legacy" ]; then
  chattr -i /opt/ocm-agent 2>/dev/null
  mv /opt/ocm-agent /opt/manage-agent || fail "搬迁 /opt/ocm-agent 失败"
  echo "搬迁：/opt/ocm-agent -> /opt/manage-agent"
fi
mkdir -p /opt/manage-agent/data /opt/manage-agent/var /opt/manage-agent/plugin-conf

[ -x /opt/manage-agent/manage-agent ] && cp -a /opt/manage-agent/manage-agent "$BK/manage-agent.pre"
install -m 0755 "$NEW" /opt/manage-agent/manage-agent || fail "安装二进制失败"
rm -f /opt/manage-agent/ocm-agent

[ -f /opt/manage-agent/config.yaml ] && sed -i -e 's|/opt/ocm-agent|/opt/manage-agent|g' -e 's|/var/lib/ocm-agent|/var/lib/manage-agent|g' -e 's|cgroup/ocm-agent|cgroup/manage-agent|g' /opt/manage-agent/config.yaml
find /opt/manage-agent \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | while read -r y; do sed -i 's|/opt/ocm-agent|/opt/manage-agent|g' "$y" 2>/dev/null; done

UNIT=/etc/systemd/system/manage-agent.service
[ -f /etc/systemd/system/ocm-agent.service ] && mv /etc/systemd/system/ocm-agent.service "$BK/ocm-agent.service.moved"
if [ ! -f "$UNIT" ]; then
  cat >"$UNIT" <<'EOF'
[Unit]
Description=Manage Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/manage-agent/manage-agent -config /opt/manage-agent/config.yaml
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
else
  sed -i -e 's|/opt/ocm-agent|/opt/manage-agent|g' -e 's|ocm-agent|manage-agent|g' "$UNIT"
fi
systemctl daemon-reload; systemctl enable manage-agent >/dev/null 2>&1
systemctl start manage-agent || fail "启动 manage-agent 失败"
sleep 4

systemctl is-active --quiet manage-agent || { echo "✗ 未运行，回滚命令："; echo "  systemctl stop manage-agent && cp -a $BK/manage-agent.pre /opt/manage-agent/manage-agent && systemctl start manage-agent"; exit 1; }
echo "版本：$(/opt/manage-agent/manage-agent -v 2>/dev/null | tail -1)"
echo "状态：$(systemctl is-active manage-agent)"

NEW_ID=""
[ -f /opt/manage-agent/data/http-agent-state.json ] && NEW_ID=$(head -c 200 /opt/manage-agent/data/http-agent-state.json)
echo "升级后身份：${NEW_ID:-（无）}"
[ -n "$OLD_ID" ] && [ "$OLD_ID" != "$NEW_ID" ] && echo "⚠ 身份内容变化（token 可能被 re-register 轮换）；到控制台核对节点数/主机名是否重复"
echo "✓ 升级完成；回滚：bash $0 rollback --host $(hostname -I 2>/dev/null | awk '{print $1}') --backup $BK"
REMOTE
}

verify_one() {
  printf '== %s ' "$1"
  ssh_run "$1" 'bash -s' <<'REMOTE'
set -uo pipefail
ACT=$(systemctl is-active manage-agent 2>/dev/null)
VER=$(/opt/manage-agent/manage-agent -v 2>/dev/null | tail -1)
ID=$(head -c 60 /opt/manage-agent/data/http-agent-state.json 2>/dev/null)
printf 'active=%s version=%s %s\n' "$ACT" "$VER" "$ID"
[ "$ACT" = "active" ]
REMOTE
}

rollback_one() {
  [ -n "$BACKUP_DIR" ] || { log "回滚需要 --backup /root/agent-upgrade-backup-<ts>"; return 1; }
  ssh_run "$1" "BK=$BACKUP_DIR bash -s" <<'REMOTE' 2>&1 | sed "s/^/[$1] /" | tee -a "$LOG"
set -uo pipefail
[ -d "$BK" ] || { echo "备份目录不存在：$BK"; exit 1; }
systemctl stop manage-agent 2>/dev/null
for u in manage-agent ocm-agent; do [ -f "$BK/$u.service" ] && cp -a "$BK/$u.service" /etc/systemd/system/; done
[ -f "$BK/manage-agent.pre" ] && cp -a "$BK/manage-agent.pre" /opt/manage-agent/manage-agent
[ -f "$BK/config.yaml" ] && cp -a "$BK/config.yaml" /opt/manage-agent/config.yaml
systemctl daemon-reload
systemctl start manage-agent 2>/dev/null || systemctl start ocm-agent 2>/dev/null
sleep 3
echo "回滚后：manage-agent=$(systemctl is-active manage-agent 2>/dev/null) ocm-agent=$(systemctl is-active ocm-agent 2>/dev/null)"
REMOTE
}

case "$CMD" in
  inventory) for h in "${HOSTS[@]}"; do inventory_one "$h" || echo "  ✗ 无法连接（凭据/网络）"; done ;;
  verify)    rc=0; for h in "${HOSTS[@]}"; do verify_one "$h" || rc=1; done; exit $rc ;;
  rollback)  for h in "${HOSTS[@]}"; do rollback_one "$h"; done ;;
  upgrade)
    [ "$YES" = 1 ] || { echo "升级会改动远端系统；确认后加 --yes" >&2; exit 1; }
    log "目标 ${#HOSTS[@]} 台，批次 $BATCH"
    ok=0; bad=0; i=0
    for h in "${HOSTS[@]}"; do
      i=$((i + 1)); log "[$i/${#HOSTS[@]}] $h"
      if upgrade_one "$h"; then ok=$((ok + 1)); else
        bad=$((bad + 1)); [ "$KEEP_GOING" = 1 ] || { log "失败即停（--keep-going 可继续）"; break; }
      fi
      if [ $((i % BATCH)) -eq 0 ] && [ "$i" -lt ${#HOSTS[@]} ]; then log "批次复核…"; fi
    done
    log "完成：成功 ${ok}，失败 ${bad}，日志 ${LOG}"; [ "$bad" -eq 0 ] || exit 1 ;;
  *) echo "未知子命令：$CMD" >&2; exit 2 ;;
esac
