#!/bin/sh
# Inspect the exact bytes of a local delivery ZIP without running the app.
set -eu
usage() {
    echo "Usage: $0 [--release|--distribution|--stapled] ARCHIVE.zip"
    echo "Requires ARCHIVE.zip.sha256. Only --stapled also requests online ticket and system policy checks."
}
mode=--release
case "${1:-}" in
    --release|--distribution|--stapled) mode=$1; shift ;;
    --help|-h) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
esac
[ "$#" -eq 1 ] || { usage >&2; exit 2; }
scripts=$(cd "$(dirname "$0")" && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-archive.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

# Use Xcode's system Python for structured ZIP records. A textual list of
# names loses embedded line breaks and the original Unix file types.
/usr/bin/python3 -I - "$1" "$scratch/input.zip" <<'PY'
import hashlib
import pathlib
import shutil
import stat
import sys
import unicodedata
import zipfile
import zlib

def reject(message):
    sys.exit("Archive check failed: " + message)

def check_members(archive):
    root = "Caffeinate.app"
    executables = {
        root + "/Contents/MacOS/Caffeinate",
        root + "/Contents/MacOS/caff",
        root + "/Contents/Helpers/CaffeinateService.app/Contents/MacOS/CaffeinateService",
    }
    names = set()
    paths = set()
    metadata = set()
    for entry in archive.infolist():
        name = entry.orig_filename
        path = name.removesuffix("/")
        parts = path.split("/")
        if (not path.isprintable() or "\\" in path or ":" in path or
                any(part in ("", ".", "..") for part in parts)):
            reject(f"unsafe path {name!r}")
        key = unicodedata.normalize("NFD", path).casefold()
        if key in names:
            reject(f"duplicate path {name!r}")
        names.add(key)
        mode = entry.external_attr >> 16
        if not (stat.S_ISDIR(mode) if entry.is_dir() else stat.S_ISREG(mode)) or mode & 0o7000:
            reject(f"unsupported entry type or permissions for {name!r}")
        if path in executables and (entry.is_dir() or not mode & stat.S_IXUSR):
            reject(f"missing executable permissions for {name!r}")
        # ditto emits AppleDouble files inline or under __MACOSX. Allow
        # metadata only when it describes an actual item in this package.
        if parts[0] == "__MACOSX":
            parts = parts[1:]
            if not parts and entry.is_dir():
                continue
            if not parts or (not entry.is_dir() and not parts[-1].startswith("._")):
                reject(f"unexpected metadata {name!r}")
        if not entry.is_dir() and parts[-1].startswith("._"):
            parts[-1] = parts[-1][2:]
            with archive.open(entry) as source:
                if source.read(4) != b"\x00\x05\x16\x07":
                    reject(f"invalid AppleDouble metadata {name!r}")
            metadata.add("/".join(parts))
        elif path.startswith("__MACOSX/"):
            metadata.add("/".join(parts))
        else:
            paths.add(path)
        if parts[0] != root:
            reject(f"unexpected top-level item {name!r}")
    if not executables <= paths:
        reject("missing required executable")
    if root not in paths or metadata - paths:
        reject("missing Caffeinate.app or unmatched metadata")
    # Reading all entries checks local headers and CRCs before ditto runs.
    if archive.testzip() is not None:
        reject("inconsistent ZIP data")

try:
    source, snapshot = map(pathlib.Path, sys.argv[1:])
    checksum = source.with_name(source.name + ".sha256")
    if not source.name.isprintable() or not source.name.endswith(".zip"):
        reject("expected a ZIP filename")
    if not all(stat.S_ISREG(file.lstat().st_mode) for file in (source, checksum)):
        reject("expected regular ZIP and checksum files")
    shutil.copyfile(source, snapshot)
    digest = hashlib.sha256()
    with snapshot.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    expected = f"{digest.hexdigest()}  {source.name}".encode()
    if checksum.read_bytes() not in (expected, expected + b"\n"):
        reject("SHA-256 or checksum filename mismatch")
    with zipfile.ZipFile(snapshot) as archive:
        check_members(archive)
except (OSError, ValueError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
    reject(str(error))
PY

/usr/bin/ditto -x -k "$scratch/input.zip" "$scratch/unpacked"
app="$scratch/unpacked/Caffeinate.app"
check=$mode
if [ "$mode" = --stapled ]; then check=--distribution; fi
"$scripts/check-service-bundle.sh" "$check" "$app"
if [ "$mode" = --stapled ]; then
    /usr/bin/xcrun stapler validate "$app"
    /usr/bin/syspolicy_check distribution "$app"
fi
echo "Archive checksum, layout and extracted app verified ($mode)."
