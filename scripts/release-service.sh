#!/usr/bin/env bash
# manage-service（控制面）发布：交叉编译 → arm64 镜像 → 三节点导入 → 重启 → 登录校验 → 写守护基线。
#
# 为什么基线记 Pod imageID：控制面的 /health 在根路径，被前端 nginx 的 SPA fallback 吞掉，
# 外部拿不到；而 imageID 是镜像内容摘要——别人用同名 tag 覆盖并重启后它必变，最省事的判据。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
SERVICE="$WORKSPACE/manage-service"
IMAGE="docker.io/tuxbuddy/manage-service:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
CONTEXT="${CONTEXT:-k3s43}"
STATE_DIR="$ROOT/.deploy-state"

mkdir -p "$STATE_DIR"
LOCK="$STATE_DIR/service.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "另一个 manage-service 发布正在进行（${LOCK}）" >&2
  exit 1
fi
# 清理必须挂在同一个 EXIT trap 上。早期版本给锁装一个 trap、给临时构建树又装一个，
# 后一个直接覆盖前一个：锁目录于是每轮发布都留在 .deploy-state 里，下一次发布被自己的
# 残留锁挡住（2026-12-14 实测 11:39、14:29 两轮均残留，需手工清锁才能继续）。
# BUILD_TMP 只装 mktemp 出来的临时树——ALLOW_DIRTY=1 时 BUILD_SRC 指向源码仓本身，
# 绝不能进清理清单，否则会 rm -rf 掉 manage-service 工作区。
BUILD_TMP=""
cleanup() {
  # 先切出待删目录：脚本后面 cd 进了临时构建树，清理时 cwd 仍在其中，删除会因
  # "目录正被占用"失败（本机 rm 是可恢复删除（rename 进回收站），对 cwd 所在目录 rename
  # 直接失败；实测残留 .deploy-state/build.XXXXXX 6.4M）。切走后删除才生效。
  cd "$ROOT" 2>/dev/null || cd / 2>/dev/null || true
  if [ -n "$BUILD_TMP" ]; then
    rm -rf "$BUILD_TMP" >/dev/null 2>&1 || true
  fi
  rmdir "$LOCK" 2>/dev/null || true
}
trap cleanup EXIT

commit="$(cd "$SERVICE" && git rev-parse --short HEAD)"
build_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "== 1/6 交叉编译（linux/arm64）"
cd "$SERVICE"
FULL="$(git rev-parse HEAD)"
echo "   HEAD: $commit"
# 从哪棵树构建：默认用 git archive HEAD 的干净树。
# 原因：/version 记录的是 HEAD，但工作区若带着别人的未提交改动，镜像内容与版本标签就会不一致
#（线上出现过「标签 4b7ccd6、实际是 HEAD+WIP」）。确实要发工作区状态时显式 ALLOW_DIRTY=1。
if [ "${ALLOW_DIRTY:-0}" = "1" ]; then
  BUILD_SRC="$SERVICE"
  echo "   ⚠ ALLOW_DIRTY=1：按工作区构建（镜像将包含未提交改动）"
else
  # 临时目录放在部署仓自己的 state 目录下：/tmp 上的 rm -rf 会被本机的 trash 包装拦截，
  # 导致发布成功后脚本仍以非 0 退出（实测 exit 64）。清理失败也一律忽略。
  BUILD_SRC="$(mktemp -d "$STATE_DIR/build.XXXXXX")"
  # 交给统一的 EXIT trap 清理（见上方 cleanup）；这里不要再装第二个 trap。
  BUILD_TMP="$BUILD_SRC"
  git archive HEAD | tar -x -C "$BUILD_SRC"
  if [ -n "$(git status --porcelain)" ]; then
    echo "   工作区有未提交改动 → 已忽略，按干净 HEAD 构建"
  fi
fi
cd "$BUILD_SRC"
# 版本注入的唯一来源是 manage-service/Makefile：脚本只传变量、不重复写 -ldflags，
# 这样「手工 make build」和「发布脚本」产物口径完全一致，谁都不会漏注入。
GOTOOLCHAIN=local make build-linux-arm64 \
  OUT="$ROOT/service-dist/server" \
  VERSION="$commit" \
  BUILD_COMMIT="$FULL" \
  BUILD_TIME="$build_date"
# 产物必须带 commit，否则宁可发布失败也不要发出一个 /version=dev 的镜像。
make verify-version OUT="$ROOT/service-dist/server" \
  VERSION="$commit" BUILD_COMMIT="$FULL"
echo "   完成：service-dist/server（$(du -h "$ROOT/service-dist/server" | cut -f1)）"

echo "== 2/6 构建 arm64 镜像"
cd "$ROOT"
docker build --platform linux/arm64 -f Dockerfile.service -t "$IMAGE" service-dist >/tmp/release-service-image.log 2>&1 || {
  tail -30 /tmp/release-service-image.log
  exit 1
}
CONFIG_DIGEST="$(docker inspect --format "{{.Id}}" "$IMAGE")"
echo "   镜像 config: $CONFIG_DIGEST"

echo "== 3/6 导入三个节点"
IMAGES="$IMAGE" bash import-images.sh >/tmp/release-service-import.log 2>&1 || {
  tail -20 /tmp/release-service-import.log
  exit 1
}

echo "== 4/6 重启并等待就绪（${NAMESPACE}）"
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout restart deploy/manage-service
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout status deploy/manage-service --timeout=300s

echo "== 5/6 登录校验"
HOST="${HOST:-http://10.60.226.43:30896}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret manage-secrets -o jsonpath='{.data.ADMIN_INITIAL_PASSWORD}' | base64 -d)}"
TOKEN="$(curl -fsS -X POST "$HOST/api/v1/auth/login" -H "Content-Type: application/json" \
  -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASSWORD\"}" \
  | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
[ -n "$TOKEN" ] || { echo "   ✗ 登录失败（控制面可能未就绪）"; exit 1; }
CODE="$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" "$HOST/api/v1/projects")"
echo "   /api/v1/projects -> $CODE"
[ "$CODE" = "200" ] || { echo "   ✗ 控制面接口异常"; exit 1; }

echo "== 6/6 记录发布基线（守护对拍用）"
# 只取 ready 的 Pod，且要求它们指向同一个 imageID。
# 滚动更新期间新旧 Pod 会并存，无过滤的 items[0] 可能取到正在终止的旧 Pod，
# 把旧 imageID 写进基线；此后守卫每轮都判定漂移且永不收敛
# （2026-12-11 的 6bd63298 vs 0cdbdda5 就是这么来的）。
# watch-service.sh 的 verify 对多 Pod 已经返回 2 不下结论，这里同样不猜。
POD_IMAGES="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get pod -l app.kubernetes.io/name=manage-service \
  --field-selector=status.phase=Running \
  -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.status.containerStatuses[0].imageID}{"\n"}{end}' 2>/dev/null \
  | grep . | sort -u)"
POD_IMAGE="$(printf '%s' "$POD_IMAGES" | head -1)"
POD_IMAGE_COUNT="$(printf '%s' "$POD_IMAGES" | grep -c . || true)"
if [ -z "$POD_IMAGE" ]; then
  echo "   ✗ 没有 ready 的 Pod，无法记录基线"
  exit 1
fi
if [ "$POD_IMAGE_COUNT" -gt 1 ]; then
  echo "   ✗ 仍有多个不同 imageID 的 ready Pod（滚动未收敛），拒绝写基线："
  for img in $POD_IMAGES; do printf '     %s\n' "$img"; done
  exit 1
fi
docker save "$IMAGE" | gzip -1 >"$STATE_DIR/service-image.tgz"
cat >"$STATE_DIR/service-release.json" <<JSON
{
  "commit": "$commit",
  "image": "$IMAGE",
  "image_config": "$CONFIG_DIGEST",
  "pod_image_id": "$POD_IMAGE",
  "published_at": "$build_date",
  "host": "$HOST"
}
JSON
echo "   Pod imageID: $POD_IMAGE"
echo "   基线: $STATE_DIR/service-release.json"
echo "   镜像备份: $STATE_DIR/service-image.tgz（$(du -h "$STATE_DIR/service-image.tgz" | cut -f1)）"
echo "发布完成"