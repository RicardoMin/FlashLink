"""Unit tests for staging the Flutter Desktop host UI in bundle.py (no Cargo or network)."""

import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest
import zipfile

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("host_bundle", HERE / "bundle.py")
bundle = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bundle)

RELEASE_FILES = {
    "flashlink_host.exe": b"host ui",
    "flutter_windows.dll": b"flutter engine",
    "native_assets.json": b"{}",
    "data/app.so": b"dart aot",
    "data/icudtl.dat": b"icu",
    "data/flutter_assets/AssetManifest.bin": b"manifest",
}


class UiStaging(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="flashlink-bundle-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.release = self.root / "Release"
        self.release.mkdir()
        self.populate()

    def populate(self, files=RELEASE_FILES):
        for name, body in files.items():
            path = self.release / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(body)

    def test_maps_every_release_file_under_ui(self):
        staged = bundle.ui_files(self.release)
        self.assertEqual(sorted(staged), sorted("ui/" + name for name in RELEASE_FILES))
        for name, path in staged.items():
            self.assertTrue(path.is_file(), name)

    def test_writes_ui_entries_into_the_archive(self):
        staged = bundle.ui_files(self.release)
        archive = self.root / "package.zip"
        with zipfile.ZipFile(archive, "w") as out:
            bundle.write_ui(out, staged)
        with zipfile.ZipFile(archive) as package:
            names = package.namelist()
            self.assertEqual(package.read("ui/data/icudtl.dat"), b"icu")
        self.assertIn("ui/flashlink_host.exe", names)
        self.assertIn("ui/flutter_windows.dll", names)
        self.assertIn("ui/data/flutter_assets/AssetManifest.bin", names)

    def test_missing_build_directory_explains_how_to_build(self):
        with self.assertRaisesRegex(ValueError, r"flutter build windows --release"):
            bundle.ui_files(self.root / "missing")

    def test_missing_required_entries_are_named(self):
        cases = {
            "flashlink_host.exe": "flashlink_host.exe",
            "flutter_windows.dll": "flutter_windows.dll",
            "data": "data/",
            "data/icudtl.dat": "data/icudtl.dat",
            "data/flutter_assets": "data/flutter_assets",
        }
        for relative, label in cases.items():
            with self.subTest(missing=relative):
                shutil.rmtree(self.release)
                self.release.mkdir()
                self.populate()
                target = self.release / relative
                if target.is_dir():
                    shutil.rmtree(target)
                else:
                    target.unlink()
                with self.assertRaises(ValueError) as caught:
                    bundle.ui_files(self.release)
                self.assertIn(label, str(caught.exception))

    def test_rejects_a_symlink_inside_the_build(self):
        target = self.release / "data/app.so"
        target.unlink()
        try:
            target.symlink_to(self.release / "data/icudtl.dat")
        except (OSError, NotImplementedError):
            self.skipTest("Creating symlinks is not permitted for this user")
        with self.assertRaisesRegex(ValueError, r"symbolic link"):
            bundle.ui_files(self.release)


if __name__ == "__main__":
    unittest.main()
