"""Offline regression cases for locked release inputs and docker-save archives."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import panel_release as panel  # noqa: E402


def sha(data):
    return hashlib.sha256(data).hexdigest()


class PanelRelease(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for filename in ("release.yaml", "release.candidate.yaml"):
            shutil.copy2(ROOT / filename, self.root)
        shutil.copytree(ROOT / "releases", self.root / "releases")

    def change(self, channel, update):
        path = self.root / "releases" / (channel + ".json")
        value = json.loads(path.read_text())
        update(value)
        path.write_text(json.dumps(value, indent=2) + "\n")

    def test_historical_and_candidate_pair(self):
        locks = panel.check(self.root)
        self.assertEqual(locks["stable"]["release"], "0.4.2")
        self.assertNotEqual(locks["stable"]["tag"], locks["candidate"]["tag"])
        self.assertIsNone(locks["stable"]["upstream"]["published_oci_digest"])

    def test_public_oci_representation_matches_both_locks(self):
        for lock in panel.check(self.root).values():
            old = lock["components"]["manage-service"]["base"]
            self.assertEqual(panel.public_service_base(old, self.root), "alpine:3.25.1@sha256:" + panel.ALPINE_OCI)
            for bad in ("alpine:3.25.1@sha256:" + "0" * 64, old.replace("3.25.1", "latest")):
                with self.assertRaisesRegex(ValueError, "reproduce locked Docker"):
                    panel.public_service_base(bad, self.root)

    def test_reject_altered_public_descriptor(self):
        path = self.root / "releases/alpine-3.25.1-arm64.oci.json"
        old = panel.check(self.root)["candidate"]["components"]["manage-service"]["base"]
        data = json.loads(path.read_bytes())
        data["layers"][0]["size"] += 1
        path.write_text(json.dumps(data, indent=2))
        with self.assertRaisesRegex(ValueError, "unrecognized OCI"):
            panel.public_service_base(old, self.root)

    def test_reusing_stable_id(self):
        manifest = self.root / "release.candidate.yaml"
        original = json.loads((self.root / "releases/candidate.json").read_text())
        manifest.write_text(manifest.read_text().replace(original["release"], "0.4.2"))
        self.change("candidate", lambda d: d.update(
            release="0.4.2", tag="0.4.2", manifest_sha256=panel.file_hash(manifest)))
        with self.assertRaisesRegex(ValueError, "prerelease"):
            panel.check(self.root)

    def test_same_stable_id_different_bytes(self):
        path = self.root / "release.yaml"
        path.write_bytes(path.read_bytes().replace(b"version: 0.4.2", b"version: 0.9.0"))
        self.change("stable", lambda d: d["upstream"].update(manifest_sha256=panel.file_hash(path)))
        with self.assertRaises(ValueError):
            panel.check(self.root)

    def test_missing_digests(self):
        for name, field in (("manage-service", "image_config_sha256"),
                            ("manage-frontend", "sha256"), ("manage-plugins", "source_sha256")):
            with self.subTest(field=field):
                shutil.copy2(ROOT / "releases/candidate.json", self.root / "releases")
                self.change("candidate", lambda d: d["components"][name].pop(field))
                with self.assertRaises((KeyError, ValueError)):
                    panel.check(self.root)

    def test_legacy_host_cannot_substitute_for_split_host(self):
        old = panel.check(self.root)["stable"]["components"]["manage-agent"]
        self.change("candidate", lambda d: d["components"].update({"manage-agent": old}))
        with self.assertRaisesRegex(ValueError, "split host"):
            panel.check(self.root)

    def test_incomplete_host_modules(self):
        self.change("candidate", lambda d: d["components"]["manage-plugins"]["host_modules"].pop("sdk"))
        with self.assertRaisesRegex(ValueError, "module set"):
            panel.check(self.root)

    def test_packaging_rejects_reserved_tag_and_missing_images(self):
        candidate = panel.check(self.root)["candidate"]["tag"]
        for tag in ("release-v0.4.2", "v0.4.2", "0.4.2", "v" + candidate, candidate):
            with self.subTest(tag=tag):
                out = self.root / "out"
                proc = subprocess.run(["bash", "scripts/build-offline-bundle.sh", "--no-images",
                                       "--tag", tag, "--out", str(out)],
                                      cwd=ROOT, text=True, capture_output=True, timeout=15)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(out.exists())

    def test_archive_config_tags_and_layers(self):
        ref = "team/manage-service:rc"
        config = json.dumps({"os": "linux", "architecture": "arm64",
                             "rootfs": {"diff_ids": ["sha256:" + sha(b"payload")]}}).encode()
        output = self.root / "actual.tar.gz"

        def export(tag, data, content=config):
            meta = [{"Config": "config.json", "RepoTags": [tag], "Layers": ["layer"]}]
            with tarfile.open(output, "w:gz") as bundle:
                for name, body in [("manifest.json", json.dumps(meta).encode()),
                                   ("config.json", content), ("layer", data)]:
                    member = tarfile.TarInfo(name)
                    member.size = len(body)
                    bundle.addfile(member, io.BytesIO(body))

        for data in [b"payload", gzip.compress(b"payload")]:
            export(ref, data)
            panel.check_image(output, ref, sha(config))
        for args, error in [((ref, b"stale"), "layer"), ((ref, b"payload", b"{}"), "config"),
                            (("other", b"payload"), "tag")]:
            export(*args)
            with self.assertRaisesRegex(ValueError, error):
                panel.check_image(output, ref, sha(config))


if __name__ == "__main__":
    unittest.main()
