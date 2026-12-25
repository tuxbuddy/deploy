#!/usr/bin/env bash
# cosign 制品签名 / 验签骨架（keyless，Sigstore Fulcio + Rekor）。
#
# 前置：cosign v2+（brew install cosign，或 sigstore/cosign-installer@v4 in CI）。
#
# keyless 说明：
#   - CI：workflow 需带 permissions: id-token: write，cosign 直接用 GitHub OIDC
#     免密签名（见 .github/workflows/dist.yaml）。
#   - 本地：cosign sign 会弹浏览器走 OIDC 登录；无浏览器环境请改用
#     COSIGN_KEY/COSIGN_PUBLIC_KEY 密钥模式（本脚本骨架只覆盖 keyless，
#     密钥模式按 cosign 文档手工执行）。
#   - 验签校验签名者身份：SIGN_IDENTITY_REGEXP（默认限定 tuxbuddy 的 GitHub
#     workflow）+ SIGN_OIDC_ISSUER（默认 GitHub OIDC issuer）。
#
# 用法：
#   scripts/sign-artifacts.sh sign     <file|镜像ref> [更多...]
#   scripts/sign-artifacts.sh verify   <file|镜像ref> [更多...]
#   scripts/sign-artifacts.sh checksums <文件|目录> [更多...]   # 生成 .sha256 清单
#
# 文件签名产物：<file>.sig（签名）+ <file>.cert（Fulcio 证书），
# 验签时两者与原文件必须同时在场。
set -euo pipefail

# 验签侧身份约束；发布方域名的 identity 需要时可被环境变量覆盖。
SIGN_IDENTITY_REGEXP="${SIGN_IDENTITY_REGEXP:-^https://github.com/tuxbuddy/}"
SIGN_OIDC_ISSUER="${SIGN_OIDC_ISSUER:-https://token.actions.githubusercontent.com}"

usage() {
    cat <<'EOF'
用法: scripts/sign-artifacts.sh sign|verify|checksums <制品...>
  制品可以是本地文件路径或镜像引用（repo:tag / repo@sha256:...）。
EOF
}

is_image_ref() {
    # 含 @sha256: 或含 ":" 且不含 "/" 开头的路径分隔歧义 —— 镜像 ref 必然形如
    # host/repo:tag 或 repo@digest；本地文件路径不会带 :tag 结构。保守判断。
    case "$1" in
        *@sha256:*|*/*:*) return 0 ;;
        *) return 1 ;;
    esac
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$@"
    else
        echo "缺少 sha256sum / shasum，无法计算校验和" >&2
        return 1
    fi
}

require_cosign() {
    if ! command -v cosign >/dev/null 2>&1; then
        echo "缺少 cosign：brew install cosign（CI 用 sigstore/cosign-installer）" >&2
        exit 2
    fi
}

cmd=""; shift_args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        sign|verify|checksums)
            [ -z "$cmd" ] || { echo "只允许一个子命令" >&2; usage >&2; exit 2; }
            cmd="$1" ;;
        -h|--help) usage; exit 0 ;;
        *) shift_args+=("$1") ;;
    esac
    shift
done
[ -n "$cmd" ] || { echo "缺少子命令 sign/verify/checksums" >&2; usage >&2; exit 2; }
[ "${#shift_args[@]}" -gt 0 ] || { echo "缺少制品参数" >&2; usage >&2; exit 2; }

if [ "$cmd" = "checksums" ]; then
    OUT="sha256sums.txt"
    : > "$OUT.tmp"
    for item in "${shift_args[@]}"; do
        if [ -d "$item" ]; then
            # 目录：对其中普通文件逐一登记（不递归，交付物都是平铺的）；
            # sha256 是函数，find -exec 调不到，逐行读。
            while IFS= read -r f; do
                sha256 "$f" >> "$OUT.tmp"
            done < <(find "$item" -maxdepth 1 -type f | sort)
        elif [ -f "$item" ]; then
            sha256 "$item" >> "$OUT.tmp"
        else
            echo "checksums 目标不存在: $item" >&2
            rm -f "$OUT.tmp"
            exit 2
        fi
    done
    if [ ! -s "$OUT.tmp" ]; then
        echo "没有可登记的文件" >&2
        rm -f "$OUT.tmp"
        exit 1
    fi
    mv "$OUT.tmp" "$OUT"
    echo "校验和清单已生成: $OUT"
    exit 0
fi

require_cosign
FAILURES=0
for item in "${shift_args[@]}"; do
    if is_image_ref "$item"; then
        if [ "$cmd" = "sign" ]; then
            echo "== keyless 签名镜像: $item"
            if cosign sign --yes "$item"; then
                echo "ok: 镜像签名 $item"
            else
                echo "FAIL: 镜像签名 $item" >&2
                FAILURES=$((FAILURES + 1))
            fi
        else
            echo "== keyless 验签镜像: $item"
            if cosign verify \
                --certificate-identity-regexp "$SIGN_IDENTITY_REGEXP" \
                --certificate-oidc-issuer "$SIGN_OIDC_ISSUER" \
                "$item" >/dev/null; then
                echo "ok: 镜像验签 $item"
            else
                echo "FAIL: 镜像验签 $item" >&2
                FAILURES=$((FAILURES + 1))
            fi
        fi
    else
        if [ ! -f "$item" ]; then
            echo "文件不存在: $item" >&2
            FAILURES=$((FAILURES + 1))
            continue
        fi
        if [ "$cmd" = "sign" ]; then
            echo "== keyless 签名文件: $item"
            if cosign sign-blob --yes \
                --output-signature "$item.sig" \
                --output-certificate "$item.cert" \
                "$item" >/dev/null; then
                echo "ok: 文件签名 ${item}（$item.sig + $item.cert）"
            else
                echo "FAIL: 文件签名 $item" >&2
                FAILURES=$((FAILURES + 1))
            fi
        else
            echo "== keyless 验签文件: $item"
            if [ ! -f "$item.sig" ] || [ ! -f "$item.cert" ]; then
                echo "FAIL: 缺少 $item.sig / $item.cert（先 sign 生成）" >&2
                FAILURES=$((FAILURES + 1))
                continue
            fi
            if cosign verify-blob \
                --signature "$item.sig" \
                --certificate "$item.cert" \
                --certificate-identity-regexp "$SIGN_IDENTITY_REGEXP" \
                --certificate-oidc-issuer "$SIGN_OIDC_ISSUER" \
                "$item" >/dev/null; then
                echo "ok: 文件验签 $item"
            else
                echo "FAIL: 文件验签 $item" >&2
                FAILURES=$((FAILURES + 1))
            fi
        fi
    fi
done

if [ "$FAILURES" -gt 0 ]; then
    echo "== $cmd 失败 $FAILURES 项 ==" >&2
    exit 1
fi
echo "== $cmd 全部通过 =="
