#!/usr/bin/env bash
# 把 configs/ 与 site/index.html 同步进 Helm chart 的 files/（chart 用 .Files.Get 渲染）。
# kustomize/原生 manifests 无法引用 root 之外的文件，故以副本方式进 chart。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/k8s/ai/files"

mkdir -p "$DEST"
cp "$ROOT/configs/ai-service.yaml" "$DEST/ai-service.yaml"
cp "$ROOT/configs/diaglite.yaml" "$DEST/diaglite.yaml"
cp "$ROOT/site/index.html" "$DEST/site-index.html"
cp "$ROOT/site/assets/style.css" "$DEST/site-style.css"
cp "$ROOT/site/assets/app.js" "$DEST/site-app.js"

echo "k8s/ai/files 配置副本已更新（config 变更需重启 Pod 生效：helm upgrade 或 kubectl rollout restart）"
