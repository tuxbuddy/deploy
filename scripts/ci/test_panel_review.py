"""C03 offline negative controls. No Docker, network, shell or secrets required."""
import copy
import gzip
import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import panel_release as panel  # noqa: E402
import review_panel_inputs as inputs  # noqa: E402
import review_panel_rebuild as rebuild  # noqa: E402


def tar(entries):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w") as bundle:
        for name, payload, mtime in entries:
            info = tarfile.TarInfo(name)
            info.mtime = mtime
            info.mode = 0o755
            if payload is None:
                info.type = tarfile.DIRTYPE
                bundle.addfile(info)
            else:
                info.size = len(payload)
                bundle.addfile(info, io.BytesIO(payload))
    return out.getvalue()


def sha(data):
    return hashlib.sha256(data).hexdigest()


class Review(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.item = panel.check()["candidate"]["components"]["manage-service"]

    def test_reject_changed_inputs(self):
        locks = panel.check()
        catalog = inputs.catalog(locks)
        sample = dict(inputs=catalog, checked_at="2026-12-28T12:42:56+00:00",
                      deploy_release_commit=locks["stable"]["upstream"]["commit"],
                      measured_bytes=[1] * len(catalog["release_assets"]))
        inputs.verify(sample)
        for change in (
            lambda d: d["inputs"]["release_assets"][0].update(sha256="0" * 64),
            lambda d: d["inputs"]["source_archives"].pop(),
            lambda d: d["inputs"]["input_files_sha256"].pop("release.yaml"),
            lambda d: d.update(deploy_release_commit="0" * 40),
            lambda d: d.update(checked_at="2026-12-28"),
            lambda d: d["measured_bytes"].pop(),
            lambda d: d["measured_bytes"].__setitem__(0, False),
        ):
            altered = copy.deepcopy(sample)
            change(altered)
            with self.assertRaises(ValueError):
                inputs.verify(altered)

    def test_abort_before_build(self):
        (self.root / self.item["asset"]).write_bytes(b"changed")
        with patch.object(rebuild.subprocess, "run") as run, self.assertRaisesRegex(ValueError, "input drift"):
            rebuild.export(self.item, self.root, None, True)
        run.assert_not_called()

    def export(self, mtime=0, binary=b"server", cmd="./server", extra=False, corrupt=False, base=b"base"):
        files = [("app", None, mtime), ("app/server", binary, 0)]
        if extra:
            files.append(("app/extra", b"extra", 0))
        last = tar(files)
        cfg = dict(os="linux", architecture="arm64", config=dict(WorkingDir="/app", Cmd=[cmd]),
                   rootfs=dict(diff_ids=["sha256:" + sha(x) for x in (base, b"wd", last)]))
        manifest = [dict(Config="cfg", Layers=["a", "b", "c"])]
        image = self.root / "docker.tar"
        image.write_bytes(tar([("manifest.json", json.dumps(manifest).encode(), 0),
                               ("cfg", json.dumps(cfg).encode(), 0),
                               ("a", base, 0), ("b", b"wd", 0),
                               ("c", gzip.compress(last if not corrupt else b"bad"), 0)]))
        with patch.object(rebuild, "PREFIX", ["sha256:" + sha(x) for x in (b"base", b"wd")]):
            return rebuild.inspect_export(image, {"sha256": sha(b"server")})

    def test_export_metadata_and_bytes(self):
        self.assertEqual(self.export()["server_sha256"], sha(b"server"))
        for key, val, error in [("mtime", 111, "timestamp"), ("binary", b"stale", "server bytes"),
                                ("cmd", "/bin/sh", "command"), ("extra", True, "COPY"),
                                ("corrupt", True, "digest"), ("base", b"other", "base or workdir")]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, error):
                self.export(**{key: val})


if __name__ == "__main__":
    unittest.main()
