#!/usr/bin/env bash
# 隔离演练只使用本次新建的四个临时卷和一个 SQLite 测试库。
set -euo pipefail
cd "$(dirname "$0")/../.."
unset AI_SQLITE_PATH
export AI_BACKUP_IMAGE="${AI_BACKUP_IMAGE:-alpine:3.24}"
COMPOSE_PROJECT_NAME="tb-backup-$(python3 -c 'import uuid;print(uuid.uuid4().hex)')"
export COMPOSE_PROJECT_NAME
tmp="$(mktemp -d)"
volumes=()
cleanup() {
  for volume in "${volumes[@]}"; do
    docker volume rm "$volume" >/dev/null || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT
for label in service-data diaglite-data; do
  src="${COMPOSE_PROJECT_NAME}_$label"
  docker volume create "$src" >/dev/null
  volumes+=("$src")
  docker run --rm --network none -v "$src:/data" "$AI_BACKUP_IMAGE" \
    sh -ec 'echo "$1" > /data/check' sh "$label"
done

bash scripts/backup.sh "$tmp/volumes"
test -f "$tmp/volumes/COMPLETE"
for label in service-data diaglite-data; do
  dest="${COMPOSE_PROJECT_NAME}_restore_$label"
  docker volume create "$dest" >/dev/null
  volumes+=("$dest")
  docker run --rm -i --network none -v "$dest:/data" "$AI_BACKUP_IMAGE" \
    sh -ec 'tar xzf - -C /data && test "$(cat /data/check)" = "$1"' sh "$label" \
    < "$tmp/volumes/$label.tar.gz"
done

python3 - "$tmp/input.db" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute('create table checks as select 42 as id')
PY
AI_SQLITE_PATH="$tmp/input.db" bash scripts/backup.sh "$tmp/sqlite"
test -f "$tmp/sqlite/COMPLETE"
python3 - "$tmp/sqlite/ai-service.db" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute('pragma integrity_check').fetchone() == ('ok',)
    assert db.execute('select id from checks').fetchone() == (42,)
PY
echo "已验证两个卷恢复到空卷，SQLite 备份完整且可读取"
