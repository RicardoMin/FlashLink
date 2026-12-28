"""Offline Android packaging checks. No Android SDK or upstream checkout required."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import zipfile

SPEC = importlib.util.spec_from_file_location("android_build", Path(__file__).with_name("build.py"))
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)


class PlayerInputs(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.output = self.root / "out"

    def test_source_build_stages_only_generated_inputs(self):
        with mock.patch.object(build.subprocess, "run", side_effect=AssertionError("unexpected process")):
            work = build.prepare(self.output, "arm64-v8a", "debug")
        self.assertEqual({item.name for item in work.iterdir()}, {"generated"})
        assets = work / "generated/assets"
        self.assertEqual((assets / "flashlink-update-key.der").read_bytes(),
                         (build.ROOT / "release/update-key.der").read_bytes())
        expected = {**build.PLAYER_NOTICES, **build.CORE_NOTICES}
        self.assertEqual({item.name for item in (assets / "licenses").iterdir()}, set(expected))
        for name, source in expected.items():
            self.assertEqual((assets / "licenses" / name).read_bytes(), source.read_bytes())

    def test_retired_build_flags_are_rejected(self):
        for flag in ("--quic-ice", "--no-quic-ice", "--no-legacy-bridge"):
            with self.subTest(flag=flag), contextlib.redirect_stderr(io.StringIO()), \
                    mock.patch("sys.argv", ["build.py", flag]), self.assertRaises(SystemExit) as error:
                build.main()
            self.assertEqual(error.exception.code, 2)

    def test_incremental_build_removes_retired_libraries_and_notices(self):
        default = build.prepare(self.output, "arm64-v8a", "debug")
        stale = default / "generated/jniLibs/arm64-v8a/libwan_bridge.so"
        stale.parent.mkdir(parents=True)
        stale.write_bytes(b"old bridge")
        legacy = default / "generated/assets/licenses/wan/libdatachannel.txt"
        legacy.parent.mkdir()
        legacy.write_bytes(b"old notice")
        with mock.patch("sys.argv", ["build.py", "--output", str(self.output),
                                     "--prepare-only"]), contextlib.redirect_stdout(io.StringIO()):
            build.main()
        self.assertFalse(legacy.exists())
        self.assertFalse(stale.exists())

    def test_incremental_config_is_isolated_by_output_abi_and_variant(self):
        config = self.root / "custom.json"
        config.write_bytes(b'{"test":true}')
        phone = build.prepare(self.output, "arm64-v8a", "debug", config)
        emulator = build.prepare(self.output, "x86_64", "debug")
        release = build.prepare(self.output, "arm64-v8a", "release")
        other = build.prepare(self.root / "other", "arm64-v8a", "debug")
        self.assertEqual(len({phone, emulator, release, other}), 4)
        path = "generated/assets/wan-service.json"
        self.assertEqual((phone / path).read_bytes(), config.read_bytes())
        for work in (emulator, release, other):
            self.assertEqual((work / path).read_bytes(), build.DEFAULT_WAN_CONFIG.read_bytes())
        again = build.prepare(self.output, "arm64-v8a", "debug")
        self.assertEqual(again, phone)
        self.assertEqual((again / path).read_bytes(), build.DEFAULT_WAN_CONFIG.read_bytes())

    def test_native_libraries_match_one_abi(self):
        apk = mock.Mock()
        libs = [f"lib/arm64-v8a/lib{name}.so" for name in
                ("app", "flutter", "flashlink_client", "moonlight-core")]
        apk.namelist.return_value = libs
        build.check_native_libraries(apk, "arm64-v8a")
        apk.namelist.return_value = libs + ["lib/arm64-v8a/libwan_bridge.so"]
        with self.assertRaisesRegex(ValueError, "libwan_bridge"):
            build.check_native_libraries(apk, "arm64-v8a")
        apk.namelist.return_value = libs[:-1]
        with self.assertRaisesRegex(ValueError, "libmoonlight-core"):
            build.check_native_libraries(apk, "arm64-v8a")
        apk.namelist.return_value = libs + ["lib/x86_64/libapp.so"]
        with self.assertRaisesRegex(ValueError, "Unexpected ABI"):
            build.check_native_libraries(apk, "arm64-v8a")

    def test_jni_targets_must_be_defined_with_exact_descriptors_in_optimized_dex(self):
        apk = self.root / "app.apk"
        with zipfile.ZipFile(apk, "w") as package:
            package.writestr("classes.dex", b"fixture")
            package.writestr("classes2.dex", b"fixture")
            package.writestr("assets/classes.dex", b"not app code")

        def method(owner, name, descriptor):
            return (f"    #0     : (in Lcom/limelight/{owner};)\r\n"
                    f"      name  : '{name}'\r\n      type  : '{descriptor}'\r\n").encode()

        snapshot = method("FlashLinkSession$Snapshot", "<init>",
                          "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;JIJZZZ)V")
        others = (method("FlashLinkSession$DesktopChoice", "<init>", "(II)V")
                  + method("FlashLinkQuicSigner", "sign", "([B)[B")
                  + method("FlashLinkSession$DiscoveredHost", "<init>",
                           "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;I)V"))
        with mock.patch.object(build.subprocess, "check_output", side_effect=[others, snapshot]) as dump:
            build.check_jni_bindings(apk, self.root)
            self.assertEqual([call.args[0][-1] for call in dump.call_args_list], ["classes.dex", "classes2.dex"])
        for stripped in (b"Class descriptor  : 'Lcom/limelight/FlashLinkSession$Snapshot;'",
                         snapshot.replace(b"JIJZZZ", b"JIJZZ"), snapshot.replace(b"$Snapshot", b"$Other")):
            with self.subTest(stripped=stripped), mock.patch.object(
                    build.subprocess, "check_output", side_effect=[others, stripped]):
                with self.assertRaisesRegex(ValueError, r"Snapshot\.<init>"):
                    build.check_jni_bindings(apk, self.root)

    def test_prebuilt_inventory_and_corruption(self):
        lock = build.PLAYER / "prebuilt.json"
        inventory = json.loads(lock.read_text(encoding="utf-8"))
        self.assertEqual(set(inventory), set(build.ANDROID_TARGETS))
        for abi, libraries in inventory.items():
            self.assertEqual(set(libraries), {"libcrypto.a", "libopus.a"})
            build.verify_player_libraries(abi)

        (self.root / "prebuilt.json").write_bytes(lock.read_bytes())
        crypto = self.root / "app/src/main/jni/moonlight-core/openssl/arm64-v8a/libcrypto.a"
        crypto.parent.mkdir(parents=True)
        crypto.write_bytes(b"not the pinned library")
        with mock.patch.object(build, "PLAYER", self.root):
            with self.assertRaisesRegex(ValueError, "libcrypto.a"):
                build.prepare(self.output, "arm64-v8a", "debug")
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
