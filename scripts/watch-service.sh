#!/usr/bin/env bash
# manage-service 守护：对拍 Pod imageID 与基线。
# 默认只告警（写日志 + 桌面通知 + 累计失败计数），**不自动回滚**——多会话并行部署时，
# 按镜像自动回滚会把别人合法的新部署顶掉（2026-12-10 实际发生过）。
# 需要真正回滚时显式跑 --force。
# 用法：watch-service.sh [--once|--dry-run|--force]
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$ROOT/.deploy-state"
STATE_FILE="$STATE_DIR/service-release.json"
BACKUP_TAR="$STATE_DIR/service-image.tgz"
LOG="$STATE_DIR/guard.log"
COOLDOWN_FILE="$STATE_DIR/service-guard.last-rollback"
FAIL_FILE="$STATE_DIR/service-guard.failures"
IMAGE="docker.io/tuxbuddy/manage-service:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
CONTEXT="${CONTEXT:-k3s43}"
COOLDOWN_SEC="${COOLDOWN_SEC:-300}"

DRY_RUN=0; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --help|-h) sed -n "2,4p" "$0"; exit 0 ;;
  esac
done

mkdir -p "$STATE_DIR"
log() { printf "%s [svc] %s\n" "$(date "+%Y-%m-%d %H:%M:%S")" "$*" >>"$LOG"; [ -t 1 ] && printf "%s\n" "$*"; }
# 发布进行中跳过：release-*.sh 持有 service.lock。发布期间 Pod 滚动会短暂不可达/旧镜像，
# 此刻判 DRIFT 并回滚会打断发布（2026-12-15 实测 ai-guard 在 release 期间误回滚）。
if [ -d "$STATE_DIR/service.lock" ]; then
  log "release in progress (service.lock), skip"
  exit 0
fi

if [ ! -f "$STATE_FILE" ]; then
  log "no state file; run scripts/release-service.sh first"
  exit 3
fi
state_get() {
  node -e 'try{const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(String(j[process.argv[2]]||""))}catch(e){}' "$STATE_FILE" "$1"
}
EXPECT_ID="$(state_get pod_image_id)"
EXPECT_COMMIT="$(state_get commit)"
if [ -z "$EXPECT_ID" ]; then
  log "state missing pod_image_id"
  exit 3
fi

# verify: 0 一致 / 1 漂移 / 2 不可达或正在滚动
verify() {
  local out uniq unique_count
  # 只看 Running Pod：Succeeded/Failed 残留不计入；多副本同镜像属于稳态，
  # 只有 Running Pod 之间存在多个不同 imageID 才判滚动中（旧实现见到 >1 Pod
  # 就永久 skip rolling，2 副本上线后守卫实际上不再校验镜像基线）。
  out="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pod -l app.kubernetes.io/name=manage-service \
    --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].imageID}{"\n"}{end}' 2>/dev/null | grep . || true)"
  if [ -z "$out" ]; then
    return 2
  fi
  uniq="$(printf '%s\n' "$out" | sort -u)"
  unique_count="$(printf '%s\n' "$uniq" | grep -c . || true)"
  if [ "$unique_count" -gt 1 ]; then
    LIVE_ID="rolling"
    return 2
  fi
  LIVE_ID="$uniq"
  [ "$uniq" = "$EXPECT_ID" ] || return 1
  return 0
}

notify() {
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"TuxBuddy manage-service 守护\"" >/dev/null 2>&1 || true
  fi
}

verify; RC=$?
if [ "$RC" -eq 0 ]; then
  log "ok   image=${EXPECT_ID#sha256:} commit=$EXPECT_COMMIT"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  exit 0
fi
if [ "$RC" -eq 2 ]; then
  log "skip: ${LIVE_ID:-unreachable} (no action)"
  exit 3
fi

log "DRIFT live=${LIVE_ID#sha256:} expected=${EXPECT_ID#sha256:} commit=$EXPECT_COMMIT"
if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would reload backup image and restart deploy/manage-service"
  exit 1
fi

# 只告警模式（默认）：记录漂移与失败计数，不碰线上；回滚必须显式 --force。
if [ "$FORCE" -eq 0 ]; then
  notify "manage-service 镜像漂移：live=${LIVE_ID#sha256:} expected=${EXPECT_ID#sha256:}（只告警，未回滚）"
  PREV="$(cat "$FAIL_FILE" 2>/dev/null || echo 0)"
  case "$PREV" in ""|*[!0-9]*) PREV=0 ;; esac
  echo $((PREV + 1)) >"$FAIL_FILE" 2>/dev/null || true
  log "ALERT only: drift detected, rollback skipped (run with --force to roll back)"
  exit 1
fi

LAST="$(cat "$COOLDOWN_FILE" 2>/dev/null || echo 0)"
NOW="$(date +%s)"
case "$LAST" in ""|*[!0-9]*) LAST=0 ;; esac
if [ "$FORCE" -eq 0 ] && [ $((NOW - LAST)) -lt "$COOLDOWN_SEC" ]; then
  log "cooldown: $((COOLDOWN_SEC - (NOW - LAST)))s left, skip rollback"
  exit 1
fi
echo "$NOW" >"$COOLDOWN_FILE"

ROLLBACK_LOCK="$STATE_DIR/service-guard.rollback.lock"
if ! mkdir "$ROLLBACK_LOCK" 2>/dev/null; then
  log "another rollback in progress, skip"
  exit 1
fi
trap 'rmdir "$ROLLBACK_LOCK" 2>/dev/null || true' EXIT

log "ROLLBACK start (image backup: $([ -f "$BACKUP_TAR" ] && echo yes || echo missing))"
if [ -f "$BACKUP_TAR" ]; then
  docker load -i "$BACKUP_TAR" >>"$LOG" 2>&1 || { log "ROLLBACK failed: docker load"; exit 2; }
fi

cd "$ROOT" || exit 2
IMAGES="$IMAGE" bash import-images.sh >>"$LOG" 2>&1 || { log "ROLLBACK failed: import"; exit 2; }
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout restart deploy/manage-service >>"$LOG" 2>&1
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout status deploy/manage-service --timeout=300s >>"$LOG" 2>&1
sleep 3

verify; RC=$?
if [ "$RC" -eq 0 ]; then
  log "RECOVERED image=${EXPECT_ID#sha256:}"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  rm -f "$COOLDOWN_FILE" 2>/dev/null || true
  exit 0
fi
FAILS=$(( $(cat "$FAIL_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" >"$FAIL_FILE" 2>/dev/null || true
log "ROLLBACK did not converge (attempt $FAILS, live=${LIVE_ID:-?})"
if [ "$FAILS" -ge 2 ]; then
  notify "manage-service 仍被覆盖：线上 ${LIVE_ID:-?}，期望 $EXPECT_ID"
fi
exit 2