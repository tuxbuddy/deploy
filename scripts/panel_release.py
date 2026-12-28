#!/usr/bin/env python3
"""Check the two panel input locks and optional exported docker-save archives."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile

from mini_yaml import MiniYaml

ROOT = Path(__file__).resolve().parents[1]
IMAGES = ("manage-service", "manage-frontend")
STABLE = "0.4.2"
STABLE_LOCK = "b1e8bd2dab56ae231f280b5199baad8d99d2404f441f5fd66c05c01eb3c566a0"
MANIFEST = "75b49f19958949f191cfe62f4be0f09a874e3a3526de5a0792d1292dd1bedbc2"
INVENTORY = "c4b42531aecc673349f16becb3d19e0668b59a4d96d8e8f6f099225ce4ed3ded"
ALPINE_OCI = "b5ac4df5e99669dffdfe70f57cf3002dc86c84de66424814811c8c035428ed4a"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(stream):
    h = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(block)
    return h.hexdigest()


def file_hash(path):
    with path.open("rb") as src:
        return digest(src)


def checked_hash(value, name):
    require(isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value)
            and len(set(value)) > 1, f"invalid SHA-256: {name}")


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate lock key")
    return obj


def public_service_base(locked, root=ROOT):
    """Resolve only the exact historical Alpine Docker v2 descriptor as an OCI manifest.

    Both descriptors bind the same config bytes and ordered compressed layers.
    Retain the original lock and the independent final image and layer checks.
    """
    raw = (root / "releases/alpine-3.25.1-arm64.oci.json").read_bytes()
    require(hashlib.sha256(raw).hexdigest() == ALPINE_OCI, "unrecognized OCI manifest")
    manifest = json.loads(raw, object_pairs_hook=unique)
    require(manifest["schemaVersion"] == 2 and manifest["mediaType"] == "application/vnd.oci.image.manifest.v1+json",
            "unexpected OCI schema")

    def convert(entry, source_type, target_type):
        require(entry["mediaType"] == "application/vnd.oci.image." + source_type, "unexpected media type")
        return dict(mediaType="application/vnd.docker." + target_type, digest=entry["digest"], size=entry["size"])

    docker = dict(schemaVersion=2, mediaType="application/vnd.docker.distribution.manifest.v2+json",
                  config=convert(manifest["config"], "config.v1+json", "container.image.v1+json"),
                  layers=[convert(layer, "layer.v1.tar+gzip", "image.rootfs.diff.tar.gzip")
                          for layer in manifest["layers"]])
    old = hashlib.sha256(json.dumps(docker, separators=(",", ":")).encode()).hexdigest()
    require(locked == "alpine:3.25.1@sha256:" + old, "OCI descriptor does not reproduce locked Docker manifest")
    return "alpine:3.25.1@sha256:" + ALPINE_OCI


def check_source(repo, item, sources):
    require(re.fullmatch("[a-f0-9]{40}", item["commit"]), f"invalid revision: {repo}")
    checked_hash(item["source_sha256"], repo)
    if sources is not None:
        git = ["git", "-C", str(sources / repo)]
        resolved = subprocess.check_output(
            [*git, "rev-parse", "--verify", "--end-of-options", item["ref"] + "^{commit}"],
            text=True).strip()
        require(item["commit"] == resolved, f"source ref drift: {repo}")
        with subprocess.Popen([*git, "archive", "--format=tar", resolved],
                              stdout=subprocess.PIPE) as proc:
            actual = digest(proc.stdout)
            require(proc.wait() == 0 and actual == item["source_sha256"],
                    f"source archive drift: {repo}")


def check(root=ROOT, sources=None):
    directory = root / "releases"
    require(file_hash(directory / "stable.json") == STABLE_LOCK, "stable input lock changed")
    inv = directory / "component-artifacts.sha256"
    require(file_hash(inv) == INVENTORY, "historical inventory changed")
    inventory = {name: h for h, name in (line.split() for line in inv.read_text().splitlines())}
    result = {}
    for channel in ("stable", "candidate"):
        stable = channel == "stable"
        path = root / ("release.yaml" if stable else "release.candidate.yaml")
        manifest = MiniYaml(path.read_text()).parse()
        lock = json.loads((directory / (channel + ".json")).read_text(), object_pairs_hook=unique)
        version = lock["release"]
        require(lock["schema"] == 1 and lock["channel"] == channel
                and lock["platform"] == "linux/arm64", "unexpected lock scope")
        require(version == manifest["release"], "release id mismatch")
        if stable:
            origin = lock["upstream"]
            require(version == STABLE and origin["ref"] == f"release-v{STABLE}"
                    and file_hash(path) == origin["manifest_sha256"] == MANIFEST
                    and origin["inventory_sha256"] == INVENTORY, "stable release changed")
            require(lock["tag"] == STABLE + "-replay.1", "invalid rehearsal tag")
        else:
            require(version != STABLE and re.fullmatch(r"\d+\.\d+\.\d+-rc\.[1-9]\d*", version)
                    and lock["tag"] == version, "candidate must have its own prerelease id")
            require(lock["manifest_sha256"] == file_hash(path), "candidate manifest drift")
        versions = {item["repo"]: str(item.get("version", "")) for item in manifest["repos"]}
        components = lock["components"]
        required = set(IMAGES) | {"manage-agent"}
        if not stable:
            required.add("manage-plugins")
            require(set(versions) == required, "unexpected candidate scope")
        require(set(components) == required, "missing or extra components")
        for name, c in components.items():
            check_source(name, c, sources)
            if not stable and name == "manage-agent":
                require(c["ref"] == c["commit"] != result["stable"]["components"][name]["commit"],
                        "candidate requires a split host commit, not the old host tag")
                continue
            require(c["ref"] == "v" + versions[name], f"version mismatch: {name}")
            if name in IMAGES:
                require(re.fullmatch(r"[\w./:-]+@sha256:[a-f0-9]{64}", c["base"]),
                        f"missing base digest: {name}")
                checked_hash(c["image_config_sha256"], name + " image")
            if name == "manage-plugins":
                modules = c["host_modules"]
                require(set(modules) == {"bpfevent", "policy", "protocol", "sdk"},
                        "incomplete host module set")
                for module, mod in modules.items():
                    require(re.fullmatch(module + r"/v\d+\.\d+\.\d+", mod["ref"]),
                            f"bad module tag: {module}")
                    check_source(name, mod, sources)
                continue
            expected = (f"manage-frontend-{c['ref']}.tar.gz" if name == "manage-frontend"
                        else f"{name}-linux-arm64")
            require(c["asset"] == expected, f"unexpected asset: {name}")
            checked_hash(c["sha256"], name)
            if stable:
                require(inventory[name + "/" + c["asset"]] == c["sha256"],
                        f"published artifact drift: {name}")
                if name == "manage-agent":
                    plugins = c["plugins"]
                    require(plugins["source"] == "plugins/" and
                            plugins["asset"] == "manage-collectors-linux-arm64.tar.gz" and
                            inventory[name + "/" + plugins["asset"]] == plugins["sha256"],
                            "legacy collector drift")
        result[channel] = lock
    return result


def check_image(path, ref, expected):
    # Docker image inspect can return an index, manifest or config ID. Inspect the
    # actual archive. Its config binds the ordered uncompressed layer hashes.
    with tarfile.open(path, "r:gz") as archive:
        files = {entry.name: entry for entry in archive}
        require(len(files) == len(archive.getmembers()), "duplicate image entry")

        def read(name):
            entry = files[name]
            require(entry.isfile(), f"not a plain file: {name}")
            return archive.extractfile(entry)

        manifest = json.load(read("manifest.json"))
        require(len(manifest) == 1 and manifest[0]["RepoTags"] == [ref], f"image tag drift: {ref}")
        item = manifest[0]
        raw = read(item["Config"]).read()
        require(hashlib.sha256(raw).hexdigest() == expected, f"image config drift: {ref}")
        image = json.loads(raw)
        require(image["os"] == "linux" and image["architecture"] == "arm64", "wrong platform")
        hashes = image["rootfs"]["diff_ids"]
        require(len(hashes) == len(item["Layers"]) > 0, "unexpected layer count")
        for filename, h in zip(item["Layers"], hashes):
            with read(filename) as layer:
                stream = gzip.GzipFile(fileobj=layer) if layer.peek(2)[:2] == b"\x1f\x8b" else layer
                require("sha256:" + digest(stream) == h, f"image layer drift: {ref}")


def verify_export(lock, registry, bundle):
    tag = lock["tag"]
    images = bundle / "images"
    require({p.name for p in images.iterdir()} == {f"{name}-{tag}.tar.gz" for name in IMAGES},
            "expected exactly two panel images")
    for name in IMAGES:
        check_image(images / f"{name}-{tag}.tar.gz", f"{registry}/{name}:{tag}",
                    lock["components"][name]["image_config_sha256"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sources", type=Path, help="parent of checked-out repositories with tags")
    parser.add_argument("--tag", help="resolve reserved panel tags before packaging")
    parser.add_argument("--registry")
    parser.add_argument("--bundle", type=Path)
    args = parser.parse_args()
    locks = check(sources=args.sources)
    if args.tag:
        for channel, lock in locks.items():
            if lock["tag"] == args.tag:
                if args.bundle:
                    require(args.registry, "missing registry")
                    verify_export(lock, args.registry, args.bundle)
                print(channel)
                return
        bare = args.tag.removeprefix("release-").lstrip("v")
        require(bare not in {STABLE, *(v["tag"] for v in locks.values())}
                and not args.bundle, "reserved release tag, use the exact rehearsal or candidate tag")
    else:
        require(not args.bundle, "missing tag")
        print("panel locks OK")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, tarfile.TarError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"panel release: {exc}") from exc
