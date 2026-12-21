#!/usr/bin/env bash
# install-agent.sh / install-service.sh 多发行版容器 E2E。
# 容器内无 systemd：用 shim 断言 systemctl 调用；二进制用假文件 + file:// 下载路径，
# 并覆盖 SHA256 正确/错误两条路径。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

# 假二进制与 SHA256
TESTDIR="$(mktemp -d /tmp/ai-e2e.XXXXXX)"
export TESTDIR
trap 'rm -rf "$TESTDIR"' EXIT
printf '#!/bin/sh\necho fake-ai-agent\n' > $TESTDIR/ai-agent
printf '#!/bin/sh\necho fake-ai-service\n' > $TESTDIR/ai-service
chmod +x $TESTDIR/ai-agent $TESTDIR/ai-service
AGENT_SHA=$(sha256sum $TESTDIR/ai-agent | awk '{print $1}')

SERVICE_SHA=$(sha256sum "$TESTDIR/ai-service" | awk '{print $1}')

# systemctl shim：记录调用并成功返回
mkdir -p $TESTDIR/bin
cat > $TESTDIR/bin/systemctl <<'SHIM'
#!/bin/sh
echo "systemctl $*" >> $TESTDIR/systemctl.log
exit 0
SHIM
chmod +x $TESTDIR/bin/systemctl
export PATH="$TESTDIR/bin:$PATH"
export SKIP_ROOT_CHECK=1
export AGENT_CFG_SRC="$TESTDIR/test-templates"
mkdir -p "$AGENT_CFG_SRC"
echo '{}' > "$AGENT_CFG_SRC/config.json"

fail=0

echo "==> E2E-1: install-agent.sh file:// + SHA256 正确"
PREFIX=$TESTDIR/prefix BIN=$TESTDIR/prefix/bin/ai-agent \
  DOWNLOAD_URL="file://$TESTDIR/ai-agent" SHA256="$AGENT_SHA" \
  bash scripts/install-agent.sh >$TESTDIR/agent.log 2>&1 || { echo "  FAIL 执行失败"; tail -5 $TESTDIR/agent.log; fail=1; }
[ -x $TESTDIR/prefix/bin/ai-agent ] || { echo "  FAIL 二进制未安装"; fail=1; }
$TESTDIR/prefix/bin/ai-agent | grep -q fake-ai-agent || { echo "  FAIL 二进制不可执行"; fail=1; }
[ -f $TESTDIR/prefix/share/ai_agent/config.json.template ] || { echo "FAIL 安装模板缺失"; fail=1; }
echo "  ok   agent 安装"

echo "==> E2E-2: install-agent.sh SHA256 错误应拒绝"
if DOWNLOAD_URL="file://$TESTDIR/ai-agent" SHA256=deadbeef \
  PREFIX=$TESTDIR/prefix2 BIN=$TESTDIR/prefix2/bin/ai-agent \
  bash scripts/install-agent.sh >$TESTDIR/agent-bad.log 2>&1; then
  echo "  FAIL 错误 SHA256 未拒绝"; fail=1
else
  echo "  ok   错误 SHA256 拒绝"
fi

echo "==> E2E-3: install-service.sh（systemd shim 断言）"
BIN_DIR=$TESTDIR/prefix/bin LIB_DIR=$TESTDIR/lib ETC_DIR=$TESTDIR/etc UNIT_DIR=$TESTDIR/systemd/system \
  SHA256="$SERVICE_SHA" DOWNLOAD_URL="file://$TESTDIR/ai-service" \
  bash scripts/install-service.sh >$TESTDIR/service.log 2>&1 || { echo "  FAIL 执行失败"; tail -5 $TESTDIR/service.log; fail=1; }
[ -x $TESTDIR/prefix/bin/ai-service ] || { echo "  FAIL 二进制未安装"; fail=1; }
grep -q "enable ai-service.service" $TESTDIR/systemctl.log || { echo "  FAIL systemctl enable 未调用"; fail=1; }
if grep -q "__BIN_DIR__" $TESTDIR/systemd/system/ai-service.service 2>/dev/null; then echo "  FAIL 单元模板未渲染"; fail=1; fi
echo "  ok   service 安装"

if DOWNLOAD_URL="file://$TESTDIR/ai-service" SHA256="$AGENT_SHA" \
    BIN_DIR="$TESTDIR/negative/bin" LIB_DIR="$TESTDIR/negative/lib" ETC_DIR="$TESTDIR/negative/etc" UNIT_DIR="$TESTDIR/negative/units" \
    bash scripts/install-service.sh >"$TESTDIR/service-bad.log" 2>&1; then
  echo "FAIL service 接受了错误的校验和"
  fail=1
fi
if [ "$fail" -ne 0 ]; then
  echo "INSTALLER E2E FAILED"
  exit 1
fi
echo "INSTALLER E2E OK"
