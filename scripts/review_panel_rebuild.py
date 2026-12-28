"""C03 diagnostic only. Compare two cold exports without loading images or changing locks."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import time

from panel_release import check, digest, file_hash, public_service_base, require, unique


# Diff IDs shared by the original arm64 exports. Rewriting base or WORKDIR is a failure.
PREFIX = ["sha256:9a47fce9f53680ba207d0536d94f1ed4c16d65db13dc6cea7af8daed9fd072b0",
          "sha256:8b6da3bd28008659e694315022ffb9c31aa31b5840b77e8f6197872538b9473a"]


def inspect_export(path, item):
    """Read a single buildx docker export. Do not extract or execute any image contents."""
    with tarfile.open(path, "r:") as archive:
        members = {entry.name: entry for entry in archive}
        require(len(members) == len(archive.getmembers()), "duplicate image entry")

        def read(name):
            entry = members[name]
            require(entry.isfile(), "non-file in image")
            return archive.extractfile(entry)

        manifest = json.load(read("manifest.json"), object_pairs_hook=unique)
        require(len(manifest) == 1 and len(manifest[0]["Layers"]) == 3, "unexpected image layout")
        record = manifest[0]
        raw = read(record["Config"]).read()
        config = json.loads(raw, object_pairs_hook=unique)
        require(config["os"] == "linux" and config["architecture"] == "arm64", "wrong platform")
        runtime = config["config"]
        require(runtime["WorkingDir"] == "/app" and runtime["Cmd"] == ["./server"]
                and not runtime.get("Entrypoint"), "wrong server command")
        ids = config["rootfs"]["diff_ids"]
        require(len(ids) == 3 and ids[:2] == PREFIX, "base or workdir changed")
        for name, expected in zip(record["Layers"], ids):
            with read(name) as source:
                stream = gzip.GzipFile(fileobj=source) if source.peek(2)[:2] == b"\x1f\x8b" else source
                require("sha256:" + digest(stream) == expected, "layer digest mismatch")
        with read(record["Layers"][-1]) as copy, tarfile.open(fileobj=copy, mode="r:*") as layer:
            entries = layer.getmembers()
            require([e.name for e in entries] == ["app", "app/server"] and entries[0].isdir()
                    and entries[1].isfile(), "unexpected COPY layer")
            for entry in entries:
                require((entry.uid, entry.gid, entry.mode, entry.mtime) == (0, 0, 0o755, 0),
                        "unexpected owner, mode or timestamp")
            require(digest(layer.extractfile(entries[1])) == item["sha256"], "server bytes changed")
        return dict(config_sha256=hashlib.sha256(raw).hexdigest(), diff_ids=ids, server_sha256=item["sha256"])


def export(item, artifacts, builder, public):
    base = public_service_base(item["base"]) if public else item["base"]
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        context = root / "src"
        context.mkdir()
        server = context / "server"
        shutil.copyfile(artifacts / item["asset"], server)
        require(file_hash(server) == item["sha256"], "server input drift")
        server.chmod(0o755)
        dockerfile = context / "Dockerfile"
        dockerfile.write_text(f'FROM {base}\nWORKDIR /app\nCOPY server ./server\nCMD ["./server"]\n')
        for path in (server, dockerfile):
            os.utime(path, (0, 0))
        cmd = ["docker", "buildx", "build"]
        if builder:
            cmd += ["--builder", builder]
        subprocess.run([*cmd, "--network=none", "--no-cache", "--platform=linux/arm64", "--pull=false",
                        "--provenance=false", "--build-arg", "SOURCE_DATE_EPOCH=0",
                        "--output", "type=docker,rewrite-timestamp=true,dest=image.tar", "src"],
                       cwd=root, check=True, timeout=600)
        return inspect_export(root / "image.tar", item)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("channel", choices=["stable", "candidate"])
    parser.add_argument("--artifacts", required=True, type=Path)
    parser.add_argument("--builder")
    parser.add_argument("--public-base", action="store_true")
    args = parser.parse_args()
    item = check()[args.channel]["components"]["manage-service"]
    samples = []
    for attempt in range(2):
        if attempt:
            time.sleep(2)  # Cross the tar mtime resolution even if the engine reuses a layer.
        samples.append(export(item, args.artifacts, args.builder, args.public_base))
    require(samples[0] == samples[1], "cold exports differ")
    expected = item["image_config_sha256"]
    print(json.dumps(dict(channel=args.channel, diagnostic_only=True, locked_config_sha256=expected,
                          matches_lock=samples[0]["config_sha256"] == expected, samples=samples)))


if __name__ == "__main__":
    main()
