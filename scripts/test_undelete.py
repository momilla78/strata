"""Tests of undelete.sh against a stand-in for the aws command: nothing reaches AWS."""

import json
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("undelete.sh")
SSO = "arn:aws:sts::111122223333:assumed-role/AWSReservedSSO_Admin_abc/someone"

FAKE_AWS = """#!/usr/bin/env python3
import json, os, sys
home = os.environ["FAKE_HOME"]
args = sys.argv[1:]
if args[0] == "sts":
    print(os.environ["FAKE_ARN"])
elif args[1] == "list-object-versions":
    print(open(home + "/versions.json").read())
else:
    call = {"do": args[1], "args": args[2:]}
    if args[1] == "delete-objects":
        call["batch"] = json.load(open(args[args.index("--delete") + 1][len("file://"):]))
    with open(home + "/calls.jsonl", "a") as log:
        log.write(json.dumps(call) + "\\n")
"""


def version(key, day, number, latest):
    return {"Key": key, "VersionId": f"{key}-{number}", "LastModified": f"2026-01-{day:02}T03:00:00+00:00", "IsLatest": latest}


class UndeleteTests(unittest.TestCase):
    def run_script(self, versions, *args, answer="yes\n", arn=SSO):
        with tempfile.TemporaryDirectory() as home:
            aws = pathlib.Path(home, "aws")
            aws.write_text(FAKE_AWS)
            aws.chmod(0o700)
            pathlib.Path(home, "versions.json").write_text(json.dumps(versions))
            env = dict(os.environ, PATH=f"{home}:{os.environ['PATH']}", FAKE_HOME=home, FAKE_ARN=arn)
            result = subprocess.run([SCRIPT, *args, "bucket", "restic/docs/"], input=answer, env=env,
                                    capture_output=True, text=True)
            log = pathlib.Path(home, "calls.jsonl")
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return result, calls

    deleted = {"DeleteMarkers": [
        version("restic/docs/data/a", 10, 2, True), version("restic/docs/data/old", 1, 2, True),
        version("restic/docs/data/again", 10, 2, False), version("restic/docs/locks/x", 10, 2, True)]}

    def test_removes_only_current_markers_since_the_time_and_no_locks(self):
        result, calls = self.run_script(self.deleted, "--since", "2026-01-09T00:00:00")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c["batch"]["Objects"] for c in calls],
                         [[{"Key": "restic/docs/data/a", "VersionId": "restic/docs/data/a-2"}]])

    def test_an_object_deleted_twice_comes_back(self):
        versions = {"Versions": [version("restic/docs/data/a", 5, 1, False)], "DeleteMarkers": [
            version("restic/docs/data/a", 1, 0, False),    # before the newest version: harmless, stays
            version("restic/docs/data/a", 10, 2, False), version("restic/docs/data/a", 10, 3, True)]}
        _, calls = self.run_script(versions, "--since", "2026-01-09T00:00:00")
        self.assertEqual(sorted(o["VersionId"][-1] for o in calls[0]["batch"]["Objects"]), ["2", "3"])

    def test_works_in_batches_of_a_thousand(self):
        markers = {"DeleteMarkers": [version(f"restic/docs/data/{n}", 10, 2, True) for n in range(1500)]}
        _, calls = self.run_script(markers)
        self.assertEqual([len(c["batch"]["Objects"]) for c in calls], [1000, 500])

    def test_dry_run_and_a_refusal_change_nothing(self):
        result, calls = self.run_script(self.deleted, "--dry-run")
        self.assertIn("2 delete markers", result.stdout)
        self.assertEqual(calls, [])
        result, calls = self.run_script(self.deleted, answer="no\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])

    def test_overwritten_objects_go_back_to_the_last_version_before_the_time(self):
        versions = {"Versions": [
            version("restic/docs/a b", 12, 3, True), version("restic/docs/a b", 8, 2, False), version("restic/docs/a b", 2, 1, False),
            version("restic/docs/untouched", 2, 1, True), version("restic/docs/new", 12, 1, True)]}
        result, calls = self.run_script(versions, "--restore-overwritten", "2026-01-09T00:00:00")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["do"], "copy-object")
        self.assertIn("bucket/restic/docs/a%20b?versionId=restic/docs/a b-2", calls[0]["args"])

    def test_refuses_the_role_of_the_mac(self):
        result, calls = self.run_script(self.deleted, arn="arn:aws:sts::111122223333:assumed-role/backup-tool-mac/x")
        self.assertIn("not an SSO login", result.stderr)
        self.assertEqual(calls, [])

    def test_refuses_a_time_it_does_not_understand(self):
        result, _ = self.run_script(self.deleted, "--since", "yesterday")
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
