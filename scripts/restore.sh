#!/usr/bin/env bash
# manage compose 部署一键恢复（backup.sh 的逆操作）。
# 用法：./scripts/restore.sh <备份目录> [时间戳] [--yes]
#   备份目录  backup.sh 的输出目录（默认 <仓库根>/backups）
#   时间戳    缺省自动取目录里最新的 manage-data-*.tgz
#   --yes     跳过交互确认（CI / 脚本化场景必须带，非 tty 无确认直接拒绝）
#
# 步骤（与 docs/deploy-docker.md 第 7 节保持单一真相源：文档引用本脚本）：
#   1. 停 manage-service（释放 SQLite / 数据卷写者）
#   2. manage-data 卷解包覆盖（还原 SQLite + 物料 + 发布树）
#   3. 备份里有 mysql-*.sql.gz 且 mysql 容器在跑时：重建 manage 库并导入 dump
#   4. docker compose up -d 拉起，等待 /health 恢复
#
# 已知取舍：ClickHouse 指标不在备份内，恢复后为空库；agent 会重新上报重建，
# 重建窗口约等于指标保留时长内的上报频率（见 backup.sh 头注释）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# ENV_FILE：技术栈用自定义 env 文件拉起时（如 CI），恢复必须传同一份，
# 否则 up -d 会把 DB_* 等变量落回 compose 默认值（例如 mysql 变体退回 SQLite）
COMPOSE="docker compose -f $ROOT/docker/compose.yaml"
[ -n "${ENV_FILE:-}" ] && COMPOSE="$COMPOSE --env-file $ENV_FILE"
# COMPOSE_PROJECT / MANAGE_DATA_VOLUME / ENV_FILE：非默认项目名部署（如 CI 隔离
# 演练）时三个一起传，保证 stop/up 与 mysql 探测都落在同一套栈上
[ -n "${COMPOSE_PROJECT:-}" ] && COMPOSE="$COMPOSE -p $COMPOSE_PROJECT"
# 卷名与 backup.sh 同规则：<compose 项目名>_manage-data，自定义项目名时传同名变量
DATA_VOLUME="${MANAGE_DATA_VOLUME:-manage_manage-data}"
SERVICE_PORT_HOST="${SERVICE_PORT:-18080}"

usage() { echo "用法：$0 <备份目录> [时间戳] [--yes]" >&2; exit 2; }

[ $# -ge 1 ] || usage
BACKUP_DIR="$1"; shift
STAMP=""
YES=0
for arg in "$@"; do
    case "$arg" in
        --yes) YES=1 ;;
        *) STAMP="$arg" ;;
    esac
done

[ -d "$BACKUP_DIR" ] || { echo "备份目录不存在：$BACKUP_DIR" >&2; exit 1; }

# 破坏性操作守卫：非交互必须显式 --yes（放最前，拒绝路径不留任何 stdout 输出）
if [ "$YES" != 1 ] && [ ! -t 0 ]; then
    echo "非交互环境拒绝执行：覆盖恢复请显式加 --yes" >&2
    exit 1
fi

# 定位 manage-data 卷备份；未指定时间戳时取最新
if [ -n "$STAMP" ]; then
    DATA_TGZ="$BACKUP_DIR/manage-data-$STAMP.tgz"
    [ -f "$DATA_TGZ" ] || { echo "备份文件不存在：$DATA_TGZ" >&2; exit 1; }
else
    # shellcheck disable=SC2012
    DATA_TGZ="$(ls -t "$BACKUP_DIR"/manage-data-*.tgz 2>/dev/null | head -1 || true)"
    [ -n "$DATA_TGZ" ] || { echo "目录里没有 manage-data-*.tgz：$BACKUP_DIR" >&2; exit 1; }
    STAMP="$(basename "$DATA_TGZ")"
    STAMP="${STAMP#manage-data-}"; STAMP="${STAMP%.tgz}"
fi
MYSQL_DUMP="$BACKUP_DIR/mysql-$STAMP.sql.gz"
# mysql dump 是可选产物（mysql profile 未启用时没有）
[ -f "$MYSQL_DUMP" ] || MYSQL_DUMP=""

echo "==> 恢复对象：$DATA_TGZ${MYSQL_DUMP:+（含 MySQL dump）}"

# 交互终端下的最终确认（非交互已在前面被 --yes 守卫拦截）
if [ "$YES" != 1 ]; then
    printf '覆盖恢复会清空现有数据卷（%s），继续？[y/N] ' "$DATA_VOLUME"
    read -r ANSWER
    [ "$ANSWER" = "y" ] || { echo "已取消" >&2; exit 1; }
fi

wait_healthy() {
    local _i
    for _i in $(seq 1 60); do
        if curl -fsS "http://127.0.0.1:$SERVICE_PORT_HOST/health" >/dev/null 2>&1; then
            echo "==> /health 正常"
            return 0
        fi
        sleep 2
    done
    echo "恢复后 120s 内 /health 未就绪" >&2
    return 1
}

echo "==> 停 manage-service"
$COMPOSE stop manage-service

echo "==> 还原 $DATA_VOLUME 卷"
docker run --rm -v "$DATA_VOLUME":/data -v "$BACKUP_DIR":/backup:ro alpine \
    sh -c "rm -rf /data/* && tar xzf '/backup/$(basename "$DATA_TGZ")' -C /data"

if [ -n "$MYSQL_DUMP" ]; then
    RUNNING="$($COMPOSE ps --quiet --status running mysql 2>/dev/null || true)"
    if [ -n "$RUNNING" ]; then
        echo "==> 还原 MySQL（重建 manage 库后导入 dump）"
        # 两步分开：先重建库再导 dump。合并成一条管道时第一条 mysql -e 可能
        # 提前吞掉 stdin 缓冲，dump 会被截断。变量由容器内 sh 展开，主机侧不展开；
        # 单引号必须保留（SC2016 有意为之），禁用注解紧邻命令行以兼容旧版 shellcheck
        # shellcheck disable=SC2016
        $COMPOSE exec -T mysql sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS manage; CREATE DATABASE manage;"'
        # shellcheck disable=SC2016
        gunzip -c "$MYSQL_DUMP" | $COMPOSE exec -T mysql sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" manage'
    else
        echo "==> 跳过 MySQL 还原（mysql 容器未运行）；dump 保留在 $MYSQL_DUMP" >&2
    fi
fi

echo "==> 重新拉起"
$COMPOSE up -d
wait_healthy

echo "恢复完成（时间戳 ${STAMP}）"
