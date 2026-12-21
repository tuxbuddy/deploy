#!/usr/bin/env bash
# ai-service 裸机安装脚本：二进制 + systemd 单元 + 配置目录。
# 适用于 Ubuntu / Debian / CentOS / Rocky / OpenCloudOS 等发行版（Linux amd64/arm64）。
#
# 用法：
#   sudo bash scripts/install-service.sh                          # 从 ./bin/ 安装
#   DOWNLOAD_URL=... SHA256=... bash scripts/install-service.sh   # 先下载再安装
#   VERSION=0.1.0 bash scripts/install-service.sh                 # 显式版本号（写元数据）
set -euo pipefail

DOWNLOAD_URL="${DOWNLOAD_URL:-}"
SHA256="${SHA256:-}"
VERSION="${VERSION:-unknown}"
BIN_DIR="${BIN_DIR:-/usr/local/bin}"
LIB_DIR="${LIB_DIR:-/var/lib/ai-service}"
ETC_DIR="${ETC_DIR:-/etc/ai-service}"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
SERVICE_USER="${SERVICE_USER:-ai}"
UNIT_SRC="$(cd "$(dirname "$0")/.." && pwd)/deploy/systemd/ai-service.service"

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

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

echo "==> 获取 ai-service（linux-${GOARCH}）"
if [ -n "$DOWNLOAD_URL" ]; then
  curl -fsSL "$DOWNLOAD_URL" -o "$workdir/ai-service"
  verify_sha "$workdir/ai-service"
else
  BIN_SRC="$(cd "$(dirname "$0")/.." && pwd)/bin/ai-service"
  [ -x "$BIN_SRC" ] || { echo "错误：未找到 ${BIN_SRC}（先在 ai-service 仓 make build）或设置 DOWNLOAD_URL" >&2; exit 1; }
  cp "$BIN_SRC" "$workdir/ai-service"
fi

echo "==> 创建系统用户与目录"
mkdir -p "$LIB_DIR" "$ETC_DIR"
if [ "${SKIP_ROOT_CHECK:-0}" != "1" ]; then
  id "$SERVICE_USER" >/dev/null 2>&1 || useradd --system --home-dir "$LIB_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
  chown "$SERVICE_USER:$SERVICE_USER" "$LIB_DIR"
fi

echo "==> 安装二进制"
mkdir -p "$BIN_DIR"
install -m 0755 "$workdir/ai-service" "$BIN_DIR/ai-service"

echo "==> 安装 systemd 单元"
mkdir -p "$UNIT_DIR"
sed "s|__BIN_DIR__|$BIN_DIR|g" "$UNIT_SRC" > "$UNIT_DIR/ai-service.service"
systemctl daemon-reload
systemctl enable ai-service.service

cat <<EOF

安装完成：
  二进制     $BIN_DIR/ai-service
  工作目录   $LIB_DIR
  配置目录   ${ETC_DIR}（环境文件 ai-service.env，参考 .env.example）
  版本       $VERSION

下一步：
  1. vim $ETC_DIR/ai-service.env    # 至少设置 AUTH_JWT_SECRET / LLM_API_KEY
  2. systemctl enable --now ai-service
  3. curl http://127.0.0.1:18000/api/v2/ai/health
EOF
