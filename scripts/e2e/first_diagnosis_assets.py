"""Pinned, reusable A09 inputs. Keep the release candidate manifest unchanged."""
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SERVER = "59c28163dfc64295c74b9efa56780a615668dee0"  # Includes A07.
PANEL = "manage-frontend-v0.7.0.tar.gz"
PANEL_SHA = "5bdbed4beedea35139e2fec8092e327ca1ef4cd04d684f791b5d3ad9c2d37161"
ALPINE = "alpine@sha256:e9828e4aeabb69c33cfc1dca9622e8996b9a3de0d7d31d7914d9e6637ad2e549"
NGINX = "nginx@sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8"


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def command(*args, required=True, **kwargs):
    try:
        result = subprocess.run(args, capture_output=True, text=True, **kwargs)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{args[0]} {args[1]} 超时，请检查本机运行环境") from None
    if required and result.returncode:
        # Avoid echoing environment, credentials, URLs with queries or command arguments.
        raise RuntimeError(f"{args[0]} {args[1]} 执行失败，退出码 {result.returncode}")
    return result.stdout.strip() if not result.returncode else ""


def docker(*args, **kwargs):
    return command("docker", *args, timeout=600 if args[0] == "pull" else 60, **kwargs)


def local_engine():
    endpoint = os.getenv("DOCKER_HOST")
    if os.getenv("DOCKER_CONTEXT") or not endpoint:
        endpoint = docker("context", "inspect", "--format", "{{.Endpoints.docker.Host}}")
    check(endpoint.startswith("unix://"), "只支持本机 Docker 的 Unix 套接字")
    platform = docker("info", "--format", "{{.OSType}}/{{.Architecture}}")
    check(platform in ("linux/arm64", "linux/aarch64"), "本轮固定为 Linux/arm64 容器")


def prepare(home, native=False):
    start = time.monotonic()
    assets = home / ("assets-darwin-arm64" if native else "assets")
    if native:
        check(platform.system() == "Darwin" and platform.machine() == "arm64", "原生试用仅支持 Apple 芯片的 Mac")
        check(shutil.which("nginx"), "本机未安装 nginx，请选择容器方式")
        check(os.geteuid() != 0, "请以普通用户运行本机试用")
    else:
        local_engine()
        for image in (ALPINE, NGINX):
            if not docker("image", "inspect", image, required=False):
                docker("pull", "--platform=linux/arm64", image)
    if assets.exists():
        validate(assets)
        return assets
    print("正在准备面板和含 A07 修复的服务端，首次下载与编译需等待。", flush=True)
    with tempfile.TemporaryDirectory(dir=home) as folder:
        src = Path(folder) / "server"
        dest = Path(folder) / "assets"
        dest.mkdir()
        archive = home / PANEL
        if not archive.exists():
            for attempt in range(3):
                try:
                    command("gh", "release", "download", "v0.7.0", "--repo", "tuxbuddy/manage-frontend",
                            "--pattern", PANEL, "--dir", dest, "--clobber")
                    break
                except RuntimeError:
                    if attempt == 2:
                        raise
                    time.sleep(2 ** attempt)
            check(sha(dest / PANEL) == PANEL_SHA, "前端归档校验失败")
            shutil.copyfile(dest / PANEL, archive)
        else:
            check(sha(archive) == PANEL_SHA, "本机前端归档校验失败")
            shutil.copyfile(archive, dest / PANEL)
        command("git", "init", "-q", src)
        command("git", "fetch", "--depth=1", "https://github.com/tuxbuddy/manage-service.git", SERVER, cwd=src)
        command("git", "checkout", "--detach", "FETCH_HEAD", cwd=src)
        check(command("git", "rev-parse", "HEAD", cwd=src) == SERVER, "服务端提交不匹配")
        env = dict(os.environ, GOWORK="off", GOFLAGS="", GOOS="darwin" if native else "linux", GOARCH="arm64",
                   CGO_ENABLED="0", GOTOOLCHAIN="go1.27.5")
        flags = f"-s -w -X github.com/oekit/core/version.Version={SERVER[:7]} -X github.com/oekit/core/version.BuildCommit={SERVER}"
        command("go", "build", "-mod=readonly", "-p", "2", "-trimpath", "-ldflags", flags,
                "-o", dest / "manage-service", "./cmd/server", cwd=src, env=env)
        record = {"server": SERVER, "sha256": sha(dest / "manage-service"),
                  "install_s": round(time.monotonic() - start, 1)}
        (dest / "build.json").write_text(json.dumps(record))
        validate(dest)
        dest.rename(assets)
    return assets


def validate(assets):
    meta = json.loads((assets / "build.json").read_text())
    check(not assets.is_symlink() and not (assets / "manage-service").is_symlink(), "安装缓存不应为软链接")
    check(meta["server"] == SERVER and meta["sha256"] == sha(assets / "manage-service"),
          "本机服务端版本或文件已变化，请用新的试用目录重新 prepare")
    check(not (assets / PANEL).is_symlink() and sha(assets / PANEL) == PANEL_SHA, "面板归档校验失败")
    return meta


def unpack(assets, dest):
    validate(assets)
    dest.mkdir()
    with tarfile.open(assets / PANEL, "r:gz") as bundle:
        for entry in bundle:
            path = dest / entry.name
            check(not Path(entry.name).is_absolute() and ".." not in Path(entry.name).parts,
                  "面板归档路径异常")
            if entry.isdir():
                path.mkdir(parents=True, exist_ok=True)
            else:
                check(entry.isfile(), "面板归档包含非常规文件")
                path.parent.mkdir(parents=True, exist_ok=True)
                with bundle.extractfile(entry) as source, path.open("xb") as target:
                    shutil.copyfileobj(source, target)
    check((dest / "index.html").is_file(), "缺少面板入口")
    # nginx runs as an unprivileged worker. Only these static files are shared.
    for path in [dest, *dest.rglob("*")]:
        path.chmod(0o755 if path.is_dir() else 0o644)
