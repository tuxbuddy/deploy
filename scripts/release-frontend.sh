#!/usr/bin/env bash
# 前端发布：构建 → arm64 镜像 → 三节点导入 → 滚动重启 → 校验线上产物。
#
# 为什么需要它：这个工作区可能同时被别的进程构建/部署，只 rollout restart 无法
# 说明"线上到底是不是我刚构建的那份"。脚本最后会用 index.html 的资源 hash 与
# dist 对拍，并把 Pod 的 imageID 与镜像 config digest 打出来，两者不一致就退出 1。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
FRONTEND="$WORKSPACE/manage-frontend"
IMAGE="docker.io/tuxbuddy/manage-frontend:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
EXPECT_MARK="${EXPECT_MARK:-chat-sender-chip}"

# 发布锁：两个发布同时跑会互相覆盖 tag，锁住比事后对拍更省事。
STATE_DIR="$ROOT/.deploy-state"
mkdir -p "$STATE_DIR"
LOCK="$STATE_DIR/frontend.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "另一个前端发布正在进行（${LOCK}）；确认无进程后可删除该目录重试" >&2
  exit 1
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

echo "== 1/6 构建前端（${FRONTEND}）"
cd "$FRONTEND"
git rev-parse --short HEAD | sed "s/^/   HEAD: /"
if [ -n "$(git status --porcelain)" ]; then
  echo "   ! 工作区有未提交改动；发布后无法用提交号定位线上版本"
fi
npm run build >/tmp/release-frontend-build.log 2>&1 || { tail -30 /tmp/release-frontend-build.log; exit 1; }
INDEX_JS="$(grep -o "assets/index-[A-Za-z0-9._-]*\.js" dist/index.html | head -1)"
echo "   产物入口: $INDEX_JS"
MARK_CHUNK="$(grep -rl "$EXPECT_MARK" dist/assets/*.js | head -1)"
[ -n "$MARK_CHUNK" ] || { echo "   产物缺少标记 ${EXPECT_MARK}，拒绝发布"; exit 1; }
MARK_CHUNK_NAME="$(basename "$MARK_CHUNK")"
echo "   标记所在 chunk: $MARK_CHUNK_NAME"

echo "== 2/6 同步到部署上下文"
rm -rf "$ROOT/frontend-context/dist"
cp -R dist "$ROOT/frontend-context/dist"

echo "== 3/6 构建 arm64 镜像"
cd "$ROOT"
docker build --platform linux/arm64 -f Dockerfile.frontend -t "$IMAGE" frontend-context >/tmp/release-frontend-image.log 2>&1 || {
  tail -30 /tmp/release-frontend-image.log
  exit 1
}
CONFIG_DIGEST="$(docker inspect --format "{{.Id}}" "$IMAGE")"
echo "   镜像 config: $CONFIG_DIGEST"

echo "== 4/6 导入三个节点"
IMAGES="$IMAGE" bash import-images.sh >/tmp/release-frontend-import.log 2>&1 || {
  tail -20 /tmp/release-frontend-import.log
  exit 1
}

echo "== 5/6 应用清单并重启（${NAMESPACE}）"
# nginx.conf 走 ConfigMap（subPath 挂载，不热更新）：只重启 Pod 不够，必须先 apply。
# 只更新前端资源，不要 apply 整份 k8s/base——那会把线上 manage-service 的
# OIDC/CA/hostAliases 等环境特化配置覆盖回仓库基线（43 实弹）。
kubectl --context k3s43 -n "$NAMESPACE" create configmap manage-nginx \
  --from-file=nginx.conf="$ROOT/k8s/base/manage-console.nginx.conf" \
  --dry-run=client -o yaml | kubectl --context k3s43 -n "$NAMESPACE" apply -f - >/dev/null
kubectl --context k3s43 -n "$NAMESPACE" apply -f "$ROOT/k8s/base/manage-frontend.yaml" >/dev/null
kubectl --context k3s43 -n "$NAMESPACE" rollout restart deploy/manage-frontend
kubectl --context k3s43 -n "$NAMESPACE" rollout status deploy/manage-frontend --timeout=300s

echo "== 6/6 校验线上产物"
POD_IMAGE="$(kubectl --context k3s43 -n "$NAMESPACE" get pod -l app.kubernetes.io/name=manage-frontend \
  -o jsonpath="{.items[0].status.containerStatuses[0].imageID}")"
echo "   Pod imageID: $POD_IMAGE"
# 线上 Deployment 实际引用的 tag：可能被并发发布改成了别的 tag（如 :k3s43-rNN）。
# 守卫回滚时必须连这个 tag 一起备份/导入，否则回滚导入的镜像不会被 Deployment 引用，
# 守卫会永远判定漂移、每 5 分钟重启一次且不收敛。
DEPLOYED_TAG="$(kubectl --context k3s43 -n "$NAMESPACE" get deploy manage-frontend \
  -o jsonpath="{.spec.template.spec.containers[0].image}")"
echo "   Deployment 引用: $DEPLOYED_TAG"
case "$POD_IMAGE" in
  *"${CONFIG_DIGEST#sha256:}"*) echo "   ✓ Pod 运行的就是本次构建的镜像" ;;
  *) echo "   ! Pod imageID 与本地 config digest 不同（buildx 多平台索引常见），以线上资源 hash 为准" ;;
esac

HOST="${HOST:-http://10.60.226.43:30896}"
# Pod 刚起来时 NodePort 会短暂拒连，直接判定会把正常发布误报成失败。
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS --max-time 5 "$HOST/" >/dev/null 2>&1; then break; fi
  sleep 3
done
LIVE="$(curl -fsS "$HOST/?t=$(date +%s)" | grep -o "assets/index-[A-Za-z0-9._-]*\.js" | head -1)"
echo "   线上入口: $LIVE"
if [ "$LIVE" != "$INDEX_JS" ]; then
  echo "   ✗ 线上入口与本地产物不一致（CDN/反向代理缓存或多副本未更新）"
  exit 1
fi
# 标记在 AI 页 chunk 里，不在入口 JS：直接请求该 chunk 才能证明"我们这版代码在线上"。
if ! grep -q "$EXPECT_MARK" < <(curl -fsS "$HOST/assets/$MARK_CHUNK_NAME"); then
  echo "   ✗ 线上 chunk $MARK_CHUNK_NAME 缺少标记 $EXPECT_MARK"
  exit 1
fi
echo "   ✓ 线上已是本次构建的产物"

echo "== 7/7 记录发布基线（守护对拍用）"
COMMIT="$(cd "$FRONTEND" && git rev-parse --short HEAD)"
# 备份镜像：守护回滚时先 docker load 这份，再导入节点，避免本地 tag 已被别人覆盖。
# 同时带上线上 Deployment 真正引用的 tag，保证回滚导入后能被 Deployment 引用到。
if [ -n "$DEPLOYED_TAG" ] && [ "$DEPLOYED_TAG" != "$IMAGE" ]; then
  docker tag "$IMAGE" "$DEPLOYED_TAG"
fi
docker save "$IMAGE" ${DEPLOYED_TAG:+"$DEPLOYED_TAG"} | gzip -1 >"$STATE_DIR/frontend-image.tgz"
cat >"$STATE_DIR/frontend-release.json" <<JSON
{
  "commit": "$COMMIT",
  "index": "$INDEX_JS",
  "mark_chunk": "$MARK_CHUNK_NAME",
  "mark_text": "$EXPECT_MARK",
  "image": "$IMAGE",
  "image_config": "$CONFIG_DIGEST",
  "deployed_tag": "$DEPLOYED_TAG",
  "published_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "host": "$HOST"
}
JSON
echo "   基线: $STATE_DIR/frontend-release.json（入口 ${INDEX_JS}）"
echo "   镜像备份: $STATE_DIR/frontend-image.tgz（$(du -h "$STATE_DIR/frontend-image.tgz" | cut -f1)）"
echo "发布完成：$LIVE"