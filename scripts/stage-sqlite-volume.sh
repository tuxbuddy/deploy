#!/bin/sh
# Write only to a new, offline mount. No volume deletion or service switch.
set -eu
unset CDPATH
fail() { echo "$1" >&2; exit 1; }
[ "$#" = 3 ] || fail "usage: sh stage-sqlite-volume.sh PREPARED_DIR NEW_MOUNT EXPECTED_SEAL_SHA256"
[ -d "$1" ] || fail "missing transfer or target directory"
[ -d "$2" ] || fail "missing transfer or target directory"
src=$(cd -P "$1" && pwd)
dst=$(cd -P "$2" && pwd)
case "$dst" in /|"") fail "invalid target" ;; esac
expected=$3
case "$expected" in *[!a-f0-9]*) fail "invalid seal" ;; esac
[ "$(printf %s "$expected" | wc -c)" -eq 64 ] || fail "invalid seal"
checksum() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    else
        shasum -a 256 "$@"
    fi
}

cd "$src"
printf '%s  volume.sha256\n' "$expected" | checksum -c - >/dev/null
checksum -c volume.sha256 >/dev/null
tar tzf volume.tgz >/dev/null
# lost+found may be created on a freshly formatted ext4 PVC.
ls -A "$dst" >/dev/null
for entry in "$dst"/* "$dst"/.[!.]* "$dst"/..?*; do
    if [ -L "$entry" ] || [ -e "$entry" ]; then
        if [ "$entry" != "$dst/lost+found" ] || [ ! -d "$entry" ] || [ -L "$entry" ]; then
            fail "refusing to overlay a non-empty mount"
        fi
        contents=$(ls -A "$entry")
        [ -z "$contents" ] || fail "found recovered files on the target"
    fi
done
tar xzf volume.tgz -C "$dst"
cd "$dst"
if [ ! -f app.db ] || [ -L app.db ]; then fail "missing restored database"; fi
checksum -c "$src/files.sha256" >/dev/null
echo "OK"
