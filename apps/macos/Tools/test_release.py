"""Exercise release failure paths without a signing identity or Apple submission."""
import importlib.util
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

script = Path(__file__).resolve().parents[1] / "scripts/package-release.py"
spec = importlib.util.spec_from_file_location("release", script)
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.destination = self.root / "Release"
        self.destination.mkdir()
        self.app = self.root / "Talos.app"
        self.app.mkdir()
        (self.app / "fresh").touch()
        self.previous = self.destination / self.app.name
        self.previous.mkdir()
        (self.previous / "stale").touch()

    def test_replacing_bundle_removes_stale_files_and_preserves_unrelated_files(self):
        unrelated = self.destination / "unrelated"
        unrelated.touch()
        release.install([self.app], self.destination)
        self.assertEqual(list(self.previous.iterdir()), [self.previous / "fresh"])
        self.assertTrue(unrelated.exists())

    def test_archive_failure_restores_previous_app_and_archive(self):
        archive = self.destination / "Talos.zip"
        archive.write_text("previous")
        with self.assertRaises(FileNotFoundError):
            release.install([self.app, self.root / "Talos.zip"], self.destination)
        self.assertEqual(archive.read_text(), "previous")
        self.assertEqual(list(self.previous.iterdir()), [self.previous / "stale"])

    def test_distribution_requires_valid_credentials_before_building(self):
        with patch.dict(os.environ, clear=True), patch.object(release, "run") as run:
            with self.assertRaises(SystemExit):
                release.package(self.app, True)
            run.assert_not_called()
            os.environ.update(TALOS_DEVELOPER_ID="Developer ID Application: Fixture", TALOS_NOTARY_PROFILE="fixture")
            with patch.object(release, "output", return_value=b"0 valid identities found"):
                with self.assertRaises(SystemExit):
                    release.package(self.app, True)
            run.assert_not_called()

    def test_only_accepted_submissions_are_stapled(self):
        for status in ("In Progress", "Rejected", "Invalid", "Accepted"):
            with self.subTest(status=status), patch.object(release, "archive"), \
                    patch.object(release, "output", return_value=plistlib.dumps({"status": status})), \
                    patch.object(release, "run") as run:
                if status == "Accepted":
                    release.notarize(self.app, "fixture")
                    run.assert_called_once_with("xcrun", "stapler", "staple", self.app)
                else:
                    with self.assertRaises(SystemExit):
                        release.notarize(self.app, "fixture")
                    run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
