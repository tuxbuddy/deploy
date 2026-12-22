#!/usr/bin/env bash
# 把仓库根的 configs/ 、nginx/ 与监控看板 docker/monitoring/dashboards/ 同步到
# Helm chart 的 k8s/manage/files/，并同步 Kustomize 和前端镜像使用的 Nginx 配置。
# chart 模板通过 .Files.Get 引用这些副本（nginx 上游服务名在模板里动态替换；
# Grafana 看板 JSON 唯一源在 docker/monitoring/dashboards/——跨目录挂载不可用故拷入）。
# 修改配置后、helm install/upgrade 前执行一次。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/k8s/manage/files"
mkdir -p "$DEST"
cp "$ROOT/configs/manage-service.yaml" "$DEST/manage-service.yaml"
cp "$ROOT/nginx/manage-console.conf"   "$DEST/manage-console.conf"
cp "$ROOT/nginx/manage-console.conf"   "$ROOT/k8s/base/manage-console.nginx.conf"
cp "$ROOT/nginx/manage-console.conf"   "$ROOT/frontend-context/nginx/manage-console.conf"
mkdir -p "$DEST/dashboards"
cp "$ROOT/docker/monitoring/dashboards/"*.json "$DEST/dashboards/"
echo "k8s/manage/files 配置副本已更新（config 变更需重启 Pod 生效：helm upgrade 或 kubectl rollout restart）"
