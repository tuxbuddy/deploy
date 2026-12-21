#!/usr/bin/env bash
# ai-service 发布：交叉编译三件套（注入构建指纹）→ arm64 镜像 → 三节点导入 → 重启 → /health 校验 → 写守护基线。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
SERVICE="$WORKSPACE/ai-service"
IMAGE="docker.io/tuxbuddy/ai-service:k3s43"
NAMESPACE="${NAMESPACE:-manage}"
CONTEXT="${CONTEXT:-k3s43}"
STATE_DIR="$ROOT/.deploy-state"

# 发布锁：与前端共用一个 lock 目录名会互相阻塞，这里用独立锁。
mkdir -p "$STATE_DIR"
LOCK="$STATE_DIR/ai.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "另一个 ai-service 发布正在进行（${LOCK}）" >&2
  exit 1
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

commit="$(cd "$SERVICE" && git rev-parse --short HEAD)"
build_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# 默认版本戳从最近 git tag 推导（<tag 去 v 前缀>+<commit>），与 release.yaml 的
# semver（git_tag）对齐；旧实现硬编码 0.1.0 曾落后 tag v0.1.1。无 tag 时回退 0.1.0+commit。
# 需要覆盖时显式传 APP_VERSION（如 APP_VERSION=0.1.1+af1b0a9 或 APP_VERSION=v0.1.1）。
if [ -n "${APP_VERSION:-}" ]; then
  version="$APP_VERSION"
else
  tag="$(cd "$SERVICE" && { git describe --tags --abbrev=0 2>/dev/null || true; })"
  tag="${tag#v}"
  version="${tag:-0.1.0}+$commit"
fi

echo "== 1/6 交叉编译（linux/arm64）"
cd "$SERVICE"
echo "   HEAD: $commit  build: $version @ $build_date"
for pair in server:ai-service diaglite:diaglite diagagent:diagagent; do
  pkg="${pair%%:*}"
  out="${pair#*:}"
  LDFLAGS="-s -w -X main.version=$version -X main.commit=$commit -X main.buildDate=$build_date"
  # GOTOOLCHAIN 默认 auto：ai-service 的 go.mod 要求 go >= 1.27.5，本机 Go 落后一个补丁版时
  # GOTOOLCHAIN=local 会直接失败（go.mod requires go >= 1.27.5）。需要钉死本机工具链时
  # 显式 GOTOOLCHAIN=local 调用本脚本。
  GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" \
    go build -buildvcs=false -trimpath -ldflags "$LDFLAGS" -o "$ROOT/ai-dist/$out" "./cmd/$pkg"
done
echo "   完成：ai-service / diaglite / diagagent"

echo "== 2/6 构建 arm64 镜像"
cd "$ROOT"
docker build --platform linux/arm64 -f Dockerfile.ai-service -t "$IMAGE" ai-dist >/tmp/release-ai-image.log 2>&1 || {
  tail -30 /tmp/release-ai-image.log
  exit 1
}
CONFIG_DIGEST="$(docker inspect --format "{{.Id}}" "$IMAGE")"
echo "   镜像 config: $CONFIG_DIGEST"

echo "== 3/6 导入三个节点"
IMAGES="$IMAGE" bash import-images.sh >/tmp/release-ai-import.log 2>&1 || {
  tail -20 /tmp/release-ai-import.log
  exit 1
}

echo "== 4/6 重启并等待就绪（${NAMESPACE}）"
# 只应用 ai-service 清单：整份 k8s/base 会把线上 manage-service 的 OIDC、PostgreSQL
# 与 zeus-ca 卷等特化配置覆盖回仓库基线（与 release-frontend.sh 同一教训）。
kubectl --context "$CONTEXT" -n "$NAMESPACE" apply -f "$ROOT/k8s/base/ai-service.yaml"
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout restart deploy/ai-service
kubectl --context "$CONTEXT" -n "$NAMESPACE" rollout status deploy/ai-service --timeout=300s

echo "== 5/6 校验 /health 与构建指纹"
HOST="${HOST:-http://10.60.226.43:30896}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret manage-secrets -o jsonpath='{.data.ADMIN_INITIAL_PASSWORD}' | base64 -d)}"
TOKEN="$(curl -fsS -X POST "$HOST/api/v1/auth/login" -H "Content-Type: application/json" \
  -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASSWORD\"}" \
  | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
[ -n "$TOKEN" ] || { echo "   ✗ 登录失败"; exit 1; }
HEALTH="$(curl -fsS -H "Authorization: Bearer $TOKEN" "$HOST/api/v2/ai/health")"
grep -q '"status":"ok"' <<<"$HEALTH" || { echo "   ✗ health 非 ok: $HEALTH"; exit 1; }
grep -q '"tools_catalog"' <<<"$HEALTH" || { echo "   ✗ 能力缺少 tools_catalog: $HEALTH"; exit 1; }
LIVE_COMMIT="$(printf '%s' "$HEALTH" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const d=j.data||j;process.stdout.write(String((d.build||{}).commit||""))}catch(e){}})')"
if [ "$LIVE_COMMIT" != "$commit" ]; then
  echo "   ✗ 线上构建指纹为 \"$LIVE_COMMIT\"，期望 \"$commit\"（可能被别的发布覆盖）"
  exit 1
fi
echo "   ✓ health ok，线上 commit=$LIVE_COMMIT"

echo "== 6/6 记录发布基线（守护对拍用）"
docker save "$IMAGE" | gzip -1 >"$STATE_DIR/ai-service-image.tgz"
cat >"$STATE_DIR/ai-release.json" <<JSON
{
  "commit": "$commit",
  "version": "$version",
  "image": "$IMAGE",
  "image_config": "$CONFIG_DIGEST",
  "published_at": "$build_date",
  "host": "$HOST"
}
JSON
echo "   基线: $STATE_DIR/ai-release.json（commit ${commit}）"
echo "   镜像备份: $STATE_DIR/ai-service-image.tgz（$(du -h "$STATE_DIR/ai-service-image.tgz" | cut -f1)）"
echo "发布完成"