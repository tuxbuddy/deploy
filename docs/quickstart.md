# 10 分钟快速开始

目标：从零到「控制台可登录、Agent 在线、命令下发闭环」。以 Docker Compose 路线为例（Helm 路线见 [Kubernetes 部署](deploy-k8s.md)）。

> **单机面板一键部署**：准备二进制/前端产物后，在单台 Linux 主机执行
> `sudo bash scripts/install-panel.sh --mode systemd`（或 `--mode docker`），
> 自动完成面板安装、默认项目创建与本机 agent 接入；详见 [单机面板部署](deploy-panel.md)。

## 0-2 分钟：准备

```bash
git clone https://github.com/tuxbuddy/deploy.git
git clone https://github.com/tuxbuddy/manage-service.git
git clone https://github.com/tuxbuddy/manage-frontend.git
git clone https://github.com/tuxbuddy/manage-agent.git
git clone https://github.com/tuxbuddy/ai-service.git
# 五个仓库放在同一父目录。前端使用 Node.js 22.24 和 npm。

cd deploy
./scripts/build-images.sh          # 构建控制面、控制台和主机 Agent
cd docker
cp .env.example .env
```

填写三个必填项（release 模式强制校验，缺一不可）：

```bash
openssl rand -hex 32        # → AUTH_JWT_SECRET
# ADMIN_INITIAL_PASSWORD、AGENT_REGISTER_TOKEN 自行设定
```

## 2-3 分钟：启动并登录

```bash
docker compose build ai-service    # 已有可用镜像时可以跳过
docker compose up -d
curl -s http://127.0.0.1:18080/health     # {"code":0,...} 即正常
```

浏览器打开 `http://<主机>/` → 自动跳转 `/#/manage/workbench`，用 `admin` / `ADMIN_INITIAL_PASSWORD` 登录。**首次登录后立即改密**（右上角 → 改密）。

![控制台登录](./images/login.png)

## 4-6 分钟：接入一台受管节点

把二进制与安装脚本拷到任一 Linux 主机（OpenCloudOS / CentOS / Ubuntu / Debian 均可）：

```bash
scp bin/manage-agent scripts/install-agent.sh node:/tmp/
ssh node
sudo CONTROL_PLANE_URL=http://<控制台主机> \
     REGISTER_TOKEN=<你的 AGENT_REGISTER_TOKEN> \
     ./install-agent.sh ./manage-agent
```

验证：控制台 项目 → 实例列表 出现该节点且在线（默认离线阈值 180s）。

![实例与集群](./images/instances.png)

## 7-8 分钟：建项目、确认资产

1. 控制台新建项目（创建者自动为项目 admin）；
2. 在 Agent/实例列表把节点指派到该项目；
3. 实例详情页确认软件清单与指标曲线开始出现（指标默认 60s 上报）。

## 9-10 分钟：命令下发闭环

项目内 → 命令助手：内置命令「主机信息」→ 选目标主机 → 执行；执行记录应返回 exit code 0 与输出。至此部署、注册、观测、下发四条链路全部打通。

![命令助手](./images/commands.png)

## 第一次诊断（可选演示，约 10 分钟）

部署完成后可以在隔离示例里走完第一条完整诊断链路：告警 → 同一资源的证据 →
显式创建验证 → 撤除示例限制 → 前后对比。场景是 **容器 CPU 配额限流而主机整体
空闲**（稳定故障编号 `cgroup-cpu-throttling`），解释的正是「服务很慢，CPU 使用率
却不高」。

```bash
FIRST_DIAG_ADMIN_PASSWORD=<你的 ADMIN_INITIAL_PASSWORD> \
  bash scripts/e2e/first-diagnosis.sh up        # 创建示例项目与 4 个演示节点
bash scripts/e2e/first-diagnosis.sh status      # 查看阶段与控制台入口
```

- 演示数据为**标明来源的脱敏回放**（未启用 AI、非现场实测），只写入独立示例
  项目 `first-diagnosis-demo`，不修改已有规则或纳管节点。
- `first-diagnosis.sh lift` 撤除示例限制（A 节点切到健康回放）；
  `first-diagnosis.sh verify` 自动核对四组结论（改善 / 不变 / 缺测 / 告警恢复但
  验证不成立）；`first-diagnosis.sh down` 停止并清理全部示例资源。
- 分步操作、判读方法与清理见 [用户指南 → 第一次诊断](../website/docs/user-guide/first-diagnosis.md)。

## 之后

- 可选组件（MySQL / ClickHouse）：`docker compose --profile mysql up -d`
- 建私有软件仓库：[用户指南 → 软件仓库](../website/docs/user-guide/repositories.md)
- 生产建议：[Kubernetes 部署](deploy-k8s.md) 与 [排障手册](runbook.md)
