"""Offline release-state tests. All subprocesses are replaced, including security."""
from contextlib import redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
import zipfile

SOURCE = Path(__file__).resolve().parents[2] / "scripts/mac_release.py"
SPEC = importlib.util.spec_from_file_location("mac_release", SOURCE)
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class MacReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="mac release ")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.app = root / "Caffeinate.app"
        contents = self.app / "Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "4"
        }))
        self.output = root / "dist"
        self.calls = []
        self.job = str(uuid4())
        self.status = "Accepted"
        self.log = {}
        self.fingerprint = "A" * 40
        self.listing = f'  1) {self.fingerprint} "Developer ID Application: Fixture (ABC)"\n'
        self.failure = None
        self.stdout = io.StringIO()
        for context in (patch.dict(os.environ, {"NOTARY_PROFILE": "fixture profile"}, clear=True),
                        patch.object(release, "SOURCE", self.app),
                        patch.object(release, "OUTPUT", self.output),
                        patch.object(release, "run", self.simulate),
                        patch.object(release.subprocess, "run", side_effect=AssertionError("real process")),
                        redirect_stdout(self.stdout)):
            context.__enter__()
            self.addCleanup(context.__exit__, None, None, None)
        self.signed = release.artifact(self.app, "signed")
        self.final = release.artifact(self.app, "notarized")

    def simulate(self, tool, *args, capture=False):
        name = Path(tool).name
        if name == "xcrun":
            name = args[1]
            args = args[2:]
        self.calls.append((name, args))
        if self.failure == name or (name == "check-mac-archive.sh" and self.failure == args[0]):
            raise release.ReleaseError(f"simulated {name} failure")
        if name == "security":
            return self.listing.encode()
        if name == "ditto":
            if args[0] == "-c":
                self.assertIn("--keepParent", args)
                with zipfile.ZipFile(args[-1], "w") as archive:
                    for file in args[-2].rglob("*"):
                        if file.is_file():
                            archive.write(file, file.relative_to(args[-2].parent))
            elif args[0] == "-x":
                with zipfile.ZipFile(args[-2]) as archive:
                    archive.extractall(args[-1])
            else:
                shutil.copytree(*args)
        elif name in ("codesign", "check-service-bundle.sh"):
            self.assertNotEqual(args[-1], self.app)
        elif name == "check-mac-archive.sh":
            archive = args[-1]
            self.assertEqual(release.sidecar(archive).read_text(),
                             f"{release.digest(archive)}  {archive.name}\n")
            with zipfile.ZipFile(archive) as contents:
                self.assertEqual("Caffeinate.app/Ticket" in contents.namelist(), args[0] == "--stapled")
        elif name in ("submit", "wait", "log"):
            self.assertIn("--keychain-profile", args)
            if name == "submit":
                self.assertIn("--no-wait", args)
                self.assertEqual(release.digest(args[0]), release.digest(self.signed))
                return json.dumps({"id": self.job}).encode()
            self.assertEqual(args[0], self.job)
            if name == "wait":
                return json.dumps({"id": self.job, "status": self.status}).encode()
            report = {"jobId": self.job.upper(), "status": self.status,
                      "sha256": release.digest(self.signed).upper()}
            report.update(self.log)
            args[-1].write_text(json.dumps(report))
        elif name == "staple":
            self.assertNotEqual(args[0], self.app)
            (args[0] / "Ticket").write_bytes(b"fixture")
        else:
            self.fail(f"Unexpected command {name}")

    def prepare(self):
        release.release("sign")
        os.environ["ZIP"] = str(self.signed)
        self.calls.clear()

    def count(self, name):
        return sum(tool == name for tool, _ in self.calls)

    def test_local_never_uses_keychain_and_never_overwrites(self):
        release.release("local")
        self.assertEqual(self.count("security") + self.count("codesign") + self.count("submit"), 0)
        path = release.artifact(self.app, "local")
        self.assertEqual(path.name, "Caffeinate-1.2.3-4-macOS-arm64-local.zip")
        path.write_bytes(b"previous release")
        with self.assertRaises(release.ReleaseError):
            release.release("local")
        self.assertEqual(path.read_bytes(), b"previous release")

    def test_identity_selection_is_explicit_when_ambiguous(self):
        self.listing += f'  2) {"B"*40} "Developer ID Application: Other (XYZ)"\n'
        with self.assertRaises(release.ReleaseError):
            release.identity()
        os.environ["DEVELOPER_ID"] = self.fingerprint.lower()
        self.assertEqual(release.identity(), self.fingerprint)
        self.listing = f'  1) {self.fingerprint} "Apple Development: Fixture (ABC)"\n'
        with self.assertRaises(release.ReleaseError):
            release.release("sign")
        self.assertEqual(self.count("codesign"), 0)

    def test_sign_from_inside_out(self):
        release.release("sign")
        commands = [args for name, args in self.calls if name == "codesign"]
        self.assertEqual([args[-1].name for args in commands], ["caff", "CaffeinateService.app", "Caffeinate.app"])
        self.assertIn("com.caffeinate.cli", commands[0])
        self.assertEqual([("--entitlements" in args) for args in commands], [False, False, True])
        for args in commands:
            self.assertNotIn("--deep", args)
            self.assertIn("--timestamp", args)
            self.assertIn("runtime", args)
            self.assertIn(self.fingerprint, args)
            self.assertNotIn(self.app, args[-1].parents)
        self.assertEqual(self.calls[-1][1][0], "--distribution")
        self.assertFalse(release.sidecar(self.final).exists())

    def test_timeout_and_resume_bind_to_original_bytes(self):
        self.prepare()
        before = self.signed.read_bytes()
        self.failure = "wait"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        state = self.output / ".notary" / release.digest(self.signed) / "request.json"
        self.assertEqual(json.loads(state.read_text()), {"sha256": release.digest(self.signed), "id": self.job})
        self.failure = None
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        os.environ["SUBMISSION_ID"] = str(uuid4())
        with self.assertRaises(release.ReleaseError):
            release.release("resume")
        del os.environ["SUBMISSION_ID"]
        release.release("resume")
        self.assertEqual(self.count("submit"), 1)
        self.assertEqual(self.count("staple"), 1)
        self.assertEqual(self.signed.read_bytes(), before)
        self.assertNotEqual(self.final.read_bytes(), before)
        self.assertNotIn(os.environ["NOTARY_PROFILE"], self.stdout.getvalue())
        self.assertFalse((self.app / "Ticket").exists())

    def test_lost_upload_response_requires_manual_id(self):
        self.prepare()
        self.failure = "submit"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.failure = None
        for action in ("submit", "resume"):
            with self.assertRaises(release.ReleaseError):
                release.release(action)
        os.environ["SUBMISSION_ID"] = self.job
        release.release("resume")
        self.assertEqual(self.count("submit"), 1)
        self.assertTrue(self.final.is_file())

    def test_bad_or_rejected_receipt_blocks_stapling(self):
        self.prepare()
        self.status = "Invalid"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.status = "Accepted"
        for change in ({"sha256": None}, {"sha256": "a"*64}, {"status": "Rejected"}, {"jobId": str(uuid4())}):
            self.log = change
            with self.subTest(change=change), self.assertRaises(release.ReleaseError):
                release.release("resume")
        self.assertEqual(self.count("staple"), 0)
        self.assertFalse(self.final.exists())

    def test_preflight_fails_before_upload(self):
        self.prepare()
        self.failure = "check-mac-archive.sh"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.assertEqual(self.count("submit"), 0)

    def test_changed_archive_cannot_reuse_previous_approval(self):
        self.prepare()
        self.failure = "wait"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.log = {"sha256": release.digest(self.signed)}
        with zipfile.ZipFile(self.signed, "a") as archive:
            archive.writestr("Caffeinate.app/Contents/fixture", b"changed")
        release.sidecar(self.signed).write_text(f"{release.digest(self.signed)}  {self.signed.name}\n")
        self.failure = None
        os.environ["SUBMISSION_ID"] = self.job
        with self.assertRaises(release.ReleaseError):
            release.release("resume")
        self.assertEqual(self.count("staple"), 0)
        self.assertFalse(self.final.exists())

    def test_postflight_failure_leaves_no_final_archive(self):
        self.prepare()
        self.failure = "--stapled"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.assertEqual(self.count("staple"), 1)
        self.assertFalse(self.final.exists())
        self.assertFalse(release.sidecar(self.final).exists())

    def test_failed_staple_is_resumable(self):
        self.prepare()
        self.failure = "staple"
        with self.assertRaises(release.ReleaseError):
            release.release("submit")
        self.assertFalse(self.final.exists())
        self.assertFalse(release.sidecar(self.final).exists())
        self.failure = None
        release.release("resume")
        self.assertTrue(self.final.is_file())
        self.assertEqual(self.count("submit"), 1)
