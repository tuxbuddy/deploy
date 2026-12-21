#!/usr/bin/env bash
# 备份独立 AI 的离线 Compose 卷或指定的裸机 SQLite 数据库，不更改服务状态。
set -euo pipefail
umask 077
OUT="${1:-backups/$(date +%Y%m%d-%H%M%S)}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="${COMPOSE_PROJECT_NAME:-ai}"
IMAGE="${AI_BACKUP_IMAGE:-alpine:3.24}"
mkdir -p "$(dirname "$OUT")"
mkdir "$OUT"
if [ -n "${AI_SQLITE_PATH:-}" ]; then
  test -f "$AI_SQLITE_PATH" || { echo "找不到源数据库" >&2; exit 1; }
  python3 - "$AI_SQLITE_PATH" "$OUT/ai-service.db" <<'PY'
from pathlib import Path
import sqlite3, sys
with sqlite3.connect(Path(sys.argv[1]).resolve().as_uri()+'?mode=ro',uri=True) as src, sqlite3.connect(sys.argv[2]) as dst:
    src.backup(dst)
    if dst.execute("pragma integrity_check").fetchone()!=("ok",):
        raise RuntimeError("invalid SQLite backup")
PY
else
  for volume in service-data diaglite-data; do
    name="${PROJECT}_${volume}"
    docker volume inspect "$name" >/dev/null
    writers="$(docker ps -q --filter "volume=$name")"
    if [ -n "$writers" ]; then
      echo "$name 正在使用，请先安排停写窗口" >&2
      exit 1
    fi
    docker run --rm --network none --mount "type=volume,src=$name,dst=/data,readonly" \
      "$IMAGE" tar czf - -C /data . > "$OUT/$volume.tar.gz"
    tar tzf "$OUT/$volume.tar.gz" >/dev/null
  done
fi
cp -R "$ROOT/configs" "$OUT/configs"
touch "$OUT/COMPLETE"
echo "备份完成 $OUT"
