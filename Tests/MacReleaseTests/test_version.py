import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/version.py"
spec = importlib.util.spec_from_file_location("version", SCRIPT)
version = importlib.util.module_from_spec(spec)
spec.loader.exec_module(version)
BASE = 'settings:\n  base:\n    MARKETING_VERSION: "1.9.8"\n    CURRENT_PROJECT_VERSION: "42"\n'


class VersionTests(unittest.TestCase):
    def test_version_and_build_are_separate(self):
        with patch.object(version, "PROJECT") as project, patch.dict("os.environ", {}, clear=True):
            project.read_text.return_value = BASE
            for flags, expected in [([], "1.9.8"), (["--tag"], "v1.9.8"), (["--build"], 42)]:
                with patch("sys.argv", ["version.py", *flags]), patch("builtins.print") as output:
                    version.main()
                    output.assert_called_once_with(expected)

    def test_bump_increments_build_even_across_major_versions(self):
        for part, expected in [("build", "1.9.8"), ("patch", "1.9.9"),
                               ("minor", "1.10.0"), ("major", "2.0.0")]:
            self.assertEqual(version.read(version.bump(BASE, part)), (expected, 43))

    def test_bad_versions_and_overrides_fail_closed(self):
        for invalid in [BASE + BASE, BASE.replace("42", "0"), BASE.replace("42", "0042"),
                        BASE.replace("1.9.8", "1.09.8"), BASE.replace("1.9.8", "1.9.8-beta")]:
            with self.assertRaises(ValueError):
                version.read(invalid)

    def test_tag_and_build_must_both_advance(self):
        previous = [("1.9.8", 42)]
        version.validate("v1.10.0", ("1.10.0", 43), previous)
        for tag, ver, build in [("v1.10.1", "1.10.0", 43), ("v1.10.0", "1.10.0", 42),
                                ("v1.9.7", "1.9.7", 50), ("v1.9.8", "1.9.8", 43)]:
            with self.assertRaises(ValueError):
                version.validate(tag, (ver, build), previous)

    def test_history_ignores_current_tag_and_unrelated_tags(self):
        with patch.object(version, "git", side_effect=["vendor\nv1.9.8\nv1.10.0", BASE]):
            self.assertEqual(list(version.history("v1.10.0")), [("1.9.8", 42)])
