#!/usr/bin/env bash
# manage compose 部署一键备份。
# 用法：./scripts/backup.sh [备份目录]        # 默认 <仓库根>/backups
#
# 内容：
#   1. manage-data 卷（SQLite + 物料 + 发布树）整体打包
#   2. mysql profile 运行中时追加 mysqldump
#   3. ClickHouse 指标需要独立备份，重新上报仅产生新样本
#
# 产物纪律（issue #13：备份只写不验，现网 113MB 产物混入 218 字节 ls 输出后
# tar -xzf 直接失败，且 0 字节件照样留在交付目录）：
#   - 写后校验：归档 tar -tzf 全量列目录、mysql dump gzip -t；任一失败 → 删半成品
#     + 非零退出，绝不留下「看起来成功」的文件；
#   - temp+rename：先写 .partial 临时名，校验通过才 mv 到最终名（同目录原子改名）；
#   - stdout 纪律：stdout 只输出 manage-data 归档路径一行，进度/统计一律 stderr；
#   - 归档字节流只来自容器内 tar 自身（不经宿主机 stdout 重定向），任何混入的
#     杂讯（如误拼的 ls 输出）都会在写后校验处被拦下；
#   - 校验通过后写 <产物>.sha256 旁车，restore.sh 解包前核对。
#   - 注意（macOS bash 3.2）：$VAR 紧挨全角/中文字符会被吞进变量名触发
#     unbound variable，且 set -e + EXIT trap 下会以退出码 0 收场（看似成功）——
#     变量一律用 ${VAR} 花括号界定；shellcheck 看不见这类吞名。
#
# 恢复用 scripts/restore.sh（文档说明见 docs/deploy-docker.md 第 7 节）。
# 可选：设置 BACKUP_S3_TARGET（mc 的目标路径，如 myminio/tuxbuddy-backups/manage）
# 后，本地校验并发布完成再把本轮产物上传到 S3 兼容对象存储（MinIO 客户端 mc）。
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE=(docker compose -f "$ROOT/docker/compose.yaml")
[ -n "${ENV_FILE:-}" ] && COMPOSE+=(--env-file "$ENV_FILE")
# 卷名 = <compose 项目名>_manage-data；默认项目名固定 manage（compose.yaml 的 name:）。
# 自定义项目名（-p）部署时传 COMPOSE_PROJECT=<项目名> MANAGE_DATA_VOLUME=<项目名>_manage-data
[ -n "${COMPOSE_PROJECT:-}" ] && COMPOSE+=(-p "$COMPOSE_PROJECT")
DATA_VOLUME="${MANAGE_DATA_VOLUME:-manage_manage-data}"
OUT="${1:-$ROOT/backups}"
STAMP="$(date +%F-%H%M%S)"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
# Docker -v 会自动创建不存在的卷。卷名拼错时不要生成貌似有效的空备份。
docker volume inspect "$DATA_VOLUME" >/dev/null || {
    echo "备份源卷不存在或无法读取：$DATA_VOLUME" >&2
    exit 1
}

# 进度/统计一律 stderr：stdout 只留最终归档路径一行（stdout 纪律）
log() { echo "$*" >&2; }

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1"
    else
        echo "缺少 sha256sum/shasum，无法计算校验和" >&2
        return 1
    fi
}
# 开工前确认校验工具在场：缺工具宁可不备份，也不产出无法核验的链
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 \
    || { echo "缺少 sha256sum/shasum，无法生成 .sha256 旁车" >&2; exit 1; }

FINAL_TGZ="$OUT/manage-data-$STAMP.tgz"
TMP_TGZ="$OUT/.manage-data-$STAMP.tgz.partial"
FINAL_SQL="$OUT/mysql-$STAMP.sql.gz"
TMP_SQL="$OUT/.mysql-$STAMP.sql.gz.partial"
# 半成品清理：任何失败路径（含 set -e 中断）都不得留 .partial 及其旁车半成品；
# 改名之后临时名已不存在，rm -f 幂等
lock="$OUT/.manage-$STAMP.lock"
mkdir "$lock" || { echo "相同时间戳的备份正在写入" >&2; exit 1; }
trap 'rm -f "$TMP_TGZ" "$TMP_TGZ.sha256" "$TMP_TGZ.batch.sha256" "$TMP_SQL" "$TMP_SQL.sha256"; rmdir "$lock"' EXIT
for target in "$FINAL_TGZ" "$FINAL_TGZ.sha256" "$FINAL_TGZ.batch.sha256" "$FINAL_SQL" "$FINAL_SQL.sha256"; do
    [ ! -e "$target" ] || { echo "备份已存在，不覆盖 $target" >&2; exit 1; }
done

# 必须区分“未启用 MySQL”和 Compose 本身无法解析或连接。
if ! RUNNING="$("${COMPOSE[@]}" --profile mysql ps --quiet --status running mysql)"; then
    echo "无法确认 MySQL 容器状态，请核对 ENV_FILE、COMPOSE_PROJECT 与 Docker 上下文" >&2
    exit 1
fi

if ! ALL_MYSQL="$("${COMPOSE[@]}" --profile mysql ps -aq mysql)"; then
    echo "无法确认 MySQL 容器状态" >&2
    exit 1
fi
if [ -z "$RUNNING" ] && [ -n "$ALL_MYSQL" ]; then
    echo "内建 MySQL 已停止，无法生成完整备份。请先启动原库" >&2
    exit 1
fi

log "==> 备份 $DATA_VOLUME 卷"
# 归档在容器内直接写挂载目录的 .partial 临时名——字节流不经宿主机 stdout 重定向，
# 宿主侧任何杂讯（ls/echo 等）都进不了归档（issue #13 的损坏形态）
docker run --rm --network none -v "$DATA_VOLUME":/data:ro -v "$OUT":/backup "${VOLUME_TOOL_IMAGE:-alpine}" \
    tar czf "/backup/$(basename "$TMP_TGZ")" -C /data .

# 写后校验（issue #13 判据）：空件与结构损坏都在改名之前现形
if [ ! -s "$TMP_TGZ" ]; then
    echo "备份校验失败：${FINAL_TGZ} 为空（半成品已清理，未生成最终产物）" >&2
    exit 1
fi
if ! gzip -t "$TMP_TGZ" 2>/dev/null || ! tar -tzf "$TMP_TGZ" >/dev/null 2>&1; then
    echo "备份校验失败：tar -tzf 无法完整列出 ${FINAL_TGZ}（产物损坏，半成品已清理）" >&2
    exit 1
fi
# .sha256 旁车先算后发：standalone 命令失败会被 set -e 拦下（&& 形态不会），
# 算不出就不发最终产物；restore.sh 解包前核对旁车
sha256_of "$TMP_TGZ" | awk -v name="$(basename "$FINAL_TGZ")" '{print $1 "  " name}' > "$TMP_TGZ.sha256"
cp "$TMP_TGZ.sha256" "$TMP_TGZ.batch.sha256"
if [ -n "$RUNNING" ]; then
    log "==> 备份 MySQL"
    # 变量由容器内 sh 展开，主机侧不展开
    # shellcheck disable=SC2016
    if ! "${COMPOSE[@]}" --profile mysql exec -T mysql sh -c \
        'export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"; exec mysqldump -uroot --single-transaction --quick --routines --events --triggers --hex-blob --databases manage' \
        | gzip > "$TMP_SQL"; then
        echo "MySQL 导出失败，未发布本轮备份" >&2
        exit 1
    fi
    if ! bytes="$(gzip -dc "$TMP_SQL" 2>/dev/null | wc -c)" || [ "$bytes" -eq 0 ]; then
        echo "备份校验失败：mysql dump 为空或非合法 gzip（${FINAL_SQL}，半成品已清理）" >&2
        exit 1
    fi
    sha256_of "$TMP_SQL" | awk -v name="$(basename "$FINAL_SQL")" '{print $1 "  " name}' > "$TMP_SQL.sha256"
    cat "$TMP_SQL.sha256" >> "$TMP_TGZ.batch.sha256"
    mv -f "$TMP_SQL" "$FINAL_SQL"
    mv -f "$TMP_SQL.sha256" "$FINAL_SQL.sha256"
fi

# restore.sh 用 manage-data-*.tgz 选择最新可恢复批次，最后再发布该文件。
mv -f "$TMP_TGZ.batch.sha256" "$FINAL_TGZ.batch.sha256"
mv -f "$TMP_TGZ.sha256" "$FINAL_TGZ.sha256"
mv -f "$TMP_TGZ" "$FINAL_TGZ"
log "完成："
for f in "$FINAL_TGZ" "$FINAL_SQL"; do
    # 显式 if：缺 mysql 备份时不能因 set -e 中断（备份 tar 已成功）
    if [ -f "$f" ]; then du -h "$f" >&2; fi
done

# ---- 可选：上传到 S3 兼容对象存储 ----
# BACKUP_S3_TARGET 是 mc 的目标路径（alias/bucket/prefix）。mc 是 MinIO 客户端：
#   - 预配置别名：mc alias set myminio https://minio.example:9000 <ak> <sk>
#   - 或 mc 原生的环境变量：MC_HOST_myminio=https://<ak>:<sk>@minio.example:9000
# 只上传已通过本地校验并发布成功的本轮文件（归档、MySQL dump 及各自摘要）。
# 上传失败会让脚本非零退出（本地备份已落盘可用）；不设置则行为与之前一致。
if [ -n "${BACKUP_S3_TARGET:-}" ]; then
    if ! command -v mc >/dev/null 2>&1; then
        echo "设置了 BACKUP_S3_TARGET 但找不到 mc（MinIO 客户端）" >&2
        exit 1
    fi
    log "==> 上传到 ${BACKUP_S3_TARGET}"
    for f in "$FINAL_TGZ" "$FINAL_TGZ.sha256" "$FINAL_TGZ.batch.sha256" "$FINAL_SQL" "$FINAL_SQL.sha256"; do
        # 显式 if：没有内建 MySQL 备份时 $FINAL_SQL 不存在
        if [ -f "$f" ]; then
            mc cp "$f" "${BACKUP_S3_TARGET%/}/" >&2
        fi
    done
    log "已上传本轮备份到 ${BACKUP_S3_TARGET}"
fi

# stdout 纪律：唯一一行 = manage-data 归档路径
echo "$FINAL_TGZ"
