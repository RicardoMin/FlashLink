import base64
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import prepare


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.staging = self.root / "staging"
        self.source.mkdir()
        self.staging.mkdir()
        for files in prepare.NAMES.values():
            for filename in files.values():
                (self.source / filename).write_bytes(filename.encode())
        self.notes = self.root / "notes.txt"
        self.notes.write_text("版本更新\n第二行", encoding="utf-8-sig")
        for name in ("apk_identity", "windows_identity"):
            mock = patch.object(prepare, name)
            mock.start()
            self.addCleanup(mock.stop)
        self.versions = {platform: {"version": "0.4.0", "build": 320} for platform in prepare.NAMES}
        self.first = prepare.assemble("v0.4.0", self.versions, None,
                                      {"windows": self.notes, "android": self.notes}, self.source, self.staging)

    def test_unready_signal_prevents_staging_or_signing(self):
        args = ["prepare.py", "--tag", "v1.4.0", "--windows-notes", str(self.notes)]
        with patch("sys.argv", args), patch.dict("os.environ", FLASHLINK_UPDATE_SIGNING_KEY="unused"), \
                patch("subprocess.run", side_effect=subprocess.CalledProcessError(1, "check")) as check, \
                patch.object(prepare, "sign") as sign, patch.object(prepare, "urlopen") as fetch:
            with self.assertRaises(subprocess.CalledProcessError):
                prepare.main()
            self.assertEqual(check.call_args.args[0][1:], [
                prepare.ROOT / "tools/wan-probe/server/check_signal.py", prepare.HERE / "wan-service.json"])
            self.assertTrue(check.call_args.kwargs["check"])
            fetch.assert_not_called()
            sign.assert_not_called()

    def test_android_only_preserves_windows(self):
        self.versions["android"] = {"version": "0.4.1", "build": 321}
        next_dir = self.root / "next"
        next_dir.mkdir()
        updated = prepare.assemble("v0.4.1", self.versions, self.first, {"android": self.notes, "windows": None},
                                   self.source, next_dir)
        self.assertEqual(updated["windows"], self.first["windows"])
        self.assertIn("/v0.4.1/", updated["android"]["assets"]["apk"]["url"])
        self.assertEqual([p.name for p in next_dir.iterdir()], ["FlashLink-Android-arm64.apk"])

    def test_build_and_tag_must_advance(self):
        notes = {"android": self.notes, "windows": None}
        with self.assertRaisesRegex(ValueError, "tag must be newer"):
            prepare.assemble("v0.4.0", self.versions, self.first, notes, self.source, self.staging)
        self.versions["android"]["version"] = "0.4.1"
        with self.assertRaisesRegex(ValueError, "build number must increase"):
            prepare.assemble("v0.4.1", self.versions, self.first, notes, self.source, self.staging)

    def test_windows_reissue_requires_opt_in_and_preserves_android(self):
        self.versions["windows"]["build"] = 321
        notes = {"windows": self.notes, "android": None}
        staging = self.root / "reissue"
        staging.mkdir()
        args = ("v0.4.0", self.versions, self.first, notes, self.source, staging)
        with self.assertRaisesRegex(ValueError, "tag must be newer"):
            prepare.assemble(*args)
        self.notes.write_text("Windows 修复", encoding="utf-8")
        updated = prepare.assemble(*args, reissue_windows=True)
        self.assertEqual(updated["android"], self.first["android"])
        self.assertEqual(updated["windows"]["build"], 321)
        self.assertEqual(updated["windows"]["notes"], "Windows 修复")
        self.assertEqual({p.name for p in staging.iterdir()}, set(prepare.NAMES["windows"].values()))

    def test_windows_reissue_cannot_change_tag_or_other_platform_or_reuse_build(self):
        def reissue(tag="v0.4.0", previous=self.first, windows=self.notes, android=None):
            return prepare.assemble(tag, self.versions, previous, {"windows": windows, "android": android},
                                    self.source, self.staging, reissue_windows=True)

        for build in (319, 320):
            self.versions["windows"]["build"] = build
            with self.assertRaisesRegex(ValueError, "build number must increase"):
                reissue()
        self.versions["windows"]["build"] = 321
        for options in ({"previous": None}, {"windows": None}, {"android": self.notes}):
            with self.subTest(options=options), self.assertRaisesRegex(ValueError, "Windows notes only"):
                reissue(**options)
        for tag in ("v0.3.9", "v0.4.1"):
            with self.assertRaisesRegex(ValueError, "latest stable tag"):
                reissue(tag)
        with patch.dict(self.first["android"], version="0.4.1"), self.assertRaisesRegex(ValueError, "latest stable tag"):
            reissue()
        for change in ({"build": 321}, {"version": "0.4.1"}):
            with patch.dict(self.versions["android"], change), self.assertRaisesRegex(ValueError, "--android-notes"):
                reissue()

    def test_android_reissue_only_stages_checked_apk_and_preserves_windows(self):
        self.versions["android"]["build"] = 321
        staging = self.root / "reissue"
        staging.mkdir()
        notes = {"windows": None, "android": self.notes}
        args = ("v0.4.0", self.versions, self.first, notes, self.source, staging)
        with self.assertRaisesRegex(ValueError, "tag must be newer"):
            prepare.assemble(*args)
        self.notes.write_text("Android 修复", encoding="utf-8")
        prepare.apk_identity.reset_mock()
        prepare.windows_identity.reset_mock()
        updated = prepare.assemble(*args, reissue_android=True)
        self.assertEqual(updated["windows"], self.first["windows"])
        self.assertEqual(updated["android"]["build"], 321)
        self.assertEqual(updated["android"]["notes"], "Android 修复")
        apk = staging / prepare.NAMES["android"]["apk"]
        self.assertEqual(list(staging.iterdir()), [apk])
        prepare.apk_identity.assert_called_once_with(apk, "0.4.0", 321)
        prepare.windows_identity.assert_not_called()

    def test_android_reissue_rejects_changed_windows_tag_or_non_increasing_build(self):
        def reissue(tag="v0.4.0", previous=self.first, windows=None, android=self.notes, **options):
            return prepare.assemble(tag, self.versions, previous, {"windows": windows, "android": android},
                                    self.source, self.staging, reissue_android=True, **options)

        for build in (319, 320):
            self.versions["android"]["build"] = build
            with self.assertRaisesRegex(ValueError, "build number must increase"):
                reissue()
        self.versions["android"]["build"] = 321
        with self.assertRaisesRegex(ValueError, "Only one platform"):
            reissue(reissue_windows=True)
        for options in ({"previous": None}, {"android": None}, {"windows": self.notes}):
            with self.subTest(options=options), self.assertRaisesRegex(ValueError, "Android notes only"):
                reissue(**options)
        for tag in ("v0.3.9", "v0.4.1"):
            with self.assertRaisesRegex(ValueError, "latest stable tag"):
                reissue(tag)
        with patch.dict(self.first["windows"], version="0.4.1"), self.assertRaisesRegex(ValueError, "latest stable tag"):
            reissue()
        for change in ({"build": 321}, {"version": "0.4.1"}):
            with patch.dict(self.versions["windows"], change), self.assertRaisesRegex(ValueError, "--windows-notes"):
                reissue()

    def test_reissue_rejects_bootstrap_and_other_platform_flags_before_fetching(self):
        for target, other in (("windows", "android"), ("android", "windows")):
            args = ["prepare.py", "--tag", "v0.4.0", f"--reissue-{target}"]
            notes = [f"--{target}-notes", str(self.notes)]
            wrong = [f"--{other}-notes", str(self.notes)]
            for extra in ([], wrong, notes + ["--first"], notes + wrong, notes + [f"--reissue-{other}"]):
                with self.subTest(target=target, extra=extra), patch("sys.argv", args + extra), patch("sys.stderr"), \
                        patch("subprocess.run") as check, patch.object(prepare, "urlopen") as fetch:
                    with self.assertRaises(SystemExit) as error:
                        prepare.main()
                    self.assertEqual(error.exception.code, 2)
                    check.assert_not_called()
                    fetch.assert_not_called()

    def test_reissue_requires_verified_manifest_and_actual_latest_tag(self):
        for target in ("windows", "android"):
            with self.subTest(target=target):
                self.check_reissue_manifest(target)

    def check_reissue_manifest(self, target):
        args = ["prepare.py", "--tag", "v0.4.0", f"--reissue-{target}", f"--{target}-notes", str(self.notes)]
        with patch("sys.argv", args), patch.dict("os.environ", FLASHLINK_UPDATE_SIGNING_KEY="unused"), \
                patch("subprocess.run"), patch.object(prepare, "verify") as verify, \
                patch.object(prepare, "sign") as sign, patch.object(prepare, "urlopen") as fetch:
            response = fetch.return_value.__enter__.return_value
            response.read.return_value = b"unverified"
            verify.side_effect = ValueError("invalid signature")
            with self.assertRaisesRegex(ValueError, "invalid signature"):
                prepare.main()
            fetch.assert_called_once_with(f"{prepare.RELEASES}/latest/download/{prepare.MANIFEST}", timeout=20)
            verify.assert_called_once_with(b"unverified", prepare.HERE / "update-key.der")
            verify.side_effect = None
            verify.return_value = self.first
            response.geturl.return_value = f"{prepare.RELEASES}/tag/v0.4.1"
            with self.assertRaisesRegex(ValueError, "latest stable GitHub tag"):
                prepare.main()
            fetch.assert_called_with(f"{prepare.RELEASES}/latest", timeout=20)
            sign.assert_not_called()

    def test_cannot_relabel_an_unchanged_or_missing_platform(self):
        self.versions["windows"]["version"] = "0.4.1"
        with self.assertRaisesRegex(ValueError, "--windows-notes"):
            prepare.assemble("v0.4.1", self.versions, self.first, {"android": self.notes, "windows": None},
                             self.source, self.staging)
        with self.assertRaisesRegex(ValueError, "--windows-notes"):
            prepare.assemble("v0.4.1", self.versions, None, {"android": self.notes, "windows": None},
                             self.source, self.staging)

    def test_metadata_limits_and_tag_url(self):
        entry = self.first["android"]["assets"]["apk"]
        for key, bad in [("size", False), ("size", 512 * 1024**2 + 1), ("sha256", "0"),
                         ("url", entry["url"].replace("v0.4.0", "latest"))]:
            with self.subTest(key=key), patch.dict(entry, {key: bad}), self.assertRaises(ValueError):
                prepare.validate_payload(self.first)
        self.first["windows"]["notes"] = "帧" * 2048
        with self.assertRaisesRegex(ValueError, "release notes"):
            prepare.validate_payload(self.first)

    def test_real_signature_round_trip_and_tampering(self):
        private_key = self.root / "test.pem"
        public_key = self.root / "test.der"
        prepare.openssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:3072", "-out", private_key)
        prepare.openssl("pkey", "-in", private_key, "-pubout", "-outform", "DER", "-out", public_key)
        data = prepare.sign(self.first, private_key, public_key)
        self.assertEqual(prepare.verify(data, public_key), self.first)
        envelope = json.loads(data)
        envelope["payload"] = base64.b64encode(base64.b64decode(envelope["payload"]) + b" ").decode()
        with self.assertRaises(subprocess.CalledProcessError):
            prepare.verify(json.dumps(envelope).encode(), public_key)


if __name__ == "__main__":
    unittest.main()
