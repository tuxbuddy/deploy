"""Build the two-file C02 control in an empty directory. This is never a release."""
from pathlib import Path

from cluster import require, run, sha

BASE = "2ba74293b723f689224e5a9be7e9fbae681aee4d"
FIX = "91a5c78c5d943792f850ce7dff8a89452d40df79"
FILES = {
    "internal/app/repository/metadata.go": "9a4a74f9e7e4d6d12fb64b5ff3aa8b5c443cb660949906c61def310d6036c8d2",
    "internal/app/repository/upload.go": "23a6a7726e9a2b1a75d813eb00c8e255be684b58ec52b5d2db79eb7eadd612cb",
}
OPTIONS = ["-mod=readonly", "-buildvcs=false", "-trimpath", "-ldflags=-s -w"]


def inputs():
    return dict(base=BASE, change=FIX, files=FILES, go="go1.27.5", cgo=False, flags=OPTIONS)


def prepare(checkouts, dst):
    # Read committed bytes only. Never overwrite either checkout, or pull a
    # mutable branch into the experiment. This directory is outside the image.
    base, fix = map(str, checkouts)
    for directory, revision in ((base, BASE), (fix, FIX)):
        require(run("git", "-C", directory, "rev-parse", "HEAD").decode().strip() == revision,
                "unexpected C02 service commit")
    dst.mkdir(mode=0o700)
    run("tar", "-xf", "-", "-C", str(dst), data=run("git", "-C", base, "archive", BASE))
    for key, expected in FILES.items():
        target = dst / key
        data = run("git", "-C", fix, "show", f"{FIX}:{key}")
        require(target.is_file() and sha(data) == expected and data != target.read_bytes(),
                "unverified service change")
        target.write_bytes(data)


def build(checkouts, destination):
    source = Path(destination).parent.parent / "service-source"
    prepare(checkouts, source)
    require(run("go", "version").strip() == b"go version go1.27.5 linux/arm64", "unexpected build host")
    run("env", "CGO_ENABLED=0", "GOWORK=off", "GOFLAGS=", "GOTOOLCHAIN=local",
        "go", "-C", str(source), "build", *OPTIONS, "-o", str(destination), "./cmd/server", timeout=900)
    return sha(destination.read_bytes())
