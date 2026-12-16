"""Tests of copy-to-vault.py against a stand-in for the aws command: nothing reaches AWS."""

import importlib.util
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("copy-to-vault.py")
spec = importlib.util.spec_from_file_location("copy_to_vault", SCRIPT)
vault = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vault)
MIB = 1024 * 1024

# Objects live in buckets.json: bucket -> key -> the fields S3 would answer.
FAKE_AWS = r'''#!/usr/bin/env python3
import fcntl, json, os, sys, urllib.parse
home = os.environ["FAKE_HOME"]
args = sys.argv[1:]
opt = lambda name: args[args.index(name) + 1]
if args[0] == "sts":
    print(json.dumps({"Credentials": {"AccessKeyId": "a", "SecretAccessKey": "b", "SessionToken": "c",
                                      "Expiration": "2099-01-01T00:00:00Z"}})); sys.exit()
assert "AWS_PROFILE" not in os.environ and os.environ["AWS_SESSION_TOKEN"] == "c"
lock = open(home + "/lock", "w"); fcntl.flock(lock, fcntl.LOCK_EX)
buckets = json.load(open(home + "/buckets.json"))
with open(home + "/calls.jsonl", "a") as log: log.write(json.dumps(args[1:]) + "\n")
name, bucket = args[1], buckets.setdefault(opt("--bucket"), {})
def put(storage):
    source, key = urllib.parse.unquote(opt("--copy-source")).split("/", 1)
    new = dict(buckets[source][key], StorageClass=storage, ObjectLockMode=os.environ.get("FAKE_LOCK", "COMPLIANCE"))
    new.pop("RestoreStatus", None)
    if key.endswith(os.environ.get("FAKE_DAMAGE", "\0")): new["ChecksumSHA256"] = "other"
    bucket[opt("--key")] = new
answer = {}
if name == "list-objects-v2":
    answer = {"Contents": [dict(v, Key=k) for k, v in bucket.items() if k.startswith(opt("--prefix"))]}
elif name == "head-object":
    item = bucket[opt("--key")]; answer = dict(item, ContentLength=item["Size"])
elif name == "copy-object": put(opt("--storage-class"))
elif name == "create-multipart-upload": answer = {"UploadId": opt("--storage-class")}
elif name == "upload-part-copy":
    answer = {"CopyPartResult": {"ETag": "e", "ChecksumSHA256": "p"}}
    source, key = urllib.parse.unquote(opt("--copy-source")).split("/", 1)
    buckets.setdefault("pending", {})[opt("--key")] = source
elif name == "complete-multipart-upload":
    args += ["--copy-source", urllib.parse.quote(buckets["pending"].pop(opt("--key")) + "/" + opt("--key"))]
    put(opt("--upload-id"))
elif name == "restore-object": bucket[opt("--key")]["RestoreStatus"] = {"IsRestoreInProgress": True}
json.dump(buckets, open(home + "/buckets.json", "w")); print(json.dumps(answer))
'''


def item(size=10, storage="STANDARD", sha="s", **extra):
    return dict({"Size": size, "StorageClass": storage, "ChecksumSHA256": sha, "ChecksumType": "FULL_OBJECT",
                 "ETag": '"e"', "Metadata": {"sha256": "x"}}, **extra)


SOURCE, VAULT = "backup-tool-archive-111122223333", "backup-vault-archive-444455556666"
READY = {"RestoreStatus": {"IsRestoreInProgress": False, "RestoreExpiryDate": "2026-01-09T00:00:00Z"}}


class CopyToVaultTests(unittest.TestCase):
    def run_script(self, buckets, *args, answer="yes\n", **extra):
        with tempfile.TemporaryDirectory() as home:
            aws = pathlib.Path(home, "aws")
            aws.write_text(FAKE_AWS)
            aws.chmod(0o700)
            pathlib.Path(home, "buckets.json").write_text(json.dumps(buckets))
            env = dict(os.environ, PATH=f"{home}:{os.environ['PATH']}", FAKE_HOME=home, TF_VAR_account_id="111122223333",
                       TF_VAR_vault_account_id="444455556666", TF_VAR_vault_archive_jobs='["photos"]', **extra)
            result = subprocess.run([SCRIPT, *args], input=answer, env=env, capture_output=True, text=True)
            log = pathlib.Path(home, "calls.jsonl")
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return result, calls, json.loads(pathlib.Path(home, "buckets.json").read_text())

    def test_a_dry_run_only_reads(self):
        result, calls, _ = self.run_script({SOURCE: {"archive/photos/bundles/1": item(storage="DEEP_ARCHIVE"),
                                                     "archive/photos/manifests/1": item()}}, "archive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({c[0] for c in calls}, {"list-objects-v2"})
        self.assertIn("1 to request from Deep Archive, 0 being prepared, 1 ready", result.stdout)

    def test_asks_deep_archive_first_and_copies_what_is_ready(self):
        result, calls, buckets = self.run_script({SOURCE: {
            "archive/photos/bundles/1": item(storage="DEEP_ARCHIVE"),
            "archive/photos/bundles/2": item(storage="DEEP_ARCHIVE", **READY),
            "archive/photos/manifests/2": item(), "archive/other/manifests/3": item()}}, "archive", "--apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[c.index("--key") + 1] for c in calls if c[0] == "restore-object"], ["archive/photos/bundles/1"])
        self.assertEqual({k: v["StorageClass"] for k, v in buckets[VAULT].items()},
                         {"archive/photos/bundles/2": "DEEP_ARCHIVE", "archive/photos/manifests/2": "STANDARD"})

    def test_a_large_object_is_copied_in_the_same_parts(self):
        size = 130 * MIB
        big = item(size, "DEEP_ARCHIVE", "h-3", ChecksumType="COMPOSITE", **READY)
        result, calls, buckets = self.run_script({SOURCE: {"archive/photos/bundles/à b": big}}, "archive", "--apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        ranges = sorted(c[c.index("--copy-source-range") + 1] for c in calls if c[0] == "upload-part-copy")
        self.assertEqual(ranges, sorted([f"bytes=0-{64 * MIB - 1}", f"bytes={64 * MIB}-{128 * MIB - 1}",
                                         f"bytes={128 * MIB}-{size - 1}"]))
        self.assertIn("archive/photos/bundles/à b", buckets[VAULT])

    def test_a_copy_that_differs_or_is_not_locked_is_a_failure(self):
        source = {SOURCE: {"archive/photos/manifests/1": item(), "archive/photos/manifests/2": item()}}
        result, _, _ = self.run_script(source, "archive", "--apply", FAKE_DAMAGE="/2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("manifests/2: the SHA-256", result.stderr)
        self.assertIn("copied and checked  archive/photos/manifests/1", result.stdout)
        result, _, _ = self.run_script(source, "archive", "--apply", FAKE_LOCK="GOVERNANCE")
        self.assertIn("no COMPLIANCE lock", result.stderr)

    def test_what_is_there_is_skipped_and_no_means_no(self):
        there = {"archive/photos/manifests/1": item()}
        result, _, _ = self.run_script({SOURCE: there, VAULT: there}, "archive", "--apply")
        self.assertIn("The vault has everything", result.stdout)
        result, calls, _ = self.run_script({SOURCE: there}, "archive", "--apply", answer="no\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual({c[0] for c in calls}, {"list-objects-v2"})

    def test_the_daily_backups_go_to_instant_retrieval_without_locks(self):
        result, _, buckets = self.run_script({"backup-tool-restic-111122223333": {
            "restic/docs/data/a": item(), "restic/docs/locks/x": item()}}, "daily", "--apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        copied = buckets["backup-vault-restic-444455556666"]
        self.assertEqual({k: v["StorageClass"] for k, v in copied.items()}, {"restic/docs/data/a": "GLACIER_IR"})

    def test_without_a_checksum_only_a_single_piece_etag_is_proof(self):
        head = lambda etag, **extra: dict({"ContentLength": 1, "ETag": etag, "ObjectLockMode": "COMPLIANCE"}, **extra)
        self.assertIsNone(vault.difference(head("a"), head("a"), "STANDARD"))
        self.assertIsNotNone(vault.difference(head("a"), head("b"), "STANDARD"))
        self.assertIsNotNone(vault.difference(head("a-2"), head("a-2"), "STANDARD"))


if __name__ == "__main__":
    unittest.main()
