# systemd 单机部署（源码构建）

适合不使用 Docker 的内网环境。以 x86_64 为例（arm64 加 `GOARCH=arm64`）。

## 1. 构建 manage-service

```bash
sudo useradd -r -s /usr/sbin/nologin manage-service
sudo mkdir -p /var/lib/manage-service /var/log/manage-service /etc/manage-service
sudo chown -R manage-service: /var/lib/manage-service /var/log/manage-service

git clone https://github.com/tuxbuddy/manage-service.git
cd manage-service
make build          # 产物 bin/server

sudo install -m 0755 bin/server /usr/local/bin/manage-service
```

## 2. 环境文件与配置

`/etc/manage-service/manage-service.env`（root:root 0600）：

```ini
SERVER_MODE=release
SERVER_PORT=18080
DB_DRIVER=sqlite
DB_NAME=/var/lib/manage-service/app.db
ARTIFACT_ROOT=/var/lib/manage-service/artifacts
REPOSITORY_PUBLISH_ROOT=/var/lib/manage-service/publish
AI_ATTACHMENT_DIR=/var/lib/manage-service/ai-attachments
AUTH_JWT_SECRET=<openssl rand -hex 32>
ADMIN_INITIAL_PASSWORD=<强密码>
AGENT_REGISTER_TOKEN=<随机串>
# 可选：旧 agent TCP 兼容 / 旧 tRPC / ClickHouse
# AGENT_TCP_LISTEN_ADDR=:8989
# LEGACY_TRPC_LISTEN_ADDR=:8990
# CLICKHOUSE_URL=http://127.0.0.1:8123
```

或使用 YAML：拷贝本仓库 `configs/manage-service.yaml` 到 `/etc/manage-service/config.yaml` 并设 `CONFIG_PATH`。

## 3. 安装单元

```bash
sudo cp systemd/manage-service.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now manage-service
curl -s http://127.0.0.1:18080/health
```

单元已内置加固（`ProtectSystem=strict` 等），可写路径通过 `ReadWritePaths` 放开 `/var/lib/manage-service` 与 `/var/log/manage-service`。

## 4. 控制台（Nginx 托管静态资源）

```bash
git clone https://github.com/tuxbuddy/manage-frontend.git
cd manage-frontend && npm ci && npm run build   # 产物 dist/
sudo mkdir -p /usr/share/manage-console
sudo cp -r dist/* /usr/share/manage-console/

# 用本仓库 nginx/manage-console.conf，改两处：
#   root /usr/share/manage-console;
#   upstream manage_service 的 server 地址（manage-service:18080 → 127.0.0.1:18080；
#   各 location 的 proxy_pass 走上游名，改这一处即可）
sudo cp nginx/manage-console.conf /etc/nginx/nginx.conf   # 或并入 conf.d（去掉 user/pid/events/http 外壳）
sudo nginx -t && sudo systemctl reload nginx
```

## 5. 日志与排障

```bash
journalctl -u manage-service -f
# 健康检查（免认证）：/health /ready /live /metrics /version
```

## 6. 升级

```bash
cd manage-service && git pull && make build
sudo systemctl stop manage-service
sudo install -m 0755 bin/server /usr/local/bin/manage-service
sudo systemctl start manage-service     # schema 自动迁移
```

回滚：恢复旧二进制并重启（降级前建议先备份数据库，见 [deploy-docker.md](deploy-docker.md) 备份一节，SQLite 直接复制 app.db）。
