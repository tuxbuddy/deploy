"""Read-only verification of the historical and candidate panel inputs for C03."""
import argparse
import datetime
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from panel_release import ROOT, check, file_hash, require, unique


FILES = ("release.yaml", "release.candidate.yaml", "releases/component-artifacts.sha256",
         "releases/stable.json", "releases/candidate.json", "docker/compose.offline.yaml",
         "nginx/manage-console.conf", "configs/manage-service.yaml")


def catalog(locks):
    origin = locks["stable"]["upstream"]
    assets = [
        ("deploy", origin["ref"], "release.yaml", origin["manifest_sha256"]),
        ("deploy", origin["ref"], "component-artifacts.sha256", origin["inventory_sha256"]),
    ]
    refs = []
    for channel, lock in locks.items():
        for repo, component in lock["components"].items():
            if "asset" in component:
                assets.append((repo, component["ref"], component["asset"], component["sha256"]))
            if "plugins" in component:
                extra = component["plugins"]
                assets.append((repo, component["ref"], extra["asset"], extra["sha256"]))
            for entry in (component, *component.get("host_modules", {}).values()):
                refs.append(dict(channel=channel, repo=repo, ref=entry["ref"], commit=entry["commit"],
                                 archive_sha256=entry["source_sha256"]))
    records = []
    for repo, ref, name, digest in assets:
        require(repo in ("deploy", "manage-service", "manage-frontend", "manage-agent")
                and re.fullmatch(r"(release-)?v\d+\.\d+\.\d+", ref)
                and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]+", name), "unexpected release path")
        records.append(dict(url=f"https://github.com/tuxbuddy/{repo}/releases/download/{ref}/{name}", sha256=digest))
    require(len({r["url"] for r in records}) == len(records), "duplicate asset")
    return dict(stable=locks["stable"]["release"], candidate=locks["candidate"]["release"],
                platform=locks["candidate"]["platform"], source_archives=refs, release_assets=records,
                input_files_sha256={name: file_hash(ROOT / name) for name in FILES})


def measure(sources):
    locks = check(sources=sources)
    origin = locks["stable"]["upstream"]
    resolved = subprocess.check_output(["git", "-C", sources / "deploy", "rev-parse", "--verify",
                                        "--end-of-options", origin["ref"] + "^{commit}"], text=True).strip()
    require(resolved == origin["commit"], "published deploy tag drift")
    result = catalog(locks)
    sizes = []
    # No credentials or execution of the downloaded files. Keep one at a time.
    for entry in result["release_assets"]:
        print("checking", entry["url"], file=sys.stderr, flush=True)
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "asset"
            for attempt in range(3):
                # Recreate the target after interrupted connections. A failed
                # attempt must never supply the bytes for a later check.
                target.unlink(missing_ok=True)
                rc = subprocess.run(["curl", "--disable", "--proto", "=https", "--proto-redir", "=https",
                                     "-fsSL", "--connect-timeout", "30", "--max-time", "900",
                                     "-o", target, entry["url"]]).returncode
                if rc == 0 and target.is_file():
                    break
                print("transfer failed", attempt + 1, file=sys.stderr, flush=True)
            else:
                raise RuntimeError("could not fetch " + entry["url"])
            require(file_hash(target) == entry["sha256"], "public release bytes changed")
            sizes.append(target.stat().st_size)
    return dict(inputs=result, measured_bytes=sizes, deploy_release_commit=resolved,
                checked_at=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"))


def verify(evidence):
    locks = check()
    expected = catalog(locks)
    require(evidence["inputs"] == expected, "reviewed inputs differ from the current panel locks")
    require(evidence["deploy_release_commit"] == locks["stable"]["upstream"]["commit"], "wrong historical tag")
    lengths = evidence["measured_bytes"]
    require(len(lengths) == len(expected["release_assets"]) and all(type(n) is int and n > 0 for n in lengths),
            "missing or invalid measurements")
    require(datetime.datetime.fromisoformat(evidence["checked_at"]).utcoffset() == datetime.timedelta(0),
            "measurement timestamp must be UTC")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    choice = ap.add_mutually_exclusive_group(required=True)
    choice.add_argument("--sources", type=Path, help="check source refs and fetch public files, emit JSON to stdout")
    choice.add_argument("--verify", type=Path, help="compare a saved record with the local locks, offline")
    args = ap.parse_args()
    if args.sources:
        record = measure(args.sources)
        verify(record)
        print(json.dumps(record, indent=2))
    else:
        verify(json.loads(args.verify.read_text(), object_pairs_hook=unique))
        print("panel review matches the local inputs")


if __name__ == "__main__":
    main()
