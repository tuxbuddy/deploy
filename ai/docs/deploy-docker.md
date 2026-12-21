# Docker Compose 部署

## 前置

- Docker 24+ 与 compose v2 插件
- 镜像三选一：`scripts/build-images.sh` 本机构建 / `--multi-arch` 推送 registry / 直接拉取 ghcr.io/tuxbuddy/ai-service

## 步骤

```bash
cd docker
cp .env.example .env
vim .env          # 必填：AUTH_JWT_SECRET / LLM_API_KEY / DIAGLITE_API_TOKEN / MYSQL_ROOT_PASSWORD
docker compose up -d
```

服务端口：

| 服务 | 端口 | 说明 |
|---|---|---|
| site（nginx） | 8080 | 产品站；`/api/*` 反代 ai-service，`/v1/*` 反代 diaglite |
| ai-service | 18000 | 对话与工具编排 API |
| diaglite | 8787 | 诊断任务网关（DIAGLITE_API_TOKEN 鉴权） |

## Profile

```bash
docker compose --profile mysql up -d   # MySQL 替代 SQLite（.env 配 DB_*）
docker compose --profile redis up -d   # 启用 Redis
docker compose --profile diag up -d    # diagagent 多轮诊断 :8788
```

## 验证

```bash
curl http://127.0.0.1:18000/api/v2/ai/health
curl -H "Authorization: Bearer $DIAGLITE_API_TOKEN" http://127.0.0.1:8787/v1/tasks
open http://127.0.0.1:8080
```

## 升级与回滚

```bash
docker compose pull
# 在维护窗口执行，先停写再备份。备份失败时先恢复旧版本，暂停升级。
docker compose stop ai-service diaglite
(cd .. && bash scripts/backup.sh) && docker compose up -d
```
