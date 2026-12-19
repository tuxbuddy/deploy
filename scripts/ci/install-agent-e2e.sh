#!/usr/bin/env bash
# install-agent.sh 容器内 E2E（root）：rpm 系 / deb 系真实安装路径。
# 由 CI 的 install-agent-compat 矩阵（rockylinux:9 / ubuntu:22.04 / debian:12）执行，
# 本地也可在 Linux 容器里手动跑：bash scripts/ci/install-agent-e2e.sh
# 覆盖：配置生成、systemd 单元落盘、file:// 下载 + SHA256 通过/拒绝两条路径。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（全文件禁用 SC2015）
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FAILURES=0
ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

# 容器无 systemd：伪造 systemctl 记录调用
mkdir -p /tmp/shim
cat > /tmp/shim/systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> /tmp/shim/systemctl.log
exit 0
EOF
chmod +x /tmp/shim/systemctl
export PATH="/tmp/shim:$PATH"

# 伪造 agent 二进制并算 sha256
printf '#!/bin/sh\necho manage-agent-fake\n' > /tmp/manage-agent
chmod +x /tmp/manage-agent
SUM="$(sha256sum /tmp/manage-agent | awk '{print $1}')"

echo "== 正常安装（file:// 下载 + SHA256 通过）=="
CONTROL_PLANE_URL="https://manage.example.com" \
REGISTER_TOKEN="tok123" \
DOWNLOAD_URL="file:///tmp/manage-agent" \
SHA256="$SUM" \
bash "$ROOT/scripts/install-agent.sh" >/tmp/install.log 2>&1 \
    && ok "安装退出 0" || fail "安装退出非 0（见 /tmp/install.log）"

[ -x /opt/manage-agent/manage-agent ] && ok "二进制已安装且可执行" || fail "二进制缺失"
grep -q 'base_url: "https://manage.example.com"' /opt/manage-agent/config.yaml \
    && ok "config.base_url 正确" || fail "config.base_url 错误"
grep -q 'register_token: "tok123"' /opt/manage-agent/config.yaml \
    && ok "config.register_token 正确" || fail "config.register_token 错误"
grep -q 'insecure_skip_verify: false' /opt/manage-agent/config.yaml \
    && ok "config.insecure_skip_verify 默认 false" || fail "insecure_skip_verify 默认值错误"
grep -q 'execute_commands: false' /opt/manage-agent/config.yaml \
    && ok "config.execute_commands 默认 false" || fail "execute_commands 默认值错误"
[ -f /etc/systemd/system/manage-agent.service ] && ok "systemd 单元已写入" \
    || fail "systemd 单元缺失"
grep -q "daemon-reload" /tmp/shim/systemctl.log && grep -q "enable --now manage-agent" \
    /tmp/shim/systemctl.log && ok "systemctl reload+enable 已调用" \
    || fail "systemctl 调用序列不对：$(cat /tmp/shim/systemctl.log)"

echo "== EXECUTE_COMMANDS=true 覆盖 =="
rm -rf /opt/manage-agent
CONTROL_PLANE_URL="https://manage.example.com" \
REGISTER_TOKEN="tok123" \
EXECUTE_COMMANDS="true" \
DOWNLOAD_URL="file:///tmp/manage-agent" \
SHA256="$SUM" \
bash "$ROOT/scripts/install-agent.sh" >/tmp/install-exec.log 2>&1 \
    && ok "EXECUTE_COMMANDS 安装退出 0" || fail "EXECUTE_COMMANDS 安装失败（见 /tmp/install-exec.log）"
grep -q 'execute_commands: true' /opt/manage-agent/config.yaml \
    && ok "config.execute_commands 已开启" || fail "execute_commands 未按 EXECUTE_COMMANDS=true 渲染"

echo "== SHA256 不符 → 拒绝且不留残骸 =="
rm -rf /opt/manage-agent
if CONTROL_PLANE_URL="https://manage.example.com" \
   DOWNLOAD_URL="file:///tmp/manage-agent" \
   SHA256="deadbeef0000000000000000000000000000000000000000000000000000000" \
   bash "$ROOT/scripts/install-agent.sh" >/tmp/badsum.log 2>&1; then
    fail "sha256 不符却安装成功"
else
    ok "sha256 不符被拒绝"
fi
grep -q "sha256 校验失败" /tmp/badsum.log && ok "错误信息明确" \
    || fail "错误信息缺失：$(cat /tmp/badsum.log)"
[ ! -e /opt/manage-agent/manage-agent ] && ok "未留下半安装状态" || fail "残留二进制未清理"

if [ "$FAILURES" -gt 0 ]; then
    echo "== E2E 失败：$FAILURES 项 =="
    exit 1
fi
echo "== install-agent E2E 全部通过 =="
