#!/usr/bin/env python3
"""Copies into the vault account (infra/vault) the backups it does not have yet.

    source infra/.env.local
    aws sso login --profile backup-tool
    scripts/copy-to-vault.py archive            # dry run: what is missing, and what it costs
    scripts/copy-to-vault.py archive --apply    # does it, after a confirmation

  archive   the jobs of TF_VAR_vault_archive_jobs, the yearly history and the recovery kit.
            They are in Deep Archive, which S3 Replication skips. The first --apply asks AWS
            for temporary copies (Bulk, up to 48 hours); run it again when they are ready,
            and it copies them. Run it after every new archive upload
  daily     the restic and critico buckets: once, after the first `terraform apply`, for what
            was there before the replication. New objects arrive by themselves

Every copy keeps its storage class: Deep Archive for bundles, Standard for the small file lists
a restore needs at once, Glacier Instant Retrieval for the daily backups. It is checked on AWS
afterwards: same size, same checksum, COMPLIANCE lock. Nothing passes through this Mac, and
nothing is ever deleted: the role can only read the backups and add to the vault.

It can be stopped and run again: what is already in the vault is skipped. Needs only aws.
"""

import argparse
import concurrent.futures
import datetime
import json
import os
import subprocess
import sys
import threading
import urllib.parse

PART = 64 * 1024 * 1024  # the app's part size (ResumableUploader): same parts, same checksum
SINGLE_COPY_LIMIT = 5 * 1024 ** 3  # CopyObject stops here; above, parts
WORKERS = 8
# Frankfurt prices, USD.
DEEP_ARCHIVE_MONTH, STANDARD_MONTH, INSTANT_MONTH, BULK_RETRIEVAL = 0.0018, 0.0245, 0.005, 0.005


class CopyError(Exception):
    pass


class Aws:
    """The aws command with the copy role, renewed before it expires (one hour at most)."""

    def __init__(self, role):
        self.role = role
        self.lock = threading.Lock()
        self.env = None
        self.expires = None

    def credentials(self):
        with self.lock:
            now = datetime.datetime.now(datetime.timezone.utc)
            if self.env is None or (self.expires - now).total_seconds() < 600:
                answer = self._call(["sts", "assume-role", "--role-arn", self.role, "--role-session-name", "copy-to-vault"],
                                    dict(os.environ, AWS_PROFILE=os.environ.get("AWS_PROFILE", "backup-tool")))
                keys = answer["Credentials"]
                self.env = {k: v for k, v in os.environ.items() if k != "AWS_PROFILE"}
                self.env.update(AWS_ACCESS_KEY_ID=keys["AccessKeyId"], AWS_SECRET_ACCESS_KEY=keys["SecretAccessKey"],
                                AWS_SESSION_TOKEN=keys["SessionToken"], AWS_REGION="eu-central-1")
                self.expires = datetime.datetime.fromisoformat(keys["Expiration"].replace("Z", "+00:00"))
            return self.env

    @staticmethod
    def _call(args, env):
        result = subprocess.run(["aws", *args, "--output", "json"], env=env, capture_output=True, text=True)
        if result.returncode != 0:
            raise CopyError(result.stderr.strip()[-400:] or f"aws {args[1]} failed")
        return json.loads(result.stdout) if result.stdout.strip() else {}

    def s3(self, operation, *args):
        return self._call(["s3api", operation, *args], self.credentials())

    def objects(self, bucket, prefix):
        answer = self.s3("list-objects-v2", "--bucket", bucket, "--prefix", prefix,
                         "--optional-object-attributes", "RestoreStatus")
        return {item["Key"]: item for item in answer.get("Contents") or []}


def in_vault(source, copy):
    """Same size, and same ETag when both were written in one piece."""
    if copy is None or copy["Size"] != source["Size"]:
        return False
    etags = source.get("ETag", "").strip('"'), copy.get("ETag", "").strip('"')
    return "-" in etags[0] + etags[1] or etags[0] == etags[1]


def sort_out(sources, vault):
    """Splits what is missing from the vault: to request, being prepared, ready to copy."""
    request, preparing, ready = [], [], []
    for key in sorted(sources):
        item = sources[key]
        if "/locks/" in key or in_vault(item, vault.get(key)):
            continue
        restore = item.get("RestoreStatus") or {}
        if item.get("StorageClass", "STANDARD") not in ("DEEP_ARCHIVE", "GLACIER") or restore.get("RestoreExpiryDate"):
            ready.append(item)
        elif restore.get("IsRestoreInProgress"):
            preparing.append(item)
        else:
            request.append(item)
    return request, preparing, ready


def copy(aws, pool, source_bucket, vault_bucket, item, storage_class):
    """One object, copied inside AWS and then compared with the original."""
    key, size = item["Key"], item["Size"]
    source = urllib.parse.quote(f"{source_bucket}/{key}")
    before = aws.s3("head-object", "--bucket", source_bucket, "--key", key, "--checksum-mode", "ENABLED")
    target = ["--bucket", vault_bucket, "--key", key]
    if before.get("ChecksumType") == "COMPOSITE" or size > SINGLE_COPY_LIMIT:
        upload = aws.s3("create-multipart-upload", *target, "--storage-class", storage_class, "--checksum-algorithm", "SHA256",
                        "--metadata", json.dumps(before.get("Metadata") or {}))["UploadId"]
        try:
            def part(number):
                first = (number - 1) * PART
                done = aws.s3("upload-part-copy", *target, "--upload-id", upload, "--part-number", str(number),
                              "--copy-source", source, "--copy-source-range", f"bytes={first}-{min(first + PART, size) - 1}")
                return {"PartNumber": number, "ETag": done["CopyPartResult"]["ETag"],
                        "ChecksumSHA256": done["CopyPartResult"]["ChecksumSHA256"]}

            parts = list(pool.map(part, range(1, (size + PART - 1) // PART + 1)))
            aws.s3("complete-multipart-upload", *target, "--upload-id", upload,
                   "--multipart-upload", json.dumps({"Parts": parts}))
        except BaseException:
            aws.s3("abort-multipart-upload", *target, "--upload-id", upload)
            raise
    else:
        aws.s3("copy-object", *target, "--copy-source", source, "--storage-class", storage_class,
               "--checksum-algorithm", "SHA256")
    after = aws.s3("head-object", *target, "--checksum-mode", "ENABLED")
    problem = difference(before, after, storage_class)
    if problem:
        raise CopyError(problem)


def difference(before, after, storage_class):
    """What is wrong with a copy, or None."""
    if after["ContentLength"] != before["ContentLength"]:
        return f"size {after['ContentLength']} instead of {before['ContentLength']}"
    if before.get("ChecksumSHA256"):
        if after.get("ChecksumSHA256") != before["ChecksumSHA256"]:
            return "the SHA-256 is not the one of the original"
    elif "-" in before["ETag"] or after["ETag"] != before["ETag"]:
        return "the original has no SHA-256, and the ETag does not prove that the copy is the same"
    if after.get("StorageClass", "STANDARD") != storage_class:
        return f"storage class {after.get('StorageClass', 'STANDARD')} instead of {storage_class}"
    if after.get("ObjectLockMode") != "COMPLIANCE":
        return "no COMPLIANCE lock"
    return None


def gigabytes(items):
    return sum(item["Size"] for item in items) / 1e9


def areas(what, account, vault, jobs):
    """(source bucket, vault bucket, prefixes, storage class or None to keep the original's)."""
    if what == "daily":
        return [(f"backup-tool-{b}-{account}", f"backup-vault-{b}-{vault}", [f"{b}/"], "GLACIER_IR") for b in ("restic", "critico")]
    prefixes = [f"archive/{job}/" for job in jobs] + ["history/yearly/", "recovery-kit/"]
    return [(f"backup-tool-archive-{account}", f"backup-vault-archive-{vault}", prefixes, None)]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=["archive", "daily"])
    parser.add_argument("--apply", action="store_true", help="do it: without this nothing changes")
    parser.add_argument("--days", type=int, default=5, choices=range(1, 31), metavar="N",
                        help="how long AWS keeps the temporary copies of Deep Archive objects (default 5)")
    args = parser.parse_args()
    try:
        account, vault = os.environ["TF_VAR_account_id"], os.environ["TF_VAR_vault_account_id"]
        jobs = json.loads(os.environ.get("TF_VAR_vault_archive_jobs", "[]"))
    except KeyError as missing:
        sys.exit(f"{missing.args[0]} is not set: source infra/.env.local")
    if args.what == "archive" and not jobs:
        sys.exit("TF_VAR_vault_archive_jobs is empty: source infra/.env.local")
    aws = Aws(f"arn:aws:iam::{vault}:role/backup-vault-copy")

    work, totals = [], {"request": [], "preparing": [], "ready": []}
    for source_bucket, vault_bucket, prefixes, storage_class in areas(args.what, account, vault, jobs):
        for prefix in prefixes:
            request, preparing, ready = sort_out(aws.objects(source_bucket, prefix), aws.objects(vault_bucket, prefix))
            print(f"{prefix:34} missing {len(request) + len(preparing) + len(ready):5}  "
                  f"({gigabytes(request + preparing + ready):8.2f} GB): {len(request)} to request from Deep Archive, "
                  f"{len(preparing)} being prepared, {len(ready)} ready to copy")
            work.append((source_bucket, vault_bucket, storage_class, request, ready))
            for name, items in (("request", request), ("preparing", preparing), ("ready", ready)):
                totals[name] += items
    missing = totals["request"] + totals["preparing"] + totals["ready"]
    if not missing:
        print("The vault has everything.")
        return 0

    rate = INSTANT_MONTH if args.what == "daily" else DEEP_ARCHIVE_MONTH
    asked = gigabytes(totals["request"])
    print(f"Cost: about ${gigabytes(missing) * rate:.2f} a month for what is missing; now ${asked * BULK_RETRIEVAL:.2f} to "
          f"retrieve it and ${asked * STANDARD_MONTH * args.days / 30:.2f} for {args.days} days of temporary copies.")
    print("What enters the vault cannot be deleted until its lock ends, by anyone.")
    if not args.apply:
        print("Dry run: nothing was changed. Add --apply to do it.")
        return 0
    if input("Type yes to go on: ") != "yes":
        sys.exit("Stopped, nothing was changed.")

    problems = []
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as objects, concurrent.futures.ThreadPoolExecutor(WORKERS) as parts:
        def attempt(label, key, action):
            try:
                action()
            except CopyError as error:
                problems.append(f"{key}: {error}")
                print(f"  ❌ {key}: {error}", file=sys.stderr)
            else:
                print(f"  {label}  {key}")

        running = []
        for source_bucket, vault_bucket, storage_class, request, ready in work:
            for item in request:
                running.append(objects.submit(attempt, "requested", item["Key"], lambda b=source_bucket, i=item: aws.s3(
                    "restore-object", "--bucket", b, "--key", i["Key"], "--restore-request",
                    json.dumps({"Days": args.days, "GlacierJobParameters": {"Tier": "Bulk"}}))))
            for item in ready:
                kept = storage_class or item.get("StorageClass", "STANDARD")
                running.append(objects.submit(attempt, "copied and checked", item["Key"],
                                              lambda s=source_bucket, v=vault_bucket, i=item, c=kept: copy(aws, parts, s, v, i, c)))
        for future in running:
            future.result()
    if totals["request"] or totals["preparing"]:
        print(f"Deep Archive needs up to 48 hours: run this again then, within {args.days} days.")
    if problems:
        sys.exit(f"{len(problems)} objects failed (above). Run it again: only what is missing is done.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
