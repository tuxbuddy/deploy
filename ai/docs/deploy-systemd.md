# systemd 裸机部署（ai-service）

## 安装

```bash
# 在 ai-service 仓构建产物后，于本仓执行
(cd ../../ai-service && make build)
mkdir -p bin && cp ../../ai-service/bin/ai-service bin/
sudo bash scripts/install-service.sh
# 或从发布 URL 安装：
# sudo DOWNLOAD_URL=https://.../ai-service-linux-amd64 SHA256=<sum> bash scripts/install-service.sh
```

脚本完成：创建 `ai` 系统用户 → 安装二进制到 `/usr/local/bin` → 渲染 systemd 单元
→ `systemctl enable ai-service`。

## 配置

环境文件 `/etc/ai-service/ai-service.env`（Key=Value 形式），至少：

```ini
SERVER_MODE=release
AUTH_JWT_SECRET=<openssl rand -hex 32>
LLM_API_KEY=sk-xxx
# 可选：CONFIG_PATH=/etc/ai-service/ai-service.yaml（YAML 底本，env 优先）
```

## 运行

```bash
sudo systemctl enable --now ai-service
curl http://127.0.0.1:18000/api/v2/ai/health
journalctl -u ai-service -f
```

## 安全加固

单元默认启用：`NoNewPrivileges`、`ProtectSystem=strict`、`ProtectHome`，
仅 `/var/lib/ai-service` 可写。SSE 长流不受写超时限制，优雅关停预算 30s。

## 升级

替换二进制后 `systemctl restart ai-service`；升级前先停服备份
`/var/lib/ai-service/ai-service.db`（`AI_SQLITE_PATH=/var/lib/ai-service/ai-service.db bash scripts/backup.sh`）。
