#!/usr/bin/env bash
# 从兄弟仓库构建 manage 套件镜像。
#
# 用法：
#   ./scripts/build-images.sh                 # 构建本机架构，加载到本地 docker
#   ./scripts/build-images.sh --push          # 构建并推送
#   ./scripts/build-images.sh --push --multi-arch   # amd64+arm64 双架构（必须 --push，buildx 限制）
#
# 环境变量：
#   REGISTRY   镜像仓库前缀（默认 ghcr.io/tuxbuddy）
#   TAG        镜像 tag（默认 latest；发布时建议用具体版本号）
#
# 目录约定（与本仓库同级）：
#   ../manage-service  ../manage-agent  ../manage-frontend
set -euo pipefail

PUSH=0
MULTI_ARCH=0
for arg in "$@"; do
    case "$arg" in
        --push)       PUSH=1 ;;
        --multi-arch) MULTI_ARCH=1 ;;
        *) echo "未知参数：${arg}（支持 --push --multi-arch）" >&2; exit 1 ;;
    esac
done
if [ "$MULTI_ARCH" = 1 ] && [ "$PUSH" != 1 ]; then
    echo "--multi-arch 需要同时 --push（buildx 多平台产物无法直接加载进本地 docker）" >&2
    exit 1
fi

REGISTRY="${REGISTRY:-ghcr.io/tuxbuddy}"
TAG="${TAG:-latest}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

[ -d "$ROOT/../manage-service" ]  || { echo "缺少 ../manage-service" >&2;  exit 1; }
[ -d "$ROOT/../manage-agent" ]    || { echo "缺少 ../manage-agent" >&2;    exit 1; }
[ -d "$ROOT/../manage-frontend" ] || { echo "缺少 ../manage-frontend" >&2; exit 1; }

# git 版本信息注入镜像（manage-service 的 Dockerfile 声明了 VERSION/COMMIT ARG）
version_of() {
    (cd "$1" && git describe --tags --always --dirty 2>/dev/null || echo dev)
}
commit_of() {
    (cd "$1" && git rev-parse --short HEAD 2>/dev/null || echo unknown)
}

build() {
    local name="$1" dir="$2" dockerfile="$3"
    shift 3
    echo "==> $name"
    local cmd=(buildx build -t "$REGISTRY/$name:$TAG" -f "$dir/$dockerfile")
    if [ "$MULTI_ARCH" = 1 ]; then
        cmd+=(--platform "linux/amd64,linux/arm64" --push)
    elif [ "$PUSH" = 1 ]; then
        cmd+=(--push)
    else
        cmd+=(--load)
    fi
    docker "${cmd[@]}" "$@" "$dir"
}

build manage-service  "$ROOT/../manage-service"  Dockerfile \
    --build-arg "VERSION=$(version_of "$ROOT/../manage-service")" \
    --build-arg "COMMIT=$(commit_of "$ROOT/../manage-service")"
build manage-agent    "$ROOT/../manage-agent"    Dockerfile \
    --build-arg "VERSION=$(version_of "$ROOT/../manage-agent")" \
    --build-arg "COMMIT=$(commit_of "$ROOT/../manage-agent")"
(cd "$ROOT/../manage-frontend" && npm ci && npm run build)
build manage-frontend "$ROOT/frontend-context" ../Dockerfile.frontend \
    --build-context "web=$ROOT/../manage-frontend/dist" --build-arg CONSOLE_DIST=web

echo "完成：$REGISTRY/manage-{service,agent,frontend}:$TAG"
