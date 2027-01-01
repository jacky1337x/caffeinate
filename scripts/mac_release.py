"""Build a local ZIP, sign a private copy or finish an explicit notarization."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from uuid import UUID

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
SOURCE = ROOT / "build/ReleaseCheck/Build/Products/Release/Caffeinate.app"
OUTPUT = ROOT / "dist/macOS"
DITTO = "/usr/bin/ditto"
XCRUN = "/usr/bin/xcrun"
CHECK = SCRIPTS / "check-mac-archive.sh"


class ReleaseError(Exception):
    pass


def run(*args, capture=False):
    # Never include a command line, profile or identity list in an exception.
    result = subprocess.run(args, stdout=subprocess.PIPE if capture else None)
    if result.returncode:
        raise ReleaseError(f"{Path(args[0]).name} failed ({result.returncode})")
    return result.stdout


def identity():
    requested = os.environ.get("DEVELOPER_ID", "").upper()
    if requested and not re.fullmatch(r"[A-F0-9]{40}", requested):
        raise ReleaseError("DEVELOPER_ID must be a 40-character certificate fingerprint.")
    listing = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning", capture=True)
    available = {m.upper() for m in re.findall(
        r'^\s*\d+\) ([a-fA-F0-9]{40}) "Developer ID Application: ', listing.decode(), re.M)}
    if requested:
        if requested not in available:
            raise ReleaseError("The selected Developer ID Application identity is unavailable.")
        return requested
    if not available:
        raise ReleaseError("No valid Developer ID Application signing identity found.")
    if len(available) != 1:
        raise ReleaseError("Multiple signing identities found. Select one with DEVELOPER_ID.")
    return available.pop()


def sign_copy(app, signer):
    def sign(item, *options):
        run("/usr/bin/codesign", "--force", "--sign", signer, "--timestamp",
            "--options", "runtime", *options, item)

    sign(app / "Contents/MacOS/caff", "--identifier", "com.caffeinate.cli")
    sign(app / "Contents/Helpers/CaffeinateService.app")
    sign(app, "--entitlements", ROOT / "Apps/CaffeinateMac/CaffeinateMac.entitlements")
    run(SCRIPTS / "check-service-bundle.sh", "--distribution", app)


def artifact(app, stage):
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    if not all(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", v) for v in (version, build)):
        raise ReleaseError("Invalid release version or build number.")
    return OUTPUT / stage / f"Caffeinate-{version}-{build}-macOS-arm64-{stage}.zip"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def sidecar(archive):
    return archive.with_suffix(".zip.sha256")


def ensure_unused(target):
    if any(os.path.lexists(p) for p in (target, sidecar(target))):
        raise ReleaseError(f"Output already exists. Keep it and bump the build or move it first: {target}")


def package(app, stage, scratch):
    target = artifact(app, stage)
    ensure_unused(target)
    archive = scratch / target.name
    run(DITTO, "-c", "-k", "--keepParent", app, archive)
    checksum = digest(archive)
    sidecar(archive).write_text(f"{checksum}  {archive.name}\n")
    mode = {"local": "--release", "signed": "--distribution", "notarized": "--stapled"}[stage]
    run(CHECK, mode, archive)
    target.parent.mkdir(exist_ok=True)
    # Create-only links keep concurrent runs from replacing a previous release.
    os.link(sidecar(archive), sidecar(target))
    try:
        os.link(archive, target)
    except OSError:
        sidecar(target).unlink()
        raise
    print(target)
    print(sidecar(target))


def snapshot(scratch):
    source = Path(os.environ.get("ZIP", ""))
    if source.suffix != ".zip" or not all(stat.S_ISREG(p.lstat().st_mode) for p in (source, sidecar(source))):
        raise ReleaseError("ZIP must point to the signed ZIP with a regular .zip.sha256 sidecar.")
    archive = scratch / source.name
    shutil.copyfile(source, archive)
    shutil.copyfile(sidecar(source), sidecar(archive))
    run(CHECK, "--distribution", archive)
    run(DITTO, "-x", "-k", archive, scratch / "unpacked")
    app = scratch / "unpacked/Caffeinate.app"
    if archive.name != artifact(app, "signed").name:
        raise ReleaseError("Expected the original signed ZIP filename for this version and build.")
    ensure_unused(artifact(app, "notarized"))
    return archive, app


def submission_id(value):
    try:
        return str(UUID(str(value)))
    except ValueError:
        raise ReleaseError("Missing or invalid notarization submission UUID.") from None


def save_request(path, checksum, job=None):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps({"sha256": checksum, "id": job}) + "\n")
    temporary.replace(path)


def notarize(action, scratch):
    profile = os.environ.get("NOTARY_PROFILE")
    if not profile:
        raise ReleaseError("NOTARY_PROFILE must name an existing notarytool Keychain profile.")
    manual = os.environ.get("SUBMISSION_ID")
    if manual and action != "resume":
        raise ReleaseError("SUBMISSION_ID is for recovery with resume only.")
    archive, app = snapshot(scratch)
    checksum = digest(archive)
    state = OUTPUT / ".notary" / checksum
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    request = state / "request.json"
    auth = ("--keychain-profile", profile)
    options = (*auth, "--output-format", "json", "--no-progress")
    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ensure_unused(artifact(app, "notarized"))
        if action == "submit":
            if request.exists():
                raise ReleaseError("Upload already attempted. Use resume-notarization for this ZIP.")
            # Reserve the digest before transmission. An interrupted upload may
            # already have reached Apple, even if the ID never arrived here.
            save_request(request, checksum)
            try:
                reply = run(XCRUN, "notarytool", "submit", archive, "--no-wait", *options, capture=True)
                job = submission_id(json.loads(reply)["id"])
            except (ReleaseError, OSError, ValueError, KeyError, TypeError) as error:
                raise ReleaseError("Upload result unknown. Check notarytool history before recovery.") from error
            save_request(request, checksum, job)
        else:
            saved = json.loads(request.read_text()) if request.exists() else {}
            if not isinstance(saved, dict) or (saved and saved.get("sha256") != checksum):
                raise ReleaseError("Submission record belongs to a different ZIP.")
            if not saved.get("id") and not manual:
                raise ReleaseError("No recorded ID for this ZIP. Check notarytool history and supply SUBMISSION_ID.")
            job = submission_id(saved.get("id") or manual)
            if manual and submission_id(manual) != job:
                raise ReleaseError("SUBMISSION_ID disagrees with the saved submission.")
        print(f"Submission {job}. Resume using the same signed ZIP.", flush=True)
        result = run(XCRUN, "notarytool", "wait", job, "--timeout", "30m", *options, capture=True)
        reply = json.loads(result)
        if submission_id(reply["id"]) != job:
            raise ReleaseError("Unexpected submission ID in wait result.")
        log = scratch / "log.json"
        run(XCRUN, "notarytool", "log", job, *auth, log)
        report = json.loads(log.read_bytes())
        if submission_id(report["jobId"]) != job:
            raise ReleaseError("Unexpected submission ID in Apple log.")
        log.replace(state / "log.json")
        print(f"Review Apple’s log at {state / 'log.json'}")
        if reply["status"] != "Accepted" or report["status"] != "Accepted":
            raise ReleaseError("Submission was not accepted.")
        if str(report.get("sha256", "")).lower() != checksum or digest(archive) != checksum:
            raise ReleaseError("Apple log does not confirm this exact signed ZIP.")
        save_request(request, checksum, job)
        run(XCRUN, "stapler", "staple", app)
        package(app, "notarized", scratch)


def release(action):
    if action == "check-signing":
        identity()
        print("One valid Developer ID Application identity selected. Signing access is untested.")
        return
    OUTPUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT) as directory:
        scratch = Path(directory)
        if action in ("submit", "resume"):
            notarize(action, scratch)
            return
        stage = "signed" if action == "sign" else "local"
        app = scratch / "Caffeinate.app"
        run(DITTO, SOURCE, app)
        run(SCRIPTS / "check-service-bundle.sh", "--release", app)
        ensure_unused(artifact(app, stage))
        if action == "sign":
            sign_copy(app, identity())
        package(app, stage, scratch)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("local", "sign", "submit", "resume", "check-signing"))
    os.umask(0o077)
    try:
        release(parser.parse_args().action)
    except (ReleaseError, OSError, KeyError, ValueError, TypeError, plistlib.InvalidFileException) as error:
        sys.exit(f"Release failed: {error}")
