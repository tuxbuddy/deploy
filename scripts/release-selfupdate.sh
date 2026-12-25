#!/usr/bin/env bash
# 自助升级（self-update）发布：签名清单 → 上传制品 → 发布清单 → 回读校验。
#
# 签名复用 manage-agent 仓的 cmd/agent-releasesign —— 签名原文与 agent 验签
# 用同一份 internal/selfupdate 代码，两侧契约不会漂移。
#
# 用法：
#   scripts/release-selfupdate.sh \
#     --binary ../bin/manage-agent-linux-arm64 \
#     --version 0.3.0 --arch arm64 \
#     --base-url http://10.60.226.100:18080 \
#     --key ~/.agent-release/release.pem \
#     [--os linux] [--channel stable] [--min-agent-version 0.2.0] \
#     [--admin-user admin] [--notes "说明"] [--name 制品文件名] \
#     [--pubkey-out ../bin/release-keys.pem]   # 导出 agent 侧 keyring 公钥
#
# 管理员口令走环境变量 SELFUPDATE_ADMIN_PASSWORD（不进 shell 历史）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
AGENT="$WORKSPACE/manage-agent"

BINARY="" VERSION="" ARCH="" BASE_URL="" KEY=""
OS=linux CHANNEL=stable MIN_AGENT="" NOTES="" ADMIN_USER=admin NAME="" PUBKEY_OUT=""
ADMIN_PASSWORD="${SELFUPDATE_ADMIN_PASSWORD:-}"

die() { echo "✗ $*" >&2; exit 1; }

usage() { sed -n "2,17p" "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --binary) BINARY="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --base-url) BASE_URL="${2%/}"; shift 2 ;;
    --key) KEY="$2"; shift 2 ;;
    --os) OS="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --min-agent-version) MIN_AGENT="$2"; shift 2 ;;
    --notes) NOTES="$2"; shift 2 ;;
    --admin-user) ADMIN_USER="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --pubkey-out) PUBKEY_OUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1（--help 看用法）" ;;
  esac
done

if [ -z "$BINARY" ] || [ ! -f "$BINARY" ]; then die "--binary 必填且文件存在"; fi
[ -n "$VERSION" ] || die "--version 必填"
[ -n "$ARCH" ] || die "--arch 必填（amd64 / arm64）"
[ -n "$BASE_URL" ] || die "--base-url 必填（控制面地址，如 http://10.60.226.100:18080）"
[ -f "$KEY" ] || die "--key 私钥文件不存在: $KEY"
[ -n "$ADMIN_PASSWORD" ] || die "请设置环境变量 SELFUPDATE_ADMIN_PASSWORD"
[ -d "$AGENT" ] || die "缺少兄弟目录 manage-agent（签名工具所在）: $AGENT"
command -v curl >/dev/null 2>&1 || die "需要 curl"
command -v python3 >/dev/null 2>&1 || die "需要 python3"
command -v go >/dev/null 2>&1 || die "需要 go（运行 agent-releasesign）"

NAME="${NAME:-manage-agent-${VERSION}-${ARCH}}"
ARTIFACT_URL="$BASE_URL/api/v1/agent-releases/artifacts/$NAME"

echo "== 1/5 登录控制面"
login_payload="$(python3 -c 'import json,sys;print(json.dumps({"username":sys.argv[1],"password":sys.argv[2]}))' "$ADMIN_USER" "$ADMIN_PASSWORD")"
TOKEN="$(curl -sf -X POST "$BASE_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" --data "$login_payload" \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);t=(d.get("data") or {}).get("token");assert t, d;print(t)')" \
  || die "登录失败（检查地址 / 账号 / 口令）"
echo "   ✓ 登录成功"

echo "== 2/5 上传制品 $NAME"
curl -sf -X POST "$BASE_URL/api/v1/agent-releases/artifacts?name=$NAME" \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/octet-stream" \
  --data-binary @"$BINARY" >/dev/null || die "上传制品失败"
size="$(wc -c < "$BINARY" | tr -d " ")"
echo "   ✓ ${size} bytes → $ARTIFACT_URL"

echo "== 3/5 签名清单（agent-releasesign，与验签同一份代码）"
SIGN_ARGS=(-binary "$BINARY" -version "$VERSION" -os "$OS" -arch "$ARCH"
  -url "$ARTIFACT_URL" -key "$KEY" -channel "$CHANNEL")
if [ -n "$MIN_AGENT" ]; then SIGN_ARGS+=(-min-agent-version "$MIN_AGENT"); fi
if [ -n "$PUBKEY_OUT" ]; then SIGN_ARGS+=(-pubkey-out "$PUBKEY_OUT"); fi
if [ -n "$NOTES" ]; then SIGN_ARGS+=(-notes "$NOTES"); fi
MANIFEST="$(cd "$AGENT" && go run ./cmd/agent-releasesign "${SIGN_ARGS[@]}")" || die "签名失败"
echo "$MANIFEST" | python3 -c 'import json,sys;m=json.load(sys.stdin);r=m["releases"][0];print("   ✓", r["version"], r["sha256"][:16]+"...", "key_id="+r["key_id"])'

echo "== 4/5 发布清单 channel=$CHANNEL"
curl -sf -X POST "$BASE_URL/api/v1/agent-releases/manifest" \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  --data "$MANIFEST" >/dev/null || die "发布清单失败（校验错误看响应体：去掉 -sf 重跑）"
echo "   ✓ 已发布"

echo "== 5/5 回读校验（公开只读面，不带鉴权）"
curl -sf "$BASE_URL/api/v1/agent-releases/manifest?channel=$CHANNEL" \
  | python3 -c 'import json,sys;m=json.load(sys.stdin);assert m["schema"]=="agent-release-manifest/v1",m;print("   ✓ schema ok，releases =",len(m["releases"]))' \
  || die "回读校验失败"

echo ""
echo "完成：$VERSION ($OS/$ARCH) → ${BASE_URL}（channel=${CHANNEL}）"
echo "agent 侧启用：self_update.enabled=true + manifest_url=$BASE_URL/api/v1/agent-releases/manifest?channel=$CHANNEL + keys_file=<公钥文件>"
