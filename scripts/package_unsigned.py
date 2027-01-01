"""Package verified ReleaseCheck products for re-signing, without using a signing identity."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

PRODUCTS = Path(__file__).resolve().parents[1] / "build/ReleaseCheck/Build/Products"
SERVICE = Path("Contents/Helpers/CaffeinateService.app")
CLI = Path("Contents/MacOS/caff")
CORE = "CaffeinateCore_CaffeinateCore.bundle"


def command(*args, unsigned=False):
    result = subprocess.run(args, capture_output=True, text=True, env=dict(os.environ, LC_ALL="C"))
    if unsigned:
        if result.returncode != 1 or not result.stderr.strip().endswith(": code object is not signed at all"):
            raise ValueError(f"Expected unsigned code at {args[-1]}")
    elif result.returncode:
        raise ValueError(f"{args[0]} failed for {args[-1]}")
    return result.stdout + result.stderr


def check_bundle(app, ios, version, build, *, adhoc=False):
    """Allow only the app's known files. Never copy an extra profile, key or deployment file."""
    bundles = [(app, "Caffeinate", "com.caffeinate.ios" if ios else "com.caffeinate.mac")]
    required, optional, binaries, objects = set(), set(), [], []
    if ios:
        required.update([app / "Assets.car", app / "PrivacyInfo.xcprivacy"])
        optional.update(app.glob("AppIcon*.png"))
    else:
        bundles.insert(0, (app / SERVICE, "CaffeinateService", "com.caffeinate.mac.service"))
        required.update([app / "Contents/Resources/Assets.car", app / "Contents/Resources/AppIcon.icns",
                         app / "Contents/Library/LaunchAgents/com.caffeinate.mac.session.plist"])
        binaries.append(app / CLI)
        objects.append(app / CLI)
    for bundle, executable, identifier in bundles:
        contents = bundle if ios else bundle / "Contents"
        resources = contents if ios else contents / "Resources"
        core = resources / CORE
        core_contents = core if ios else core / "Contents"
        strings = core if ios else core_contents / "Resources"
        binaries.append(contents / executable if ios else contents / "MacOS" / executable)
        objects.extend([core, bundle])
        required.update([contents / "Info.plist", contents / "PkgInfo", core_contents / "Info.plist"])
        if not ios:
            required.add(resources / "config.schema.json")
        for lang in ("en.lproj", "zh-Hans.lproj", "zh-Hant.lproj"):
            required.update([resources / lang / "InfoPlist.strings", resources / lang / "Localizable.strings",
                             strings / lang / "Localizable.strings"])
        if adhoc:
            optional.add(contents / "_CodeSignature/CodeResources")
            for name in ("CodeDirectory", "CodeRequirements", "CodeResources", "CodeSignature"):
                optional.add(core_contents / "_CodeSignature" / name)

    required.update(binaries)
    allowed = required | optional
    directories = {parent for file in allowed for parent in file.parents}
    for path in app.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode) and path in directories:
            continue
        if (not stat.S_ISREG(mode) or path not in allowed or mode & 0o7000 or
                bool(mode & 0o111) != (path in binaries)):
            raise ValueError(f"Unexpected bundle member or permissions at {path.relative_to(app)}")
        required.discard(path)
    if required:
        raise ValueError(f"Missing bundle member {min(required).relative_to(app)}")

    for bundle, executable, identifier in bundles:
        info = plistlib.loads((bundle / ("Info.plist" if ios else "Contents/Info.plist")).read_bytes())
        expected = dict(CFBundleExecutable=executable, CFBundleIdentifier=identifier, CFBundlePackageType="APPL",
                        CFBundleShortVersionString=version, CFBundleVersion=build,
                        DTPlatformName="iphoneos" if ios else "macosx",
                        CFBundleSupportedPlatforms=["iPhoneOS" if ios else "MacOSX"])
        for key, value in expected.items():
            if info.get(key) != value:
                raise ValueError(f"Unexpected {key} in {bundle.name}, expected {value}")
    for binary in binaries:
        header = command("/usr/bin/otool", "-hvl", binary)
        if (not re.search(r"^MH_MAGIC_64\s+ARM64\s+ALL\s+\S+\s+EXECUTE\b", header, re.M) or
                re.findall(r"^\s*platform\s+(\S+)", header, re.M) != ["IOS" if ios else "MACOS"] or
                ("LC_CODE_SIGNATURE" in header) != adhoc):
            raise ValueError(f"Unexpected Mach-O platform, architecture or signature in {binary.name}")
    if adhoc:
        command("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    for item in objects:
        details = command("/usr/bin/codesign", "-dvv", item, unsigned=not adhoc)
        if adhoc and "Signature=adhoc" not in details.splitlines():
            raise ValueError(f"Expected an ad hoc signature on {item.name}")
    return objects


def package(products, output, version, build):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Invalid version or build number")
    if output.resolve().is_relative_to(products.resolve()):
        raise ValueError("Output must be outside the build products")
    if output.is_symlink() or (output.exists() and any(output.iterdir())):
        raise ValueError("Output directory must be empty")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        scratch = Path(tmp)
        ready = scratch / "ready"
        ready.mkdir()
        checksums = []
        for platform, config, extension in [("macOS", "Release", "zip"), ("iOS", "Release-iphoneos", "ipa")]:
            ios = platform == "iOS"
            source = products / config / "Caffeinate.app"
            if any(path.is_symlink() or not path.is_dir() for path in (products, source.parent, source)):
                raise ValueError(f"Expected ReleaseCheck product at {source}")
            objects = check_bundle(source, ios, version, build, adhoc=not ios)
            root = scratch / platform
            relative = Path("Payload/Caffeinate.app" if ios else "Caffeinate.app")
            app = root / relative
            # Copy only file data and modes, excluding extended attributes and resource forks.
            shutil.copytree(source, app, symlinks=True, copy_function=shutil.copy)
            if not ios:
                for item in objects:
                    command("/usr/bin/codesign", "--remove-signature", app / item.relative_to(source))
                for directory in app.rglob("_CodeSignature"):
                    directory.rmdir()  # Never silently discard unexpected signature files.
            archive = ready / f"Caffeinate-{version}-{build}-{platform}-arm64-unsigned.{extension}"
            with zipfile.ZipFile(archive, "x", zipfile.ZIP_DEFLATED) as zipped:
                for file in sorted(root.rglob("*")):
                    zipped.write(file, file.relative_to(root))
            unpacked = scratch / f"unpacked-{platform}"
            command("/usr/bin/ditto", "-x", "-k", archive, unpacked)
            check_bundle(unpacked / relative, ios, version, build)
            checksums.append(f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n")
        (ready / "SHA256SUMS").write_text("".join(checksums))
        # A single rename publishes both verified archives and the manifest together.
        ready.rename(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--products", type=Path, default=PRODUCTS)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    args = parser.parse_args()
    try:
        package(args.products, args.output, args.version, args.build)
    except (OSError, ValueError, plistlib.InvalidFileException, zipfile.BadZipFile) as error:
        sys.exit(f"Unsigned packaging failed: {error}")
