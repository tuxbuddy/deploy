#!/usr/bin/env python3
"""Rebuild the two Linux/arm64 rehearsal images from verified public release files."""
import argparse
import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile

from panel_release import check, public_service_base


def unpack(archive, dest):
    # Only plain files and directories. TarFile.extractall on old Python follows links.
    with tarfile.open(archive, "r:gz") as bundle:
        for entry in bundle:
            path = PurePosixPath(entry.name)
            if path.is_absolute() or ".." in path.parts or not (entry.isfile() or entry.isdir()):
                raise ValueError(f"unexpected archive entry {entry.name!r}")
            target = dest / path
            if entry.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with bundle.extractfile(entry) as src, target.open("xb") as out:
                shutil.copyfileobj(src, out)
    if not (dest / "index.html").is_file():
        raise ValueError("missing index.html")


def build(channel, artifacts, registry, public_base=False, builder=None):
    if not re.fullmatch(r"[a-z0-9][a-z0-9./:_-]*", registry):
        raise ValueError("invalid image registry")
    record = check()[channel]
    for name, dockerfile in (
        ("manage-service", "WORKDIR /app\nCOPY server ./server\nCMD [\"./server\"]"),
        ("manage-frontend", "COPY dist/ /usr/share/nginx/html/"),
    ):
        item = record["components"][name]
        image = f"{registry}/{name}:{record['tag']}"
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            # Hash the copy actually used in this context, never a mutable sibling checkout.
            payload = work / "payload"
            shutil.copyfile(artifacts / item["asset"], payload)
            if hashlib.sha256(payload.read_bytes()).hexdigest() != item["sha256"]:
                raise ValueError(f"{name} artifact digest mismatch")
            if name == "manage-service":
                payload.chmod(0o755)
                payload.rename(work / "server")
            else:
                unpack(payload, work / "dist")
                payload.unlink()
            base = public_service_base(item["base"]) if public_base and name == "manage-service" else item["base"]
            (work / "Dockerfile").write_text(f"FROM {base}\n{dockerfile}\n")
            for p in work.rglob("*"):
                p.chmod(0o755 if p.is_dir() or p.name == "server" else 0o644)
                os.utime(p, (0, 0))
            cmd = (["docker", "buildx", "build", "--builder", builder, "--load"]
                   if builder else ["docker", "build"])
            subprocess.run([*cmd, "--network=none", "--platform=linux/arm64",
                            "--build-arg", "SOURCE_DATE_EPOCH=0", "--provenance=false",
                            "--pull=false", "-t", image, "."], cwd=work, check=True)
            print(image, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("channel", choices=["stable", "candidate"])
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--registry", required=True)
    parser.add_argument("--builder", help="explicit local buildx builder; load the output into Docker")
    parser.add_argument("--public-base", action="store_true",
                        help="use the digest-verified OCI representation of the locked Alpine base")
    args = parser.parse_args()
    build(args.channel, args.artifacts, args.registry, args.public_base, args.builder)
