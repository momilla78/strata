"""Tests for run-as-agent.sh: a stand-in for the command line, started by the real launchd."""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("run-as-agent.sh")


@unittest.skipUnless(sys.platform == "darwin", "launchd is only on macOS")
class RunAsAgentTest(unittest.TestCase):
    def run_script(self, body, job="photos"):
        with tempfile.TemporaryDirectory() as folder:
            cli = pathlib.Path(folder, "backuptool")
            cli.write_text("#!/bin/sh\n" + body)
            cli.chmod(0o755)
            return subprocess.run([SCRIPT, job], env={**os.environ, "BACKUPTOOL_CLI": str(cli)},
                                  capture_output=True, text=True, timeout=60)

    def assert_unloaded(self):
        service = f"gui/{os.getuid()}/com.momillalab.backuptool.once"
        self.assertNotEqual(subprocess.run(["launchctl", "print", service], capture_output=True).returncode, 0)

    def test_launchd_runs_the_backup_once_and_forgets_it(self):
        result = self.run_script('echo "arguments: $*, parent $PPID"\nsleep 2\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count("arguments: run photos, parent 1"), 1, result.stdout)
        self.assert_unloaded()

    def test_a_failure_is_reported(self):
        result = self.run_script("echo no access to Contacts\nexit 1\n")
        self.assertEqual(result.returncode, 1)
        self.assertIn("no access to Contacts", result.stdout)
        self.assert_unloaded()

    def test_refuses_what_is_not_a_job_name(self):
        self.assertEqual(self.run_script("true\n", job="--help").returncode, 2)


if __name__ == "__main__":
    unittest.main()
