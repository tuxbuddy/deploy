# Agent 安装（受管节点）

`manage-agent` 的运行时标识与旧版 manage-agent 完全一致（二进制 `manage-agent`、目录 `/opt/manage-agent`、单元 `manage-agent.service`），可以**原地替换升级**，也兼容旧控制面的 TCP 模式。

## 支持的发行版

| 家族 | 版本 | 说明 |
| --- | --- | --- |
| OpenCloudOS / CentOS Stream | 9 / 10（CentOS 7 受管节点 best-effort） | dnf/yum；cgroup v1/v2 均可 |
| Ubuntu | 24.04 / 26.04 | dpkg/apt 采集；bash 优先脚本执行 |
| Debian | 12 / 13 | 同上 |
| 架构 | amd64 / arm64 | `STATIC=1` 可静态构建 |

## 1. 构建/获取二进制

```bash
# 仓库内构建（Linux 上）
cd manage-agent
make build STATIC=1        # 产物 bin/manage-agent；STATIC=1 免依赖部署
```

容器内交叉验证见 manage-agent 仓库 `scripts/`。

## 2. 一键安装（HTTP 控制面模式，推荐）

把二进制与 [scripts/install-agent.sh](https://github.com/tuxbuddy/manage/blob/main/scripts/install-agent.sh) 拷到受管节点：

```bash
sudo CONTROL_PLANE_URL=https://manage.example.com:18080 \
     REGISTER_TOKEN=<AGENT_REGISTER_TOKEN 或一次性注册令牌> \
     ./install-agent.sh ./manage-agent

# 也可直接给下载地址，并可选用 SHA256 校验完整性：
sudo CONTROL_PLANE_URL=... REGISTER_TOKEN=... \
     DOWNLOAD_URL=https://files.example.com/manage-agent \
     SHA256=<下载地址的 sha256> \
     ./install-agent.sh
```

安装脚本完成：安装二进制 → 写 `/opt/manage-agent/config.yaml`（`control_plane.enabled: true`）→ 装 systemd 单元并启动。

## 3. HTTP 模式配置项

`/opt/manage-agent/config.yaml` 的 `control_plane` 段：

| 字段 | 说明 |
| --- | --- |
| `enabled` | `true` 走 HTTP 直连 manage-service（**不建**旧 TCP 连接；插件、指标、运维任务、物料均可用） |
| `base_url` | 控制面地址（18080 或 Nginx 同源入口） |
| `register_token` | 共享注册令牌或一次性令牌 |
 | `ca_file` / `client_cert_file` / `client_key_file` | TLS/mTLS；注册成功后服务端签发的客户端证书自动落盘 `<data_dir>/client.crt\|key` |
| `insecure_skip_verify` | 自签证书调试用 |
| `apply_repositories` | 应用控制台下发的 yum/apt 源配置（仅允许写 yum.repos.d、pki、sources.list.d、keyrings，命令白名单校验） |
| `execute_commands` | 是否执行控制台自定义命令（默认 false，按需打开） |
| `command_poll_interval_sec` / `command_workers` | 命令轮询 |
| `enable_terminal` | 远程终端（会话式 shell）；需 `execute_commands` 同时为 true，默认 false |
| `terminal_poll_interval_ms` | 活跃会话时的输入/输出轮询间隔（缺省 300，最小 100） |
| `terminal_idle_poll_interval_ms` | 无活跃会话时的空闲轮询间隔（v0.4.x 起缺省 2000；显式 0 = 跟随上一项，旧行为） |
| `terminal_long_poll` | 服务端开启 `TERMINAL_LONG_POLL_ENABLED` 时一并开启：拉取挂起等待新工作（≤20s） |
| `terminal_poll_interval_ms` | 终端输入/输出轮询周期毫秒（缺省 300，最小 100） |

## 4. 旧 TCP 模式（兼容存量 manage-agent）

存量 agent 无需升级，只要服务端开旧网关：

```yaml
gateway_addrs:
  - "manage.example.com:8989"    # 服务端 AGENT_TCP_LISTEN_ADDR=:8989
```

服务端需配 mTLS 签发（`AGENT_TLS_*` + `AGENT_MTLS_CA_FILE/_KEY_FILE`）。旧模式下插件数据（sysinfo/os-monitor 小包/大包帧）、restart/config 推拉、file_pull、artifact 上传、package_install 均已兼容，**新能力**（插件管理、插件数据直报）仅在 HTTP 模式可用。详见 [legacy-compat.md](legacy-compat.md)。

## 5. 插件

- 配置目录 `/opt/manage-agent/plugin-conf/`，YAML 定义（name/exec_path/enable/cron）。
- 内置：`sysinfo-collector`（硬件/包/服务采集）、`os-monitor`（CPU/内存/磁盘/网络指标）、`sample`（SDK 示例，`plugins/sdk` 为插件开发 SDK）。
- 控制台可远程执行 run/stop/enable/disable 与 安装/卸载（以物料分发，重启 agent 生效）。

## 6. 验证

```bash
systemctl status manage-agent
journalctl -u manage-agent -f
# 控制台：项目 → Agent 列表 出现节点、心跳时间刷新
```

排障：注册 401 → 检查令牌；证书错误 → 先 `insecure_skip_verify: true` 定位，再配 `ca_file`；cgroup 相关 → 确认 `/sys/fs/cgroup` 可写（容器内测试需特权）。
