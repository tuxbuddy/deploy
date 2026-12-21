# Kubernetes / Helm 部署

## 安装

```bash
./scripts/sync-k8s-configs.sh      # 同步配置与站点副本进 chart files/
helm install ai k8s/ai \
  --set secrets.authJwtSecret=$(openssl rand -hex 32) \
  --set secrets.llmApiKey=sk-xxx \
  --set secrets.diagliteApiToken=$(openssl rand -hex 16) \
  --set ingress.host=ai.example.com \
  --set ingress.tls.enabled=true --set ingress.tls.secretName=ai-tls
```

密钥缺失时 helm 会以中文报错拒绝渲染（fail-fast）；也可用
`--set existingSecret=my-secret` 引用外部 Secret（键：`authJwtSecret` /
`llmApiKey` / `diagliteApiToken`）。

## 组件拓扑

| 资源 | 说明 |
|---|---|
| Deployment `*-service` | ai-service :18000；SQLite 单写者 → 固定 1 副本 + Recreate（换 MySQL 后可放开） |
| Deployment `*-diaglite` | 诊断网关 :8787（同一镜像，command 切换） |
| Deployment `*-site` | 产品站 nginx（静态文件来自 chart ConfigMap） |
| Ingress | `/` → 产品站；`/api/` → ai-service；`/v1/` → diaglite（SSE 缓冲已关） |
| PVC | 数据持久化；`helm.sh/resource-policy: keep`，卸载不删数据 |

## 可选依赖

```bash
--set mysql.enabled=true --set secrets.mysqlRootPassword=x --set secrets.mysqlPassword=y
--set redis.enabled=true  --set secrets.redisPassword=z
```

## 升级

```bash
./scripts/sync-k8s-configs.sh
helm upgrade ai k8s/ai <同安装参数>
```


## 持久化与升级

默认分别给 ai-service 和 diaglite 创建独立 PVC，容量由 `persistence.size` 和 `persistence.diagliteSize` 设置。沿用原 Helm release、命名空间和 StorageClass。新卷不会自动迁入原容器可写层中的任务库，升级前先停写并导出历史数据。核对旧库和新库后再切换，保留可回退副本。显式关闭持久化时两个数据库均使用临时卷。
