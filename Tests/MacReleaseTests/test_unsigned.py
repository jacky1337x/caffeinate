"""Exercise unsigned packaging on disposable copies of make check-release products."""
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/package_unsigned.py"
SPEC = importlib.util.spec_from_file_location("package_unsigned", SCRIPT)
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


@unittest.skipUnless(sys.platform == "darwin" and release.PRODUCTS.is_dir(), "Run make check-release first")
class UnsignedTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="Unsigned package ")
        self.addCleanup(scratch.cleanup)
        self.products = Path(scratch.name) / "products"
        self.output = Path(scratch.name) / "dist/github"
        for config in ("Release", "Release-iphoneos"):
            app = Path(config) / "Caffeinate.app"
            shutil.copytree(release.PRODUCTS / app, self.products / app, symlinks=True)
        self.mac = self.products / "Release/Caffeinate.app"
        self.ios = self.products / "Release-iphoneos/Caffeinate.app"
        info = plistlib.loads((self.mac / "Contents/Info.plist").read_bytes())
        self.version = info["CFBundleShortVersionString"]
        self.build = info["CFBundleVersion"]

    def package(self):
        release.package(self.products, self.output, self.version, self.build)

    def test_cli_round_trip_keeps_sources_and_executable_permissions(self):
        def snapshot():
            return {p: hashlib.sha256(p.read_bytes()).digest() for p in self.products.rglob("*") if p.is_file()}

        before = snapshot()
        subprocess.run([sys.executable, "-IB", SCRIPT, "--products", self.products, "--output", self.output,
                        "--version", self.version, "--build", self.build], check=True)
        self.assertEqual(before, snapshot())
        stem = f"Caffeinate-{self.version}-{self.build}"
        mac = self.output / f"{stem}-macOS-arm64-unsigned.zip"
        ios = self.output / f"{stem}-iOS-arm64-unsigned.ipa"
        sums = self.output / "SHA256SUMS"
        self.assertEqual(set(self.output.iterdir()), {mac, ios, sums})
        self.assertEqual(sums.read_text(), "".join(
            f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in (mac, ios)))
        for archive, root, binaries in [
                (mac, "Caffeinate.app/", ["Contents/MacOS/Caffeinate", "Contents/MacOS/caff",
                                         "Contents/Helpers/CaffeinateService.app/Contents/MacOS/CaffeinateService"]),
                (ios, "Payload/Caffeinate.app/", ["Caffeinate"])]:
            with zipfile.ZipFile(archive) as zipped:
                self.assertIsNone(zipped.testzip())
                for name in zipped.namelist():
                    self.assertTrue(name.startswith(root) or (archive == ios and name == "Payload/"))
                    self.assertNotIn("_CodeSignature", name)
                for binary in binaries:
                    self.assertTrue((zipped.getinfo(root + binary).external_attr >> 16) & 0o100)
        with self.assertRaisesRegex(ValueError, "empty"):
            self.package()

    def test_mismatched_products_or_invalid_names_cannot_publish(self):
        for version, build in [("../1.0.0", self.build), (self.version, str(int(self.build) + 1))]:
            with self.subTest(version=version, build=build), self.assertRaises(ValueError):
                release.package(self.products, self.output, version, build)
        for app, relative, key in [(self.mac / release.SERVICE, "Contents/Info.plist", "CFBundleVersion"),
                                   (self.ios, "Info.plist", "DTPlatformName")]:
            plist = app / relative
            original = plist.read_bytes()
            info = plistlib.loads(original)
            info[key] = "wrong"
            plist.write_bytes(plistlib.dumps(info))
            with self.assertRaisesRegex(ValueError, key):
                self.package()
            plist.write_bytes(original)
        self.assertFalse(self.output.exists())

    def test_rejects_unexpected_files_and_symlinks(self):
        for name in ["embedded.mobileprovision", "developer.provisionprofile", ".env", "token.json",
                     "AuthKey.p8", "Caffeinate-Worker.zip", "extra.dylib", "_CodeSignature"]:
            file = self.ios / name
            file.write_bytes(b"fixture")
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "Unexpected bundle member"):
                release.check_bundle(self.ios, True, self.version, self.build)
            file.unlink()
        assets = self.ios / "Assets.car"
        assets.unlink()
        assets.symlink_to(self.ios / "Info.plist")
        with self.assertRaisesRegex(ValueError, "Unexpected bundle member"):
            self.package()
        self.assertFalse(self.output.exists())

    def test_rejects_unsigned_mac_and_linker_signature_in_ios(self):
        subprocess.run(["/usr/bin/codesign", "--remove-signature", self.mac / release.CLI], check=True)
        with self.assertRaisesRegex(ValueError, "Mach-O"):
            self.package()
        # Sign just the binary. Signing it in place also seals the app's resources.
        executable = self.ios / "Caffeinate"
        standalone = executable.rename(self.products / "standalone")
        subprocess.run(["/usr/bin/codesign", "--sign", "-", standalone], check=True)
        standalone.rename(executable)
        with self.assertRaisesRegex(ValueError, "Mach-O"):
            release.check_bundle(self.ios, True, self.version, self.build)
        self.assertFalse(self.output.exists())

    def test_rejects_non_adhoc_signature_before_stripping(self):
        run = release.command

        def simulate(*args, **kwargs):
            if "-dvv" in args:
                return "Authority=Developer ID Application: Fixture\n"
            self.assertNotIn("--remove-signature", args)
            return run(*args, **kwargs)

        with patch.object(release, "command", simulate), self.assertRaisesRegex(ValueError, "ad hoc"):
            self.package()
        self.assertFalse(self.output.exists())

    def test_failed_ipa_postflight_never_publishes_the_mac_zip(self):
        run = release.command

        def simulate(*args, **kwargs):
            result = run(*args, **kwargs)
            if "-x" in args and args[-2].suffix == ".ipa":
                (args[-1] / "Payload/Caffeinate.app/_CodeSignature").mkdir()
            return result

        with patch.object(release, "command", simulate), self.assertRaisesRegex(ValueError, "_CodeSignature"):
            self.package()
        self.assertFalse(self.output.exists())

    def test_output_must_not_contain_an_older_release_or_point_into_products(self):
        self.output.mkdir(parents=True)
        previous = self.output / "older.ipa"
        previous.write_bytes(b"keep")
        with self.assertRaisesRegex(ValueError, "empty"):
            self.package()
        self.assertEqual(list(self.output.iterdir()), [previous])
        self.assertEqual(previous.read_bytes(), b"keep")
        self.output = self.ios / "artifacts"
        with self.assertRaisesRegex(ValueError, "outside"):
            self.package()
        self.assertFalse(self.output.exists())
