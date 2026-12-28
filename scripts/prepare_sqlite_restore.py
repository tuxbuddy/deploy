#!/usr/bin/env python3
"""Verify a stopped Manage SQLite volume archive and prepare a separate clean volume.

Only operates on a local trusted archive. Never runs docker/kubectl, writes to a
live volume or executes files from the archive. See docs/incident-duty.md.
"""
import argparse
import contextlib
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import tarfile
import tempfile
import zlib


SQLITE_FILES = {"app.db", "app.db-wal", "app.db-shm", "app.db-journal"}
TABLES = ("projects", "users", "agents", "alert_rules", "alert_channels",
          "alert_instances", "verification_tasks", "metric_samples")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(chunk)
    return h.hexdigest()


def sha(path):
    with path.open("rb") as src:
        return digest(src)


def clean(name):
    path = PurePosixPath(name)
    require(name and not path.is_absolute() and ".." not in path.parts
            and "\\" not in name and not any(ord(c) < 32 for c in name),
            "卷内路径无效")
    return str(path)


def metadata(item, name):
    # Recreate headers. Do not carry over PAX path/linkpath overrides.
    info = tarfile.TarInfo(name)
    info.uid, info.gid = item.uid, item.gid
    info.mtime, info.mode = int(item.mtime), item.mode & 0o777
    if item.isdir():
        if name == ".":
            require(info.mode & 0o111, "备份卷根缺少目录搜索权限")
        info.type = tarfile.DIRTYPE
    elif item.issym() or item.islnk():
        info.type = item.type
        info.linkname = clean(item.linkname)
    else:
        require(item.isfile() and item.size >= 0, "不支持设备文件、管道或无效文件")
        info.size = item.size
    return info


class HashReader:
    def __init__(self, reader):
        self.reader = reader
        self.hash = hashlib.sha256()

    def read(self, size):
        chunk = self.reader.read(size)
        self.hash.update(chunk)
        return chunk


def copy_volume(src, dest, work):
    paths, regular, directories = set(), {}, set()
    manifest = {}
    header = None
    with tarfile.open(fileobj=src, mode="r|") as archive:
        for item in archive:
            name = clean(item.name)
            require(name not in paths and (name != "." or item.isdir()), "重复路径或无效卷根")
            paths.add(name)
            entry = metadata(item, name)
            if name in SQLITE_FILES:
                require(item.isfile(), "SQLite 数据不能是链接或目录")
                # A copied shm index is not authoritative. SQLite recreates it from WAL.
                if name != "app.db-shm":
                    with (work / name).open("xb") as db:
                        shutil.copyfileobj(archive.extractfile(item), db)
                if name == "app.db":
                    header = entry
            elif item.isfile():
                reader = HashReader(archive.extractfile(item))
                dest.addfile(entry, reader)
                regular[name] = reader.hash.hexdigest()
                manifest[name] = regular[name]
            else:
                if item.isdir():
                    directories.add(name)
                if item.islnk():
                    require(entry.linkname in regular, "硬链接须指向卷内已保存的普通文件")
                    manifest[name] = regular[entry.linkname]
                if item.issym():
                    # The repository uses current -> revisions/<id>.
                    target = str(PurePosixPath(name).parent / entry.linkname)
                    require(target not in SQLITE_FILES, "禁止链接到 SQLite 文件")
                dest.addfile(entry)
    # A path used as a directory may never be a symlink (in either tar order).
    leaves = paths - directories
    require(not any(str(parent) in leaves for name in paths
                    for parent in PurePosixPath(name).parents), "路径层级与文件或链接冲突")
    require(header is not None and header.size > 0, "归档缺少有效的 app.db")
    return header, manifest


def check_database(conn):
    conn.execute("PRAGMA trusted_schema=OFF")
    require(conn.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "SQLite 完整性检查失败")
    names = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    require({"users", "projects", "agents"}.issubset(names), "不是 Manage 控制面数据库")
    return {name: conn.execute("SELECT count(*) FROM " + name).fetchone()[0]
            for name in TABLES if name in names}


def snapshot(work, header, dest, manifest):
    # Open only the new private copy, so any WAL or rollback-journal recovery
    # cannot touch the original archive or a live app.db.
    path = work / "standalone.db"
    with contextlib.closing(sqlite3.connect(work / "app.db")) as db:
        rows = check_database(db)
        with contextlib.closing(sqlite3.connect(path)) as other:
            # Only the brand-new destination is private to us. Set this before
            # backup copies a WAL header so SQLite never needs a shared index
            # there, even on platforms that retain -shm after switching modes.
            require(other.execute("PRAGMA locking_mode=EXCLUSIVE").fetchone() == ("exclusive",),
                    "无法独占新建的离线副本")
            db.backup(other)
            require(other.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",),
                    "无法将副本转换为独立数据库")
    require(not any(work.glob("standalone.db-*")), "副本仍依赖外部日志")
    # Re-open the exact bytes we will package. This file is closed and will
    # never change. Ignore all sidecars instead of letting a read repair it.
    with path.open("rb") as f:
        require(f.read(20)[18:20] == b"\x01\x01", "副本仍为 WAL 格式")
    with contextlib.closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)) as other:
        require(check_database(other) == rows, "独立副本行数不一致")
    header.size = path.stat().st_size
    with path.open("rb") as f:
        dest.addfile(header, f)
    manifest["app.db"] = sha(path)
    return rows


def prepare(source, expected, output):
    require(re.fullmatch("[0-9A-Fa-f]{64}", expected), "必须提供备份时记录的 SHA-256")
    require(source.is_file() and not source.is_symlink(), "仅接受本地备份文件")
    with source.open("rb") as raw:
        require(digest(raw) == expected.lower(), "备份摘要不匹配")
        raw.seek(0)
        output.mkdir(mode=0o700, exist_ok=False)
        try:
            with tempfile.TemporaryDirectory(dir=output) as scratch:
                work = Path(scratch)
                packed = work / "volume.tgz"
                with gzip.GzipFile(fileobj=raw, mode="rb") as src, tarfile.open(packed, "w:gz") as dest:
                    header, manifest = copy_volume(src, dest, work)
                    # Force gzip CRC / end-of-stream checks beyond tar's own end marker.
                    while src.read(1024 * 1024):
                        pass
                    rows = snapshot(work, header, dest, manifest)
                raw.seek(0)
                require(digest(raw) == expected.lower(), "校验过程中源文件发生变化")
                result = {"source_sha256": expected.lower(), "volume_sha256": sha(packed),
                          "volume_bytes": packed.stat().st_size, "files": len(manifest),
                          "sqlite_sha256": manifest["app.db"], "rows": rows, "integrity": "ok"}
                (work / "files.sha256").write_text("".join(
                    f"{checksum}  ./{name}\n" for name, checksum in sorted(manifest.items())), encoding="utf-8")
                checks = result["volume_sha256"] + "  volume.tgz\n"
                checks += sha(work / "files.sha256") + "  files.sha256\n"
                (work / "volume.sha256").write_text(checks, encoding="ascii")
                result["seal_sha256"] = sha(work / "volume.sha256")
                (work / "report.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
                for name in ("volume.tgz", "files.sha256", "volume.sha256", "report.json"):
                    (work / name).replace(output / name)
                return result
        except BaseException:
            # Only our newly created private workspace, never an existing directory.
            shutil.rmtree(output, ignore_errors=True)
            raise


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description="离线校验已停写的 Manage SQLite 卷备份，生成新卷恢复包")
    parser.add_argument("archive", type=Path, help="可信备份 tar.gz，根目录内有 app.db")
    parser.add_argument("--sha256", required=True, help="备份时保存的归档 SHA-256")
    parser.add_argument("--output", type=Path, required=True, help="新建私有输出目录，已存在则退出")
    args = parser.parse_args()
    try:
        result = prepare(args.archive, args.sha256, args.output)
    except (OSError, ValueError, EOFError, sqlite3.Error, tarfile.TarError, zlib.error) as e:
        parser.exit(1, f"未生成恢复包，原卷未改动。{e}\n")
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
