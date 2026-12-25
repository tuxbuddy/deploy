#!/usr/bin/env bash
# Helm chart 打包并推送 OCI registry（ghcr.io/tuxbuddy/charts）。
#
# 前置：helm v3.8+（OCI 支持内置）。registry 登录二选一：
#   - 提前执行 helm registry login（CI 里用 GITHUB_TOKEN，见下方示例）
#   - 或本脚本运行时环境变量 HELM_USER / HELM_PASSWORD，脚本代为登录
#
# 用法：
#   scripts/push-helm-oci.sh [--chart k8s/manage] [--registry oci://ghcr.io/tuxbuddy/charts]
#                            [--version 0.3.1] [--app-version v0.1.0]
#   --version 缺省取 Chart.yaml 的 version；--app-version 缺省不动 appVersion。
#
# CI 示例（ci.yaml publish-chart job 的可复用版）：
#   helm registry login ghcr.io -u "$GITHUB_ACTOR" -p "$GH_TOKEN"
#   scripts/push-helm-oci.sh --version "$TAG"
#
# 产物：manage-<version>.tgz（留在仓库根，gitignore 已忽略 *.tgz）+ 推送回显。
set -euo pipefail

usage() {
    cat <<'EOF'
用法: scripts/push-helm-oci.sh [--chart k8s/manage] [--registry oci://ghcr.io/tuxbuddy/charts]
                               [--version 0.3.1] [--app-version v0.1.0]
  --version 缺省取 Chart.yaml 的 version；--app-version 缺省不动 appVersion。
  登录：提前 helm registry login，或环境变量 HELM_USER/HELM_PASSWORD。
EOF
}

CHART_PATH="${CHART_PATH:-k8s/manage}"
REGISTRY="${HELM_REGISTRY:-oci://ghcr.io/tuxbuddy/charts}"
VERSION=""
APP_VERSION=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --chart)
            [ "$#" -ge 2 ] || { echo "参数 --chart 需要值" >&2; exit 2; }
            CHART_PATH="$2"; shift 2 ;;
        --registry)
            [ "$#" -ge 2 ] || { echo "参数 --registry 需要值" >&2; exit 2; }
            REGISTRY="$2"; shift 2 ;;
        --version)
            [ "$#" -ge 2 ] || { echo "参数 --version 需要值" >&2; exit 2; }
            VERSION="$2"; shift 2 ;;
        --app-version)
            [ "$#" -ge 2 ] || { echo "参数 --app-version 需要值" >&2; exit 2; }
            APP_VERSION="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

command -v helm >/dev/null 2>&1 || { echo "缺少 helm（brew install helm）" >&2; exit 2; }
[ -f "$CHART_PATH/Chart.yaml" ] || { echo "chart 不存在: $CHART_PATH/Chart.yaml" >&2; exit 2; }

# registry 参数必须是 oci:// 形式，防止误推 https://
case "$REGISTRY" in
    oci://*) ;;
    *) echo "--registry 必须是 oci:// 前缀，得到 $REGISTRY" >&2; exit 2 ;;
esac

# 环境变量登录（可选）：给 CI/本地省一次手工 helm registry login。
if [ -n "${HELM_USER:-}" ] && [ -n "${HELM_PASSWORD:-}" ]; then
    host="${REGISTRY#oci://}"
    echo "helm registry login ${host}（来自 HELM_USER/HELM_PASSWORD）"
    if ! helm registry login "$host" -u "$HELM_USER" --password-stdin < \
        <(printf '%s' "$HELM_PASSWORD"); then
        echo "helm registry login 失败" >&2
        exit 1
    fi
fi

# 打包前 lint：坏 chart 不该走到 push。
if ! helm lint "$CHART_PATH"; then
    echo "helm lint 失败，终止推送" >&2
    exit 1
fi

PKG_ARGS=(helm package "$CHART_PATH")
if [ -n "$VERSION" ]; then
    PKG_ARGS+=(--version "$VERSION")
fi
if [ -n "$APP_VERSION" ]; then
    PKG_ARGS+=(--app-version "$APP_VERSION")
fi

echo "== helm package（version=${VERSION:-Chart.yaml 默认}）"
if ! "${PKG_ARGS[@]}"; then
    echo "helm package 失败" >&2
    exit 1
fi

TGZ="manage-*.tgz"
# 定位本次包出的 tgz：优先 --version 指定名，否则取 Chart.yaml 版本号。
if [ -n "$VERSION" ]; then
    TGZ="manage-$VERSION.tgz"
else
    chart_version="$(awk '/^version:/ {print $2; exit}' "$CHART_PATH" | tr -d '"')"
    TGZ="manage-$chart_version.tgz"
fi
[ -f "$TGZ" ] || { echo "打包产物不存在: $TGZ" >&2; exit 1; }

echo "== helm push $TGZ → $REGISTRY"
if ! helm push "$TGZ" "$REGISTRY"; then
    echo "helm push 失败（检查 registry 登录态与权限）" >&2
    exit 1
fi

# 本地校验和：离线分发/审计用（远端 digest 以 helm push 回显为准）。
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$TGZ"
elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$TGZ"
fi
echo "推送完成: ${REGISTRY}（chart ${TGZ}）"
