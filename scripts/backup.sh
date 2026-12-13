#!/usr/bin/env bash
# manage compose 部署一键备份。
# 用法：./scripts/backup.sh [备份目录]        # 默认 <仓库根>/backups
#
# 内容：
#   1. manage-data 卷（SQLite + 物料 + 发布树）整体打包
#   2. mysql profile 运行中时追加 mysqldump
#   3. ClickHouse 指标不备份（可由 agent 重新上报重建）
#
# 恢复用 scripts/restore.sh（文档说明见 docs/deploy-docker.md 第 7 节）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE="docker compose -f $ROOT/docker/compose.yaml"
# 卷名 = <compose 项目名>_manage-data；默认项目名固定 manage（compose.yaml 的 name:）。
# 自定义项目名（-p）部署时传 COMPOSE_PROJECT=<项目名> MANAGE_DATA_VOLUME=<项目名>_manage-data
[ -n "${COMPOSE_PROJECT:-}" ] && COMPOSE="$COMPOSE -p $COMPOSE_PROJECT"
DATA_VOLUME="${MANAGE_DATA_VOLUME:-manage_manage-data}"
OUT="${1:-$ROOT/backups}"
STAMP="$(date +%F-%H%M%S)"
mkdir -p "$OUT"

echo "==> 备份 $DATA_VOLUME 卷"
docker run --rm -v "$DATA_VOLUME":/data:ro -v "$OUT":/backup alpine \
    tar czf "/backup/manage-data-$STAMP.tgz" -C /data .

RUNNING="$($COMPOSE ps --quiet --status running mysql 2>/dev/null || true)"
if [ -n "$RUNNING" ]; then
    echo "==> 备份 MySQL"
    # 变量由容器内 sh 展开，主机侧不展开
    # shellcheck disable=SC2016
    $COMPOSE exec -T mysql sh -c 'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --databases manage' \
        | gzip > "$OUT/mysql-$STAMP.sql.gz"
fi

echo "完成："
for f in "$OUT/manage-data-$STAMP.tgz" "$OUT/mysql-$STAMP.sql.gz"; do
    # 显式 if：缺 mysql 备份时不能因 set -e 中断（备份 tar 已成功）
    if [ -f "$f" ]; then du -h "$f"; fi
done
