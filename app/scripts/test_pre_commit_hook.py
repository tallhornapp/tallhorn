"""Tests of .githooks/pre-commit in a throwaway repository. Needs git, openssl and gitleaks."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[2] / ".githooks" / "pre-commit"
PNG = bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
    "0000000d49444154789c6360000002000001e221bc330000000049454e44ae426082"
)


@unittest.skipUnless(shutil.which("gitleaks") and shutil.which("openssl"), "needs gitleaks and openssl")
class PreCommitHookTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.keys = tempfile.TemporaryDirectory()
        folder = Path(cls.keys.name)
        run = lambda *args: subprocess.run(args, cwd=folder, check=True, capture_output=True)
        run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "k", "-out", "c", "-subj", "/CN=test")
        run("openssl", "pkcs12", "-export", "-inkey", "k", "-in", "c", "-out", "p", "-passout", "pass:x")
        cls.pem = (folder / "k").read_bytes()
        cls.p12 = (folder / "p").read_bytes()

    @classmethod
    def tearDownClass(cls):
        cls.keys.cleanup()

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.repo = Path(self.folder.name)
        self.git("init", "-q")
        self.git("config", "core.hooksPath", str(HOOK.parent))
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, capture_output=True, text=True)

    def commit(self, files):
        for name, data in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        self.git("add", "-A", "-f")
        return self.git("commit", "-q", "-m", "test")

    def assertRefused(self, files, *mentions):
        result = self.commit(files)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        for text in mentions:
            self.assertIn(text, result.stderr + result.stdout)

    def test_text_and_images_pass(self):
        result = self.commit({"a.txt": b"hello\n", "a folder/icon \xc3\xa9.png".encode("latin-1").decode(): PNG})
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_certificate_file_is_refused(self):
        self.assertRefused({"certs/Distribution.P12": self.p12}, "certs/Distribution.P12", "holds keys")

    def test_a_certificate_with_another_name_is_refused(self):
        self.assertRefused({"logo.png": self.p12}, "logo.png", "can't scan")

    def test_an_unknown_binary_is_refused(self):
        self.assertRefused({"blob": b"\x00\x01\x02" * 100}, "blob", "can't scan")

    def test_a_private_key_in_text_is_refused_by_gitleaks(self):
        self.assertRefused({"notes.md": self.pem}, "notes.md", "private-key")

    def test_env_files_are_refused_but_their_examples_pass(self):
        self.assertRefused({"fastlane/.env": b"PASSWORD=x\n"}, "fastlane/.env")
        self.git("rm", "-q", "--cached", "fastlane/.env")
        (self.repo / "fastlane/.env").unlink()
        self.assertEqual(self.commit({"fastlane/api-key.env.example": b"KEY_ID=\n"}).returncode, 0)

    def test_a_listed_file_passes_and_deleting_is_allowed(self):
        files = {"data.bin": b"\x00\x01", ".githooks/allowed-files": b"data.bin\n"}
        self.assertEqual(self.commit(files).returncode, 0)
        (self.repo / "data.bin").unlink()
        self.assertEqual(self.commit({".githooks/allowed-files": b""}).returncode, 0)


if __name__ == "__main__":
    unittest.main()
