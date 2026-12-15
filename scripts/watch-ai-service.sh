#!/usr/bin/env bash
# ai-service 发布守护：定时用 /health 里的构建指纹（build.commit）与基线对拍，
# 发现线上跑的不是我们发布的版本就用备份镜像重新导入并重启。
#
# 与前端守护的差别：前端看 index.html 的资源 hash，后端只能看构建指纹，
# 所以 ai-service 的发布必须用 release-ai-service.sh（它注入 main.commit）。
#
# 用法：watch-ai-service.sh [--once|--dry-run|--force]
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$ROOT/.deploy-state"
STATE_FILE="$STATE_DIR/ai-release.json"
BACKUP_TAR="$STATE_DIR/ai-service-image.tgz"
LOG="$STATE_DIR/guard.log"
COOLDOWN_FILE="$STATE_DIR/ai-guard.last-rollback"
FAIL_FILE="$STATE_DIR/ai-guard.failures"
TOKEN_FILE="$STATE_DIR/ai.token"
IMAGE="docker.io/tuxbuddy/ai-service:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
CONTEXT="${CONTEXT:-k3s43}"
HOST="${HOST:-http://10.60.226.43:30896}"
COOLDOWN_SEC="${COOLDOWN_SEC:-300}"

DRY_RUN=0; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --help|-h) sed -n "2,10p" "$0"; exit 0 ;;
  esac
done

mkdir -p "$STATE_DIR"
log() { printf "%s [ai] %s\n" "$(date "+%Y-%m-%d %H:%M:%S")" "$*" >>"$LOG"; [ -t 1 ] && printf "%s\n" "$*"; }
# 发布进行中跳过：release-*.sh 持有 ai.lock。发布期间 Pod 滚动会短暂不可达/旧镜像，
# 此刻判 DRIFT 并回滚会打断发布（2026-12-15 实测 ai-guard 在 release 期间误回滚）。
if [ -d "$STATE_DIR/ai.lock" ]; then
  log "release in progress (ai.lock), skip"
  exit 0
fi

if [ ! -f "$STATE_FILE" ]; then
  log "no state file ($STATE_FILE); run scripts/release-ai-service.sh first"
  exit 3
fi

state_get() {
  node -e 'try{const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(String(j[process.argv[2]]||""))}catch(e){}' "$STATE_FILE" "$1"
}
EXPECT_COMMIT="$(state_get commit)"
if [ -z "$EXPECT_COMMIT" ]; then
  log "state file missing commit"
  exit 3
fi

mtime() {
  if stat -f %m "$1" >/dev/null 2>&1; then stat -f %m "$1"; else stat -c %Y "$1"; fi
}

login() {
  local pass token
  pass="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret manage-secrets \
    -o jsonpath='{.data.ADMIN_INITIAL_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null)"
  if [ -z "$pass" ]; then
    log "login skipped: cannot read admin password from secret"
    return 1
  fi
  token="$(curl -fsS --max-time 10 -X POST "$HOST/api/v1/auth/login" \
    -H "Content-Type: application/json" \
    -d "{\"username\":\"admin\",\"password\":\"$pass\"}" 2>/dev/null \
    | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
  if [ -z "$token" ]; then
    log "login failed"
    return 1
  fi
  printf '%s' "$token" >"$TOKEN_FILE"
  TOKEN="$token"
}

TOKEN="$(cat "$TOKEN_FILE" 2>/dev/null || true)"
if [ -z "$TOKEN" ] || [ $(( $(date +%s) - $(mtime "$TOKEN_FILE" 2>/dev/null || echo 0) )) -gt 720 ]; then
  login || { log "unreachable: no token"; exit 3; }
fi

# verify: 0 一致 / 1 漂移 / 2 不可达 / 4 鉴权失效
verify() {
  local health commit
  health="$(curl -s --max-time 10 -H "Authorization: Bearer $TOKEN" "$HOST/api/v2/ai/health" 2>/dev/null)"
  if [ -z "$health" ]; then
    return 2
  fi
  case "$health" in
    *'"status":"ok"'*) ;;
    *'"code":1002'*|*"missing bearer token"*) return 4 ;;
    *) LIVE_COMMIT=""; return 1 ;;
  esac
  commit="$(printf '%s' "$health" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const d=j.data||j;process.stdout.write(String((d.build||{}).commit||""))}catch(e){}})')"
  LIVE_COMMIT="$commit"
  [ "$commit" = "$EXPECT_COMMIT" ] || return 1
  return 0
}

notify() {
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"TuxBuddy ai-service 守护\"" >/dev/null 2>&1 || true
  fi
}

verify; RC=$?
if [ "$RC" -eq 4 ]; then
  login || exit 3
  verify; RC=$?
fi

if [ "$RC" -eq 0 ]; then
  log "ok   commit=$EXPECT_COMMIT"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  exit 0
fi
if [ "$RC" -eq 2 ]; then
  log "unreachable host=$HOST (no action)"
  exit 3
fi

log "DRIFT live_commit=${LIVE_COMMIT:-?} expected=$EXPECT_COMMIT"
if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would reload backup image and restart deploy/ai-service"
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

ROLLBACK_LOCK="$STATE_DIR/ai-guard.rollback.lock"
if ! mkdir "$ROLLBACK_LOCK" 2>/dev/null; then
  log "another rollback in progress, skip"
  exit 1
fi
trap 'rmdir "$ROLLBACK_LOCK" 2>/dev/null || true' EXIT

log "ROLLBACK start (image backup: $([ -f "$BACKUP_TAR" ] && echo yes || echo missing))"
if [ -f "$BACKUP_TAR" ]; then
  if ! docker load -i "$BACKUP_TAR" >>"$LOG" 2>&1; then
    log "ROLLBACK failed: docker load"; exit 2
  fi
fi

cd "$ROOT" || exit 2
if ! IMAGES="$IMAGE" bash import-images.sh >>"$LOG" 2>&1; then
  log "ROLLBACK failed: import-images"; exit 2
fi

kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout restart deploy/ai-service >>"$LOG" 2>&1
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout status deploy/ai-service --timeout=300s >>"$LOG" 2>&1

sleep 3
login >/dev/null 2>&1 || true
verify; RC=$?
if [ "$RC" -eq 0 ]; then
  log "RECOVERED commit=$EXPECT_COMMIT"
  echo 0 >"$FAIL_FILE" 2>/dev/null || true
  rm -f "$COOLDOWN_FILE" 2>/dev/null || true
  exit 0
fi

FAILS=$(( $(cat "$FAIL_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" >"$FAIL_FILE" 2>/dev/null || true
log "ROLLBACK did not converge (attempt $FAILS, live=${LIVE_COMMIT:-?})"
if [ "$FAILS" -ge 2 ]; then
  notify "ai-service 仍被覆盖：线上 ${LIVE_COMMIT:-不可达}，期望 $EXPECT_COMMIT"
fi
exit 2