#!/usr/bin/env bash
# ai-agent 安装脚本（终端 TUI Agent）：适用于 Ubuntu / Debian / CentOS / Rocky /
# OpenCloudOS 等（Linux amd64/arm64）。
#
# 用法：
#   sudo bash scripts/install-agent.sh                     # 从 ./bin/ai-agent 安装
#   DOWNLOAD_URL=... SHA256=... bash scripts/install-agent.sh
#
# 布局与 deb/rpm 包一致：
#   /usr/bin/ai-agent
#   /usr/share/ai_agent/config.json.template
#   /usr/share/ai_agent/subagents.json.template
#   /usr/share/ai_agent/skills/...
# 首次运行 ai-agent 时自动在 ~/.ai_agent/ 初始化用户配置。
set -euo pipefail

DOWNLOAD_URL="${DOWNLOAD_URL:-}"
SHA256="${SHA256:-}"
PREFIX="${PREFIX:-/usr}"
BIN="${BIN:-$PREFIX/bin/ai-agent}"
SHARE_DIR="${SHARE_DIR:-$PREFIX/share/ai_agent}"

# SKIP_ROOT_CHECK=1 仅用于 CI/测试环境（容器内非 root 用户模拟安装路径）。
if [ "$(id -u)" -ne 0 ] && [ "${SKIP_ROOT_CHECK:-0}" != "1" ]; then
  echo "错误：请用 root/sudo 运行本脚本" >&2
  exit 1
fi


# digest 计算并比对：SHA256 校验失败必须硬失败（sha256sum -c 对格式非法行
# 只告警不退出，这里改为显式比较）；macOS 宿主机无 sha256sum 时回退 shasum。
digest() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

verify_sha() {
  [ -n "$SHA256" ] || return 0
  actual="$(digest "$1")"
  if [ "$actual" != "$(echo "$SHA256" | tr 'A-Z' 'a-z' | tr -d '[:space:]')" ]; then
    echo "错误：SHA256 校验失败（expected=$SHA256 actual=${actual}）" >&2
    exit 1
  fi
}

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64) GOARCH=amd64 ;;
  aarch64 | arm64) GOARCH=arm64 ;;
  *) echo "错误：不支持的架构 $ARCH" >&2; exit 1 ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

echo "==> 获取 ai-agent（linux-${GOARCH}）"
if [ -n "$DOWNLOAD_URL" ]; then
  curl -fsSL "$DOWNLOAD_URL" -o "$workdir/ai-agent"
  verify_sha "$workdir/ai-agent"
else
  BIN_SRC="$REPO_ROOT/bin/ai-agent"
  [ -x "$BIN_SRC" ] || { echo "错误：未找到 ${BIN_SRC}（先在 ai-agent 仓 make build）或设置 DOWNLOAD_URL" >&2; exit 1; }
  cp "$BIN_SRC" "$workdir/ai-agent"
fi

echo "==> 安装二进制与资源模板"
mkdir -p "$(dirname "$BIN")"
install -m 0755 "$workdir/ai-agent" "$BIN"
mkdir -p "$SHARE_DIR/skills"
AGENT_CFG_SRC="${AGENT_CFG_SRC:-$REPO_ROOT/../../ai-agent/configs/ai_agent}"
if [ -d "$AGENT_CFG_SRC" ]; then
  cp -a "$AGENT_CFG_SRC/config.json" "$SHARE_DIR/config.json.template" 2>/dev/null || true
  cp -a "$AGENT_CFG_SRC/subagents.json" "$SHARE_DIR/subagents.json.template" 2>/dev/null || true
  cp -a "$AGENT_CFG_SRC/skills/." "$SHARE_DIR/skills/" 2>/dev/null || true
fi

cat <<EOF

安装完成：
  二进制     $BIN
  资源模板   ${SHARE_DIR}（config.json.template / skills/）

下一步：
  1. 以使用者身份运行: ai-agent   # 首次运行会在 ~/.ai_agent/ 初始化配置
  2. 在 ~/.ai_agent/config.json 填入 API Key（支持 \${VAR} 环境变量插值）
EOF
