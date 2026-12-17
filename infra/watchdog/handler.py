"""Backup watchdog: the alarm that does not depend on the Mac.

Every notification of BackupTool leaves from the Mac. If the Mac breaks, is stolen or
stays off, nothing arrives and the silence looks like good news. This function runs
in AWS once a day, looks at the newest object of each backup, and writes to Slack when
one is older than STALE_DAYS. Once a week it also says it is alive, so that its own
silence is noticed too.

It also counts the objects deleted in the last day: a restic prune or a retention deletes
a few, stolen credentials would delete them all. Above DELETE_ALERT it writes to Slack; the
old versions are kept for a while, so there is time to run scripts/undelete.sh.

With a vault account (infra/vault) it compares the two sides: an object that is not in the
vault after some days means that the replication fails, or that nobody ran copy-to-vault.py.

Stateless on purpose: while something is wrong, its alert comes back every day.
"""

import datetime
import json
import os
import re
import urllib.request

WEBHOOK = re.compile(r"https://hooks\.slack\.com/services/T[A-Z0-9]+/B[A-Z0-9]+/[A-Za-z0-9]+")


def escape(text):
    """Slack treats &, < and > as markup: escaped, a label cannot inject links or @channel."""
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def newest(s3, bucket, prefix):
    """LastModified of the newest object under prefix, or None if there is none."""
    latest = None
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        for item in page.get("Contents", []):
            if latest is None or item["LastModified"] > latest:
                latest = item["LastModified"]
    return latest


def deleted_since(s3, bucket, since):
    """How many objects were deleted (delete markers created) in bucket after since."""
    count = 0
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=bucket):
        count += sum(1 for marker in page.get("DeleteMarkers", []) if marker["LastModified"] >= since)
    return count


def sizes(s3, bucket, prefix):
    """Key -> (size, LastModified) of the current objects under prefix."""
    return {item["Key"]: (item["Size"], item["LastModified"])
            for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix)
            for item in page.get("Contents", [])}


def not_in_vault(source, vault, before):
    """How many objects written before that time the vault does not have, or has in another
    size. restic's locks come and go at every run."""
    return sum(1 for key, (size, modified) in source.items()
               if modified < before and "/locks/" not in key and vault.get(key, (None,))[0] != size)


def plan(ages, stale_days, weekday, heartbeat_weekday, deleted=None, delete_alert=0, vault=None):
    """Messages to send today.

    ages: label -> age in days of the newest backup (float), or None if none exists.
    weekday: today, 1 = Monday ... 7 = Sunday (ISO).
    deleted: bucket label -> objects deleted in the last day; delete_alert: more than this is
    an alert, 0 only measures.
    vault: bucket label -> (objects missing from the vault, after how many days).
    """
    messages = []
    for label in sorted(ages):
        age = ages[label]
        if age is None:
            messages.append(f":warning: Backup watchdog: no backup of *{escape(label)}* found in S3.")
            continue
        days = int(age)
        if days >= stale_days:
            messages.append(f":rotating_light: Backup watchdog: the last backup of *{escape(label)}* "
                            f"arrived {days} days ago. Is the Mac on?")
    for label, count in sorted((deleted or {}).items()):
        if 0 < delete_alert < count:
            messages.append(f":rotating_light: Backup watchdog: {count} objects deleted in the *{escape(label)}* "
                            f"bucket in the last day, far more than usual. If it was not you, see "
                            f"\"If the backups were deleted\" in RECOVERY.md.")
    for label, (count, days) in sorted((vault or {}).items()):
        if count:
            messages.append(f":rotating_light: Backup watchdog: {count} objects of *{escape(label)}* are not in the "
                            f"vault account after {days} days. See \"The vault copy is late\" in RECOVERY.md.")
    if not messages and weekday == heartbeat_weekday:
        messages.append(f":white_check_mark: Backup watchdog is running: every backup arrived "
                        f"in the last {stale_days} days.")
    return messages


def check_webhook(webhook):
    """Refuses anything but a whole Slack webhook URL. The value is a credential: never shown."""
    if not WEBHOOK.fullmatch(webhook):
        raise RuntimeError("the stored webhook is not a Slack incoming webhook URL: store it again "
                           "(a paste can add characters that are not visible)")


def post(webhook, text):
    check_webhook(webhook)
    request = urllib.request.Request(webhook, data=json.dumps({"text": text}).encode(),
                                     headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            status = response.status
    except Exception as error:
        # The URL is a credential: report the kind of failure, never the exception text.
        raise RuntimeError(f"Slack post failed: {type(error).__name__}") from None
    if status != 200:
        raise RuntimeError(f"Slack answered HTTP {status}")


def handler(event, context):
    import boto3  # provided by the Lambda runtime; imported here so tests run without it

    targets = json.loads(os.environ["TARGETS"])  # label -> {"bucket": ..., "prefix": ...}
    stale_days = int(os.environ.get("STALE_DAYS", "3"))
    heartbeat = int(os.environ.get("HEARTBEAT_WEEKDAY", "4"))
    now = datetime.datetime.now(datetime.timezone.utc)

    # At every run, before anything else: read only when there is something to say, a bad
    # value stayed hidden until the first alert. A failure here raises the email alarm.
    webhook = boto3.client("ssm").get_parameter(
        Name=os.environ["WEBHOOK_PARAMETER"], WithDecryption=True)["Parameter"]["Value"]
    check_webhook(webhook)

    s3 = boto3.client("s3")
    ages = {}
    for label, target in targets.items():
        latest = newest(s3, target["bucket"], target["prefix"])
        ages[label] = None if latest is None else (now - latest).total_seconds() / 86400

    buckets = json.loads(os.environ.get("DELETE_BUCKETS", "{}"))  # label -> bucket
    yesterday = now - datetime.timedelta(days=1)
    deleted = {label: deleted_since(s3, bucket, yesterday) for label, bucket in buckets.items()}

    vault = {}
    for label, area in json.loads(os.environ.get("VAULT", "{}")).items():
        before = now - datetime.timedelta(days=area["days"])
        vault[label] = (sum(not_in_vault(sizes(s3, area["source"], prefix), sizes(s3, area["vault"], prefix), before)
                            for prefix in area["prefixes"]), area["days"])

    messages = plan(ages, stale_days, now.isoweekday(), heartbeat, deleted,
                    int(os.environ.get("DELETE_ALERT", "0")), vault)
    for text in messages:
        post(webhook, text)
    print(json.dumps({"checked": len(ages), "sent": len(messages), "deleted": deleted,
                      "not in vault": {label: count for label, (count, _) in vault.items()}}))
    return {"sent": len(messages)}
