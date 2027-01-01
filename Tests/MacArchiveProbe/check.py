#!/usr/bin/python3
"""Run against a local ad hoc ReleaseCheck build. All archives are disposable."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
app = root / "build/ReleaseCheck/Build/Products/Release/Caffeinate.app"
script = root / "scripts/check-mac-archive.sh"


def verify(archive, *, failure=None, options=(), checksum=None):
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    sidecar = archive.with_suffix(".zip.sha256")
    sidecar.write_text(checksum or f"{digest}  {archive.name}\n")
    result = subprocess.run([script, *options, archive], capture_output=True, text=True)
    if failure is None:
        if result.returncode:
            sys.exit(result.stderr or "Unexpected archive check failure")
    elif not result.returncode or failure not in result.stderr:
        sys.exit(f"Expected rejection for {failure!r}.\n{result.stdout}{result.stderr}")


with tempfile.TemporaryDirectory(prefix="Caffeinate ZIP checks ") as temporary:
    folder = Path(temporary)
    original = folder / "Local Release.zip"
    other = folder / "Sequestered.zip"
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", app, original], check=True)
    subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", "--sequesterRsrc", app, other], check=True)
    verify(original)
    verify(other, options=("--release",))
    verify(original, failure="SHA-256", checksum="0" * 64 + "  Local Release.zip\n")
    digest = hashlib.sha256(original.read_bytes()).hexdigest()
    verify(original, failure="filename mismatch", checksum=f"{digest}  Other.zip\n")
    # The ad hoc signature fails before ticket or policy tooling can run.
    verify(original, failure="Developer ID Application", options=("--distribution",))
    verify(original, failure="Developer ID Application", options=("--stapled",))

    changed = folder / "Changed.zip"
    for path, mode, reason in [
        ("Other.app/", 0o040755, "unexpected top-level"),
        ("Caffeinate.app/Contents/link", 0o120755, "unsupported entry type"),
        ("Caffeinate.app/Contents/../Info.plist", 0o100644, "unsafe path"),
        ("Caffeinate.app/Contents/INFO.PLIST", 0o100644, "duplicate path"),
        ("__MACOSX/Other", 0o100644, "unexpected metadata"),
    ]:
        changed.write_bytes(original.read_bytes())
        with zipfile.ZipFile(changed, "a") as output:
            entry = zipfile.ZipInfo(path)
            entry.external_attr = mode << 16
            output.writestr(entry, b"")
        verify(changed, failure=reason)

    with zipfile.ZipFile(original) as source, zipfile.ZipFile(changed, "w") as output:
        for entry in source.infolist():
            data = source.read(entry)
            if entry.filename == "Caffeinate.app/Contents/MacOS/caff":
                entry.external_attr = 0o100644 << 16
            output.writestr(entry, data)
    verify(changed, failure="missing executable permissions")
    print("Archive tests passed for two valid ZIPs and ten invalid release cases.")
