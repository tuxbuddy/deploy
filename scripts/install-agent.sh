#!/usr/bin/env bash
# 受管节点一键安装 manage-agent（HTTP 控制面模式）。
# 在受管节点上执行：
#   sudo CONTROL_PLANE_URL=https://manage.example.com:18080 \
#        REGISTER_TOKEN=<AGENT_REGISTER_TOKEN> \
#        ./install-agent.sh [二进制文件路径]
#
# 二进制来源（三选一）：
#   1. 位置参数传入本地已构建的二进制（scp 过来）
#   2. 环境变量 DOWNLOAD_URL 提供下载地址（可选 SHA256=... 校验下载完整性）
#   3. 自行 make STATIC=1 构建（见 docs/agent-install.md）
set -euo pipefail

DEST_DIR=/opt/manage-agent
BIN="${1:-}"
CONTROL_PLANE_URL="${CONTROL_PLANE_URL:?需要 CONTROL_PLANE_URL，如 https://manage.example.com:18080}"
REGISTER_TOKEN="${REGISTER_TOKEN:-}"

[ "$(id -u)" = 0 ] || { echo "请用 root/sudo 执行" >&2; exit 1; }

mkdir -p "$DEST_DIR/data" "$DEST_DIR/plugin-conf" /etc/systemd/system

# 1) 安装二进制
if [ -n "$BIN" ]; then
    install -m 0755 "$BIN" "$DEST_DIR/manage-agent"
elif [ -n "${DOWNLOAD_URL:-}" ]; then
    curl -fsSL "$DOWNLOAD_URL" -o "$DEST_DIR/manage-agent"
    if [ -n "${SHA256:-}" ]; then
        echo "${SHA256}  $DEST_DIR/manage-agent" | sha256sum -c - >/dev/null \
            || { echo "sha256 校验失败，已中止安装（二进制与 SHA256 不符）" >&2; rm -f "$DEST_DIR/manage-agent"; exit 1; }
    fi
    chmod 0755 "$DEST_DIR/manage-agent"
else
    echo "未提供二进制：传位置参数或设置 DOWNLOAD_URL" >&2
    exit 1
fi

# 2) 写配置（HTTP 控制面模式；旧 TCP 模式见 docs/agent-install.md）
CAT_CA=""
if [ -n "${CA_FILE:-}" ]; then CAT_CA="  ca_file: \"$CA_FILE\""; fi

cat > "$DEST_DIR/config.yaml" <<EOF
data_dir: $DEST_DIR/data
plugins_conf_dir: $DEST_DIR/plugin-conf
heartbeat_interval_sec: 60

control_plane:
  enabled: true
  base_url: "$CONTROL_PLANE_URL"
  register_token: "$REGISTER_TOKEN"
  insecure_skip_verify: ${INSECURE_SKIP_VERIFY:-false}
$CAT_CA
  apply_repositories: true
  execute_commands: ${EXECUTE_COMMANDS:-false}      # 默认 false；单机面板安装脚本传 true
  enable_terminal: ${EXECUTE_TERMINAL:-false}      # 远程终端（会话式 shell）；需 execute_commands 同时为 true
  command_poll_interval_sec: 5
  command_workers: 2

  # 运维任务通道（控制台「运维任务」）：默认关闭，安装时用环境变量开启。
  # 升级/重启/包安装需要同时打开对应 allow_* 开关（默认全部关闭，避免误操作宿主机）。
  enable_ops: ${ENABLE_OPS:-false}
  ops_poll_interval_sec: 10
  allow_upgrade: false
  allow_restart: false
  allow_package_install: false
  allow_plugin_management: ${ALLOW_PLUGIN_MANAGEMENT:-false}
  plugin_socket: "$DEST_DIR/var/chan.sock"
  enable_metrics: true
  enable_inventory: ${ENABLE_INVENTORY:-false}
EOF

# 3) systemd
cat > /etc/systemd/system/manage-agent.service <<'EOF'
[Unit]
Description=Manage Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/manage-agent/manage-agent -config /opt/manage-agent/config.yaml
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now manage-agent
sleep 2
systemctl --no-pager -l status manage-agent | head -15
echo "安装完成。请在控制台 项目 -> 实例/Agent 列表 确认节点已注册。"
