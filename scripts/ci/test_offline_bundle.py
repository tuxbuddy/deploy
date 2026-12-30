"""Exercise the public offline bundle without pulling images or running services."""
import gzip
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[2]


class OfflineBundle(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.out = self.tmp / "offline"
        self.agent = self.tmp / "mixed"
        self.agent.mkdir()
        docker = self.tmp / "docker"
        docker.write_text("""#!/bin/sh
case "$1" in
  image) [ "$2" = inspect ] ;;
  save) printf '%s' "$2" ;;
  *) exit 91 ;;
esac
""")
        docker.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.tmp) + os.pathsep + os.environ["PATH"])

    def build(self, *extra, root=ROOT):
        return subprocess.run(
            ["bash", "scripts/build-offline-bundle.sh", "--no-chart", "--no-ebpf-sensor",
             "--no-relay", "--registry", "registry.test:5001/team", "--tag", "rc.1",
             "--out", str(self.out), "--agent-dist", str(self.agent), *extra],
            cwd=root, env=self.env, capture_output=True, text=True, timeout=30)

    def verify(self):
        return subprocess.run(["sh", "verify.sh"], cwd=self.out, capture_output=True)

    def test_only_declared_components(self):
        for name in ("ai-service", "ark", "kubuddy-service", "ku-service", "manage-agent"):
            (self.agent / name).write_text(name)
        run = self.build()
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual([p.name for p in (self.out / "agent").iterdir()], ["manage-agent"])
        images = sorted((self.out / "images").iterdir())
        self.assertEqual(len(images), 2)
        compose = (self.out / "compose.yaml").read_text()
        for path, service in zip(images, ("manage-frontend", "manage-service")):
            ref = "registry.test:5001/team/" + service + ":rc.1"
            self.assertEqual(gzip.decompress(path.read_bytes()).decode(), ref)
            self.assertIn('image: "' + ref + '"', compose)
        self.assertEqual(compose.count("pull_policy: never"), 2)
        self.assertNotIn("ai-service:", compose)
        self.assertNotIn("http://ai-service:", (self.out / "manage-console.conf").read_text())
        console = (self.out / "manage-console.conf").read_text()
        self.assertIn("return 503;", console)
        self.assertIn("server manage-service:18080 resolve ", console)
        self.assertIn("resolver 127.0.0.11 valid=2s;", console)
        self.assertEqual(self.verify().returncode, 0)
        stale = self.out / "images" / "ai-service-old.tar.gz"
        stale.write_bytes(b"unlisted")
        self.assertNotEqual(self.verify().returncode, 0)
        stale.unlink()
        images[0].write_bytes(b"changed")
        self.assertNotEqual(self.verify().returncode, 0)

    def test_optional_upstreams_are_rejected_after_rename(self):
        tree = self.tmp / "checkout"
        for rel in ("scripts/build-offline-bundle.sh", "scripts/panel_release.py",
                    "scripts/mini_yaml.py", "release.yaml", "release.candidate.yaml",
                    "configs/manage-service.yaml", "docker/compose.offline.yaml"):
            (tree / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / rel, tree / rel)
        shutil.copytree(ROOT / "releases", tree / "releases")
        config = tree / "nginx/manage-console.conf"
        config.parent.mkdir()
        shutil.copyfile(ROOT / "nginx/manage-compose.sh", config.parent / "manage-compose.sh")
        source = (ROOT / "nginx/manage-console.conf").read_text()
        self.assertIn("server manage-service:18080;", source)
        for index, address in enumerate(("ku-service:9090", "kubuddy-service:9090",
                                         "KU-Service", "'ku-service:9090'", "ark:18086",
                                         "ai-service:18000")):
            with self.subTest(address=address):
                self.out = self.tmp / f"out-{index}"
                config.write_text(source.replace("server manage-service:18080;", f"server {address};"))
                run = self.build("--no-images", root=tree)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn("离线 Nginx 配置仍依赖未打包的上游", run.stderr)
                self.assertFalse((self.out / "sha256sums.txt").exists())
        self.out = self.tmp / "proxy"
        config.write_text(source.replace("http://ai-service:18000/", "https://ku-service/"))
        run = self.build("--no-images", root=tree)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("离线 Nginx 配置仍依赖未打包的上游", run.stderr)
        self.out = self.tmp / "comment"
        config.write_text(source + "\n# server ku-service:9090;\n")
        run = self.build("--no-images", root=tree)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_reuse_cannot_include_stale_images(self):
        self.out.mkdir()
        stale = self.out / ".old"
        stale.write_text("keep me")
        run = self.build("--no-images")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("输出目录必须为空", run.stderr)
        self.assertEqual(stale.read_text(), "keep me")

    def test_invalid_tag_rejected(self):
        run = self.build("--tag", "../wrong")
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(self.out.exists())

    def test_matrix_only_bundle_still_supported(self):
        run = self.build("--no-images")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.verify().returncode, 0)
        self.assertFalse(list((self.out / "images").iterdir()))


if __name__ == "__main__":
    unittest.main()
