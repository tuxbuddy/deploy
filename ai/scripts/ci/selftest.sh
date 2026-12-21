#!/usr/bin/env bash
# 脚本自测：语法检查 + 权限 + 基本错误路径。CI 与本机均可跑。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

fail=0

echo "==> bash -n 语法检查"
for f in scripts/*.sh scripts/ci/*.sh; do
  [ -e "$f" ] || continue
  if bash -n "$f"; then
    echo "  ok   $f"
  else
    echo "  FAIL $f"
    fail=1
  fi
done

echo "==> 可执行权限"
for f in scripts/*.sh scripts/ci/*.sh; do
  [ -e "$f" ] || continue
  if [ -x "$f" ]; then
    echo "  ok   $f"
  else
    echo "  FAIL ${f}（缺 +x）"
    fail=1
  fi
done

echo "==> install 脚本错误路径（非 root 应拒绝）"
if bash scripts/install-agent.sh </dev/null >/dev/null 2>&1; then
  echo "  FAIL install-agent.sh 非 root 未拒绝"
  fail=1
else
  echo "  ok   install-agent.sh 非 root 拒绝"
fi

echo "==> compose / chart 静态存在性"
for f in docker/compose.yaml docker/.env.example docker/nginx/ai-console.conf \
         k8s/ai/Chart.yaml k8s/ai/values.yaml site/index.html; do
  if [ -e "$f" ]; then
    echo "  ok   $f"
  else
    echo "  FAIL 缺少 $f"
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "SELFTEST FAILED"
  exit 1
fi
echo "SELFTEST OK"
