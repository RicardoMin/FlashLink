# SPDX-License-Identifier: GPL-3.0-only
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("configure-turn.sh")


@unittest.skipUnless(os.name == "posix", "Deployment uses a POSIX shell and file permissions")
class TurnConfigTest(unittest.TestCase):
    def test_personal_account_is_private_and_preserved_on_retry(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp) / "personal"
            command = ["sh", SCRIPT, "--personal", "10.0.0.5", "203.0.113.5", directory]
            output = subprocess.check_output(command, text=True)
            credentials = (directory / "client.txt").read_text()
            password = dict(line.split(": ", 1) for line in credentials.splitlines())["Password"]
            config = (directory / "coturn.conf").read_text()
            self.assertIn(f"user=flashlink:{password}\n", config)
            self.assertIn("lt-cred-mech\n", config)
            self.assertNotIn("use-auth-secret", config)
            self.assertNotIn(password, output)
            self.assertEqual(directory.stat().st_mode & 0o777, 0o700)
            for name in ("client.txt", "coturn.conf"):
                self.assertEqual((directory / name).stat().st_mode & 0o777, 0o600)
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual((directory / "client.txt").read_text(), credentials)

    def test_coordinator_uses_shared_secret_and_custom_port(self):
        with tempfile.TemporaryDirectory() as temp:
            secret, config = Path(temp) / "turn.secret", Path(temp) / "coturn.conf"
            secret.write_text("ab" * 32)
            command = ["sh", SCRIPT, "10.0.0.5", "203.0.113.5", secret, config, "5349"]
            output = subprocess.check_output(command, text=True)
            contents = config.read_text()
            self.assertNotIn(secret.read_text(), output)
            self.assertIn("use-auth-secret\n", contents)
            self.assertIn("listening-port=5349\n", contents)
            self.assertIn(f"static-auth-secret={secret.read_text()}\n", contents)
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)
