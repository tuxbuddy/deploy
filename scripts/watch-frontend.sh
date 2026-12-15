#!/usr/bin/env bash
# 前端发布守护：定时对拍线上产物与"上次发布留下的期望版本"，发现被覆盖就自动回滚。
#
# 为什么需要它：这个工作区可能同时被别的进程构建并导入同名 tag（:k3s43），
# rollout restart 之后线上就跑成了别人的构建。人工发现太晚，所以这里按分钟对拍：
#   期望值 = .deploy-state/frontend-release.json（发布脚本写入）
#   实际值 = 线上 index.html 引用的入口 hash + 标记 chunk 是否还有我们的代码
# 漂移时用发布时保存的镜像 tar 重新 load → 三节点导入 → 重启，然后再次对拍。
#
# 用法：
#   watch-frontend.sh --once       # 跑一次（launchd/cron 用这个）
#   watch-frontend.sh --dry-run    # 只报告不动作
#   watch-frontend.sh --force      # 忽略冷却时间
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$ROOT/.deploy-state"
STATE_FILE="$STATE_DIR/frontend-release.json"
BACKUP_TAR="$STATE_DIR/frontend-image.tgz"
LOG="$STATE_DIR/guard.log"
COOLDOWN_FILE="$STATE_DIR/guard.last-rollback"
FAIL_FILE="$STATE_DIR/guard.failures"
IMAGE="docker.io/tuxbuddy/manage-frontend:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
CONTEXT="${CONTEXT:-k3s43}"
HOST="${HOST:-http://10.60.226.43:30896}"
COOLDOWN_SEC="${COOLDOWN_SEC:-300}"

DRY_RUN=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --once) : ;;  # 兼容 launchd/cron 调用：本脚本本身即单次执行
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --help|-h) sed -n "2,12p" "$0"; exit 0 ;;
  esac
done

mkdir -p "$STATE_DIR"
log() { printf "%s %s\n" "$(date "+%Y-%m-%d %H:%M:%S")" "$*" >>"$LOG"; [ -t 1 ] && printf "%s\n" "$*"; }
# 发布进行中跳过：release-*.sh 持有 frontend.lock。发布期间 Pod 滚动会短暂不可达/旧镜像，
# 此刻判 DRIFT 并回滚会打断发布（2026-12-15 实测 ai-guard 在 release 期间误回滚）。
if [ -d "$STATE_DIR/frontend.lock" ]; then
  log "release in progress (frontend.lock), skip"
  exit 0
fi

if [ ! -f "$STATE_FILE" ]; then
  log "no state file ($STATE_FILE); run scripts/release-frontend.sh first"
  exit 3
fi

state_get() {
  node -e 'try{const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(String(j[process.argv[2]]||""))}catch(e){}' "$STATE_FILE" "$1"
}

EXPECT_INDEX="$(state_get index)"
EXPECT_MARK="$(state_get mark_chunk)"
EXPECT_MARK_TEXT="${EXPECT_MARK_TEXT:-chat-sender-chip}"
EXPECT_COMMIT="$(state_get commit)"
# 线上 Deployment 实际引用的 tag：并发发布可能用 :k3s43-rNN 等递增 tag，
# 而守卫只回滚 :k3s43 —— 回滚导入了镜像却不会被 Deployment 引用，
# 于是线上仍是别人的版本，守卫永远判定漂移、每 5 分钟重启一次且不收敛。
# 所以回滚时必须把「线上正在用的那个 tag」也一起导进去。
DEPLOYED_TAG="$(state_get deployed_tag)"

if [ -z "$EXPECT_INDEX" ] || [ -z "$EXPECT_MARK" ]; then
  log "state file incomplete (index=$EXPECT_INDEX mark=$EXPECT_MARK)"
  exit 3
fi

# verify: 0 = 线上与期望一致；1 = 漂移；2 = 线上不可达（无法判定）
verify() {
  local index
  index="$(curl -fsS --max-time 10 "$HOST/?t=$(date +%s)" 2>/dev/null | grep -o "assets/index-[A-Za-z0-9._-]*\.js" | head -1)"
  if [ -z "$index" ]; then
    return 2
  fi
  LIVE_INDEX="$index"
  if [ "$index" != "$EXPECT_INDEX" ]; then
    return 1
  fi
  if ! grep -q "$EXPECT_MARK_TEXT" < <(curl -fsS --max-time 10 "$HOST/assets/$EXPECT_MARK" 2>/dev/null); then
    return 1
  fi
  return 0
}

notify() {
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"TuxBuddy 前端守护\"" >/dev/null 2>&1 || true
  fi
}

verify
RC=$?

if [ "$RC" -eq 0 ]; then
  log "ok   live=$EXPECT_INDEX commit=$EXPECT_COMMIT"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  exit 0
fi

if [ "$RC" -eq 2 ]; then
  log "unreachable host=$HOST (no action)"
  exit 3
fi

log "DRIFT live=${LIVE_INDEX:-?} expected=$EXPECT_INDEX commit=$EXPECT_COMMIT"

if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would reload backup image and restart deploy/manage-frontend"
  exit 1
fi

# 冷却：一次回滚可能触发 1 次重启，频繁抖动没有意义。
LAST="$(cat "$COOLDOWN_FILE" 2>/dev/null || echo 0)"
NOW="$(date +%s)"
case "$LAST" in ""|*[!0-9]*) LAST=0 ;; esac
if [ "$FORCE" -eq 0 ] && [ $((NOW - LAST)) -lt "$COOLDOWN_SEC" ]; then
  log "cooldown: $((COOLDOWN_SEC - (NOW - LAST)))s left, skip rollback"
  exit 1
fi
echo "$NOW" >"$COOLDOWN_FILE"

# 回滚互斥：launchd 与手工可能同时命中漂移，重复重启只会互相打断。
ROLLBACK_LOCK="$STATE_DIR/guard.rollback.lock"
if ! mkdir "$ROLLBACK_LOCK" 2>/dev/null; then
  log "another rollback in progress, skip"
  exit 1
fi
trap 'rmdir "$ROLLBACK_LOCK" 2>/dev/null || true' EXIT

log "ROLLBACK start (image backup: $([ -f "$BACKUP_TAR" ] && echo yes || echo missing))"
if [ -f "$BACKUP_TAR" ]; then
  if ! docker load -i "$BACKUP_TAR" >>"$LOG" 2>&1; then
    log "ROLLBACK failed: docker load"
    exit 2
  fi
else
  log "warn: no image backup, will reuse whatever the local tag points to"
fi

cd "$ROOT" || exit 2
IMPORT_TAGS="$IMAGE"
[ -n "$DEPLOYED_TAG" ] && [ "$DEPLOYED_TAG" != "$IMAGE" ] && IMPORT_TAGS="$IMPORT_TAGS $DEPLOYED_TAG"
if ! IMAGES="$IMPORT_TAGS" bash import-images.sh >>"$LOG" 2>&1; then
  log "ROLLBACK failed: import-images"
  exit 2
fi

kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout restart deploy/manage-frontend >>"$LOG" 2>&1
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout status deploy/manage-frontend --timeout=300s >>"$LOG" 2>&1

sleep 3
verify
RC=$?
if [ "$RC" -eq 0 ]; then
  log "RECOVERED live=$EXPECT_INDEX"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  # 成功即清冷却：再被覆盖时下一次检查（≤1 分钟）立刻回滚，而不是等 5 分钟。
  rm -f "$COOLDOWN_FILE" 2>/dev/null || true
  exit 0
fi

FAILS=$(( $(cat "$FAIL_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" >"$FAIL_FILE" 2>/dev/null || true
log "ROLLBACK did not converge (attempt $FAILS, live=${LIVE_INDEX:-?})"
if [ "$FAILS" -ge 2 ]; then
  notify "前端仍被覆盖：线上 ${LIVE_INDEX:-不可达}，期望 $EXPECT_INDEX"
fi
exit 2