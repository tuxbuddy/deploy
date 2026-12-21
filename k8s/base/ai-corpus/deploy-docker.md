# Docker Compose 部署

> Kubernetes 部署见 [deploy-k8s.md](deploy-k8s.md)（Helm，组件开关与本文的 compose profile 一一对应）。

## 前置要求

- Docker 24+ 与 compose v2 插件
- 四个仓库在同一父目录（compose 从兄弟目录构建镜像），或使用已推送的镜像

## 1. 准备

```bash
git clone https://github.com/tuxbuddy/deploy.git
git clone https://github.com/tuxbuddy/manage-service.git
git clone https://github.com/tuxbuddy/manage-frontend.git

cd deploy
cp docker/.env.example docker/.env
```

至少填写三个必填项：

```bash
openssl rand -hex 32   # 结果填入 AUTH_JWT_SECRET
# ADMIN_INITIAL_PASSWORD、AGENT_REGISTER_TOKEN 自行设定
```

## 2. 构建并启动

```bash
./scripts/build-images.sh        # 或 cd docker && docker compose build
cd docker
docker compose up -d
docker compose ps
curl -s http://127.0.0.1:18080/health
```

arm64 服务器集群需要双架构镜像时：`./scripts/build-images.sh --push --multi-arch`（amd64+arm64，构建参数会注入 git 版本号）。

浏览器打开 `http://<主机>/` → 自动跳转 `/#/manage/workbench`，用 `admin` / `ADMIN_INITIAL_PASSWORD` 登录。**首次登录后请立即改密**（右上角 → 改密）。

## 3. 可选组件

```bash
# MySQL 替代 SQLite
vim .env    # 打开 DB_* 注释并设置 MYSQL_ROOT_PASSWORD
docker compose --profile mysql up -d

# ClickHouse 指标库
vim .env    # CLICKHOUSE_URL=http://clickhouse:8123
docker compose --profile clickhouse up -d
```

## 4. 远程发布节点（repository-node）

单机部署不需要；需要把某个软件仓库发布到远端机器时使用：

```bash
# 管理节点：构造一次静态构建
cd ../../manage-service && make build-repository-node   # 产物 bin/repository-node

# 控制台或 API：为项目创建 enrollment，得到一次性 token
# 远端节点：
sudo ./repository-node -service-url https://manage.example.com:18080 \
    -enroll-token <一次性token> -root /srv/repository-node
# token 交换成功后凭据持久化到 <root>/repository-node-state.json，重启自动复用
```

详见 [architecture.md](architecture.md) 数据流一节与 manage-service `deploy/compose.yaml`（service + 被动模式 node 的最小组合）。

## 5. Agent 接入

见 [agent-install.md](agent-install.md)。内网直连时 Agent 的 `control_plane.base_url` 填 `http://<主机>:18080`；走 Nginx 80 端口亦可（同源反代 `/api`）。

## 6. 升级

```bash
cd ../../manage-service && git pull
cd ../../manage-frontend && git pull
cd ../../manage
./scripts/build-images.sh
cd docker                     # 回到 compose 所在目录（.env 也在那里）
docker compose up -d          # 滚动重建；数据库 schema 启动时自动迁移
```

## 7. 备份与恢复

```bash
# 一键备份（manage-data 卷整体 + mysql profile 运行中时追加 mysqldump）
./scripts/backup.sh              # 产物在 <仓库根>/backups/

# 或手工备份（SQLite + 发布树 + 物料）；compose 项目名固定为 manage（docker/compose.yaml 的 name: 字段）
docker run --rm -v manage_manage-data:/data -v "$PWD":/backup alpine \
    tar czf /backup/manage-data-$(date +%F).tgz -C /data .

# 恢复
docker compose down
docker run --rm -v manage_manage-data:/data -v "$PWD":/backup alpine \
    sh -c "rm -rf /data/* && tar xzf /backup/manage-data-YYYY-MM-DD.tgz -C /data"
docker compose up -d
```

MySQL/ClickHouse 卷同理（`manage_mysql-data`、`manage_clickhouse-data`）。

## 常见问题

- **80 端口被占**：`.env` 改 `CONSOLE_PORT=8080`。
- **`AGENT_REGISTER_TOKEN` 泄露**：控制台用户管理页可换发一次性注册令牌并关闭共享令牌（`AGENT_REGISTER_TOKEN` 置空 + release 模式会拒绝启动，需先关闭共享令牌校验策略，见 [config.md](config.md)）。
- **上传 413**：Nginx `client_max_body_size` 已按 2 GiB 物料上限配置；如经外部 LB 需同步调整。
