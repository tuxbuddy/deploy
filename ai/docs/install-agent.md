# ai-agent 安装（终端 TUI Agent）

## 系统要求

Linux amd64 / arm64：Ubuntu 22.04/24.04、Debian 12/13、Rocky 9、CentOS Stream、OpenCloudOS。

## 安装

```bash
# 方式一：从本仓脚本（需先在 ai-agent 仓 make build 出 bin/ai-agent）
(cd ../../ai-agent && make build)
mkdir -p bin && cp ../../ai-agent/bin/ai-agent bin/
sudo bash scripts/install-agent.sh

# 方式二：从发布 URL（含 SHA256 校验）
sudo DOWNLOAD_URL=https://github.com/tuxbuddy/ai-agent/releases/download/vX/ai-agent-linux-amd64 \
     SHA256=<checksum> \
     bash scripts/install-agent.sh
```

安装布局（与 deb/rpm 包一致）：

```
/usr/bin/ai-agent
/usr/share/ai_agent/config.json.template
/usr/share/ai_agent/subagents.json.template
/usr/share/ai_agent/skills/...
```

## 初始化与配置

以**使用者身份**（非 root）首次运行：

```bash
ai-agent
```

首次运行在 `~/.ai_agent/` 初始化用户配置。编辑 `~/.ai_agent/config.json`：

- `api_key` 支持 `${VAR}` 环境变量插值（未设置的变量保持字面量）
- 上游为 OpenAI 兼容服务
- 技能目录 `~/.ai_agent/skills/`（Markdown + 可执行脚本），`type: always` 的技能自动注入系统提示

## 沙箱说明

命令执行默认走沙箱后端探测：bubblewrap → landlock/seccomp 回退。
发行族（apt/dnf/yum）按 `/etc/os-release` 自动识别，系统提示与包管理指引随之切换。
