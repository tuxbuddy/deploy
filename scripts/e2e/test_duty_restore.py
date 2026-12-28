"""Offline tests for restoring a cold SQLite volume with no writes to the source."""
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "prepare_sqlite_restore.py"
spec = importlib.util.spec_from_file_location("prepare_sqlite_restore", SCRIPT)
restore = importlib.util.module_from_spec(spec)
spec.loader.exec_module(restore)


STAGE = SCRIPT.with_name("stage-sqlite-volume.sh")


class VolumeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / "manage.tgz"
        self.dst = self.root / "stage"
        self.src = self.root / "app.db"
        db = sqlite3.connect(self.src)
        self.addCleanup(db.close)
        db.executescript("PRAGMA journal_mode=WAL; CREATE TABLE users(id); CREATE TABLE projects(id);"
                         " CREATE TABLE agents(id); CREATE TABLE alert_instances(id);"
                         " INSERT INTO agents VALUES (1); PRAGMA wal_checkpoint(TRUNCATE);"
                         " INSERT INTO alert_instances VALUES (11), (12);")
        db.commit()
        self.raw = self.src.read_bytes()
        self.wal = (self.root / "app.db-wal").read_bytes()
        self.assertTrue(self.wal)
        self.files = [("./app.db", self.raw), ("./app.db-wal", self.wal),
                      ("app.db-shm", b"stale"), ("publish/revisions/r1/data", b"package")]

    def pack(self, files, root_mode=0o700):
        with tarfile.open(self.archive, "w:gz") as dst:
            root = tarfile.TarInfo("./")
            root.type = tarfile.DIRTYPE
            root.mode = root_mode
            dst.addfile(root)
            for name, content in files:
                info = tarfile.TarInfo(name)
                if isinstance(content, tuple):
                    info.type, info.linkname = content
                    dst.addfile(info)
                else:
                    info.size = len(content)
                    dst.addfile(info, io.BytesIO(content))
        return restore.sha(self.archive)

    def check_rejected(self, files):
        before = self.pack(files)
        with self.assertRaises((ValueError, sqlite3.DatabaseError, OSError, tarfile.TarError, EOFError)):
            restore.prepare(self.archive, before, self.dst)
        self.assertFalse(self.dst.exists())
        self.assertEqual(restore.sha(self.archive), before)

    def test_wal_commit_kept_without_old_journals_or_rewriting_live_database(self):
        before = self.pack(self.files + [
            ("publish/current", (tarfile.SYMTYPE, "revisions/r1")),
            ("cache/item", (tarfile.LNKTYPE, "./publish/revisions/r1/data")),
            (".hidden", b"other")])
        proc = subprocess.run([sys.executable, "-B", str(SCRIPT), str(self.archive), "--sha256",
                               before, "--output", str(self.dst)], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        info = json.loads(proc.stdout)
        self.assertEqual(info["rows"]["alert_instances"], 2)
        self.assertEqual(info["rows"]["agents"], 1)
        self.assertEqual(info["integrity"], "ok")
        self.assertEqual(info, json.loads((self.dst / "report.json").read_text()))
        self.assertEqual(restore.sha(self.archive), before)
        self.assertEqual(restore.sha(self.dst / "volume.tgz"), info["volume_sha256"])
        self.assertEqual(self.dst.stat().st_mode & 0o077, 0)
        self.assertEqual(self.src.read_bytes(), self.raw)
        self.assertEqual((self.root / "app.db-wal").read_bytes(), self.wal)
        with tarfile.open(self.dst / "volume.tgz") as tar:
            self.assertEqual([n for n in tar.getnames() if n.startswith("app.db")], ["app.db"])
            self.assertEqual(tar.getmember("publish/current").linkname, "revisions/r1")
            self.assertEqual(tar.extractfile("cache/item").read(), b"package")
            self.assertEqual(tar.extractfile(".hidden").read(), b"other")
            db = self.root / "readback.db"
            db.write_bytes(tar.extractfile("app.db").read())
        self.assertEqual(restore.sha(db), info["sqlite_sha256"])
        self.assertEqual(db.read_bytes()[18:20], b"\x01\x01")
        with contextlib.closing(sqlite3.connect(db.as_uri() + "?immutable=1&mode=ro", uri=True)) as conn:
            self.assertEqual(conn.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(conn.execute("SELECT id FROM alert_instances ORDER BY id").fetchall(), [(11,), (12,)])
        self.assertFalse(any(db.parent.glob(db.name + "-*")))
        self.assertEqual(restore.sha(db), info["sqlite_sha256"])
        files = (self.dst / "files.sha256").read_text()
        self.assertIn(info["sqlite_sha256"] + "  ./app.db\n", files)
        self.assertIn(hashlib.sha256(b"package").hexdigest() + "  ./cache/item\n", files)
        self.assertEqual(len(files.splitlines()), info["files"])

    def stage(self, mount, seal, expect_ok=False):
        p = subprocess.run(["sh", str(STAGE), str(self.dst), str(mount), seal],
                           capture_output=True, text=True)
        self.assertEqual(p.returncode == 0, expect_ok, p.stderr)

    def test_reject_inaccessible_root_before_unpacking(self):
        # GNU tar restores the root mode as well. A regular file's default
        # mode would leave an unprivileged operator unable to enter the mount.
        before = self.pack(self.files, root_mode=0o644)
        with self.assertRaisesRegex(ValueError, "搜索权限"):
            restore.prepare(self.archive, before, self.dst)
        self.assertFalse(self.dst.exists())
        self.assertEqual(restore.sha(self.archive), before)

    def test_stage_requires_matching_copy_and_empty_volume(self):
        target = self.root / "detached volume"
        target.mkdir()
        info = restore.prepare(self.archive, self.pack(self.files), self.dst)
        seal = info["seal_sha256"]
        self.stage(target, "0" * 64)
        for name in ("volume.tgz", "files.sha256", "volume.sha256"):
            path = self.dst / name
            raw = path.read_bytes()
            path.write_bytes(raw[:len(raw)//2])
            self.stage(target, seal)
            self.assertFalse(list(target.iterdir()))
            path.write_bytes(raw)
        (target / "lost+found").mkdir()
        self.stage(target, seal, expect_ok=True)
        self.assertEqual(info["sqlite_sha256"], restore.sha(target / "app.db"))
        self.assertEqual((target / "publish/revisions/r1/data").read_bytes(), b"package")
        self.stage(target, seal)
        self.assertEqual(info["sqlite_sha256"], restore.sha(target / "app.db"))

    def test_existing_files_hidden_files_and_nonempty_lost_found_are_preserved(self):
        info = restore.prepare(self.archive, self.pack(self.files), self.dst)
        for i, name in enumerate(("app.db", ".old", "lost+found/recovered")):
            target = self.root / ("keep" + str(i))
            original = target / name
            original.parent.mkdir(parents=True)
            original.write_bytes(b"old snapshot")
            self.stage(target, info["seal_sha256"])
            self.assertEqual(original.read_bytes(), b"old snapshot")
            self.assertFalse((target / "publish").exists())

    def test_wrong_digest_even_for_valid_archive(self):
        self.pack(self.files)
        with self.assertRaisesRegex(ValueError, "摘要"):
            restore.prepare(self.archive, "0" * 64, self.dst)
        self.assertFalse(self.dst.exists())

    def test_partial_copy_and_corrupt_gzip_trailer(self):
        self.pack(self.files)
        raw = self.archive.read_bytes()
        for short in (raw[:len(raw)//3], raw[:-7], raw[:-8] + b"bad-crc!"):
            self.archive.write_bytes(short)
            with self.assertRaises((tarfile.TarError, OSError, EOFError, ValueError)):
                restore.prepare(self.archive, restore.sha(self.archive), self.dst)
            self.assertFalse(self.dst.exists())

    def test_not_a_manage_database(self):
        bad = self.root / "other.db"
        with contextlib.closing(sqlite3.connect(bad)) as db:
            db.execute("CREATE TABLE example(id)")
        for entries in ([], [("app.db", b"")], [("app.db", b"not sqlite")], [("app.db", bad.read_bytes())]):
            self.check_rejected(entries)

    def test_cannot_replace_existing_stage(self):
        self.dst.mkdir()
        keep = self.dst / "volume.tgz"
        keep.write_bytes(b"keep")
        with self.assertRaises(FileExistsError):
            restore.prepare(self.archive, self.pack(self.files), self.dst)
        self.assertEqual(keep.read_bytes(), b"keep")

    def test_unexpected_layout_and_duplicate_names(self):
        for name in ("app.db", "app.db/child", "../other", "/absolute", "bad\nname"):
            self.check_rejected(self.files + [(name, b"invalid")])
        for item in ((tarfile.SYMTYPE, "../another"), (tarfile.LNKTYPE, "./app.db"),
                     (tarfile.FIFOTYPE, "")):
            self.check_rejected(self.files + [("other", item)])

    def test_link_is_never_a_parent_in_either_order(self):
        child = ("alias/data", b"unexpected")
        link = ("alias", (tarfile.SYMTYPE, "publish"))
        for extra in ([child, link], [link, child]):
            self.check_rejected(self.files + extra)
        self.check_rejected([("app.db", (tarfile.SYMTYPE, "other.db"))])


if __name__ == "__main__":
    unittest.main()
