#!/usr/bin/env bash
# 从兄弟仓库构建 AI Suite 镜像并推送到 ghcr.io/tuxbuddy。
#
# 用法（在仓库根执行）：
#   ./scripts/build-images.sh                 # 构建并 docker load（本机可用）
#   ./scripts/build-images.sh --multi-arch    # buildx amd64+arm64 并推送
#   IMAGE_REPO=ghcr.io/tuxbuddy TAG=dev ./scripts/build-images.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PARENT="$(cd "$REPO_ROOT/../.." && pwd)"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/tuxbuddy}"
TAG="${TAG:-latest}"
MULTI_ARCH=false
[ "${1:-}" = "--multi-arch" ] && MULTI_ARCH=true

version_of() {
  git -C "$1" rev-parse --short HEAD 2>/dev/null || echo "unknown"
}

build() {
  local repo_dir="$1" repo_name="$2"
  local dir="$repo_dir"
  [ -d "$dir" ] || { echo "错误：未找到 ${dir}（本仓需与 ai-service 平级检出）" >&2; exit 1; }
  local ver commit
  ver="$(version_of "$dir")"
  commit="$ver"
  local -a cmd=(docker buildx build
    --build-arg "VERSION=$ver" --build-arg "COMMIT=$commit"
    -t "$IMAGE_REPO/$repo_name:$TAG")
  if $MULTI_ARCH; then
    cmd+=(--platform linux/amd64,linux/arm64 --push)
  else
    cmd+=(--load)
  fi
  "${cmd[@]}" "$dir"
}

echo "==> 构建 $IMAGE_REPO/ai-service:${TAG}（含 diaglite/diagagent）"
build "$PARENT/ai-service" ai-service
echo "完成：$IMAGE_REPO/ai-service:$TAG"
