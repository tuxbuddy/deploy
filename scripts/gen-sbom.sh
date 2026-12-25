#!/usr/bin/env bash
# 生成 SBOM（SPDX / CycloneDX JSON），来源可以是镜像、目录或单个二进制。
#
# 前置工具（二选一，syft 优先）：
#   syft  —— brew install syft（或 anchore/syft/syft）
#            或 curl -sSfL https://raw.githubusercontent.com/anchore/syft/main/install.sh | sh -s -- v1.57.2
#   trivy —— brew install trivy
# 两者都缺失时本脚本报错退出，不产出占位文件。
#
# 用法：
#   scripts/gen-sbom.sh --image ghcr.io/tuxbuddy/manage-service:k3s43 --output sbom.json
#   scripts/gen-sbom.sh --dir service-dist --output sbom.json
#   scripts/gen-sbom.sh --file service-dist/server --output sbom.json [--format cyclonedx-json]
#
# CI：.github/workflows/dist.yaml（手动触发）调用；本地手动跑同样可用。
set -euo pipefail

usage() {
    cat <<'EOF'
用法: scripts/gen-sbom.sh --image <ref> | --dir <目录> | --file <文件> --output <文件> [--format spdx-json|cyclonedx-json]
EOF
}

FORMAT="spdx-json"
SOURCE=""
OUTPUT=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --image|--dir|--file)
            [ "$#" -ge 2 ] || { echo "参数 $1 需要值" >&2; usage >&2; exit 2; }
            SOURCE="$2"; SOURCE_KIND="${1#--}"; shift 2 ;;
        --output)
            [ "$#" -ge 2 ] || { echo "参数 --output 需要值" >&2; usage >&2; exit 2; }
            OUTPUT="$2"; shift 2 ;;
        --format)
            [ "$#" -ge 2 ] || { echo "参数 --format 需要值" >&2; usage >&2; exit 2; }
            FORMAT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[ -n "$SOURCE" ] || { echo "必须指定 --image / --dir / --file 之一" >&2; usage >&2; exit 2; }
[ -n "$OUTPUT" ] || { echo "必须指定 --output" >&2; usage >&2; exit 2; }
case "$FORMAT" in
    spdx-json|cyclonedx-json) ;;
    *) echo "--format 只支持 spdx-json / cyclonedx-json，得到 $FORMAT" >&2; exit 2 ;;
esac
case "$SOURCE_KIND" in
    dir) [ -d "$SOURCE" ] || { echo "目录不存在: $SOURCE" >&2; exit 2; } ;;
    file) [ -f "$SOURCE" ] || { echo "文件不存在: $SOURCE" >&2; exit 2; } ;;
esac

TMP_OUT="$(mktemp "${OUTPUT}.XXXXXX")"
trap 'rm -f "$TMP_OUT"' EXIT

# syft 的目标语法：镜像原样；目录/文件要带 dir:/ file: 前缀。
syft_target() {
    case "$SOURCE_KIND" in
        image) echo "$SOURCE" ;;
        dir)   echo "dir:$SOURCE" ;;
        file)  echo "file:$SOURCE" ;;
    esac
}

if command -v syft >/dev/null 2>&1; then
    if syft "$(syft_target)" -o "$FORMAT" > "$TMP_OUT"; then
        :
    else
        echo "syft 扫描失败（目标 ${SOURCE}）" >&2
        exit 1
    fi
elif command -v trivy >/dev/null 2>&1; then
    # trivy 不支持单二进制扫描：--file 退化为扫所在目录。
    TRIVY_FORMAT="$FORMAT"
    if [ "$TRIVY_FORMAT" = "cyclonedx-json" ]; then
        TRIVY_FORMAT="cyclonedx"
    fi
    if [ "$SOURCE_KIND" = "file" ]; then
        echo "note: trivy 不支持单文件扫描，改扫其所在目录" >&2
        SOURCE_KIND="dir"
        SOURCE="$(dirname "$SOURCE")"
    fi
    if [ "$SOURCE_KIND" = "image" ]; then
        TRIVY_MODE="image"
    else
        TRIVY_MODE="fs"
    fi
    if trivy --quiet "$TRIVY_MODE" --format "$TRIVY_FORMAT" --output "$TMP_OUT" "$SOURCE"; then
        :
    else
        echo "trivy 扫描失败（目标 ${SOURCE}）" >&2
        exit 1
    fi
else
    echo "缺少 SBOM 工具：请安装 syft（推荐）或 trivy 后重试。" >&2
    echo "  brew install syft" >&2
    echo "  或 curl -sSfL https://raw.githubusercontent.com/anchore/syft/main/install.sh | sh -s -- v1.57.2" >&2
    exit 2
fi

[ -s "$TMP_OUT" ] || { echo "SBOM 产出为空（目标 ${SOURCE}）" >&2; exit 1; }
mv "$TMP_OUT" "$OUTPUT"
trap - EXIT
echo "SBOM 已生成: ${OUTPUT}（格式 ${FORMAT}）"
