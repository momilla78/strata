"""Tests of fetch-helpers.sh with invented downloads already in its cache: no network."""

import bz2
import hashlib
import io
import os
import pathlib
import subprocess
import tarfile
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("fetch-helpers.sh")


def archive(names):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        for name in names:
            info = tarfile.TarInfo(f"age/{name}")
            info.size = len(name)
            tar.addfile(info, io.BytesIO(name.encode()))
    return buffer.getvalue()


class FetchHelpersTests(unittest.TestCase):
    downloads = {"restic": bz2.compress(b"restic program"), "age": archive(["age", "age-keygen"]),
                 "aws_signing_helper": b"aws program"}

    def fetch(self, skip=None, tamper=None, url="https://example.com/x"):
        with tempfile.TemporaryDirectory() as home:
            home = pathlib.Path(home)
            (home / "cache").mkdir()
            lock = ["# name version url sha"]
            for name, data in self.downloads.items():
                digest = hashlib.sha256(data).hexdigest()
                (home / "cache" / digest).write_bytes(data + (b"!" if name == tamper else b""))
                if name != skip:
                    lock.append(f"{name} 1.0.0 {url} {digest}")
            (home / "lock").write_text("\n".join(lock) + "\n")
            result = subprocess.run([SCRIPT, home / "out", home / "lock"], capture_output=True, text=True,
                                    env=dict(os.environ, HELPERS_CACHE=str(home / "cache")))
            files = {f.name: f.read_bytes() for f in (home / "out").iterdir()}
            return result, files

    def test_puts_the_four_programs_in_the_folder(self):
        result, files = self.fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(files, {"restic": b"restic program", "age": b"age", "age-keygen": b"age-keygen",
                                 "aws_signing_helper": b"aws program"})

    def test_refuses_a_download_that_does_not_match(self):
        result, files = self.fetch(tamper="age")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256", result.stderr)
        self.assertNotIn("age", files)

    def test_refuses_a_missing_program_and_a_plain_http_address(self):
        self.assertNotEqual(self.fetch(skip="restic")[0].returncode, 0)
        self.assertNotEqual(self.fetch(url="http://example.com/x")[0].returncode, 0)


if __name__ == "__main__":
    unittest.main()
