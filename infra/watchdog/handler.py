"""Backup watchdog: the alarm that does not depend on the Mac.

Every notification of BackupTool leaves from the Mac. If the Mac breaks, is stolen or
stays off, nothing arrives and the silence looks like good news. This function runs
in AWS once a day, looks at the newest object of each backup, and writes to Slack when
one is older than STALE_DAYS. Once a week it also says it is alive, so that its own
silence is noticed too.

Stateless on purpose: an alert repeats on the day the backup crosses the limit and then
every 7 days, never every day.
"""

import datetime
import json
import os
import urllib.request

SLACK_PREFIX = "https://hooks.slack.com/services/"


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


def plan(ages, stale_days, weekday, heartbeat_weekday):
    """Messages to send today.

    ages: label -> age in days of the newest backup (float), or None if none exists.
    weekday: today, 1 = Monday ... 7 = Sunday (ISO).
    """
    messages = []
    for label in sorted(ages):
        age = ages[label]
        if age is None:
            if weekday == heartbeat_weekday:
                messages.append(f":warning: Backup watchdog: no backup of *{escape(label)}* found in S3.")
            continue
        days = int(age)
        if days >= stale_days and (days - stale_days) % 7 == 0:
            messages.append(f":rotating_light: Backup watchdog: the last backup of *{escape(label)}* "
                            f"arrived {days} days ago. Is the Mac on?")
    if not messages and weekday == heartbeat_weekday:
        messages.append(f":white_check_mark: Backup watchdog is running: every backup arrived "
                        f"in the last {stale_days} days.")
    return messages


def post(webhook, text):
    if not webhook.startswith(SLACK_PREFIX):
        raise RuntimeError("the webhook is not a Slack incoming webhook")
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

    s3 = boto3.client("s3")
    ages = {}
    for label, target in targets.items():
        latest = newest(s3, target["bucket"], target["prefix"])
        ages[label] = None if latest is None else (now - latest).total_seconds() / 86400

    messages = plan(ages, stale_days, now.isoweekday(), heartbeat)
    if messages:
        webhook = boto3.client("ssm").get_parameter(
            Name=os.environ["WEBHOOK_PARAMETER"], WithDecryption=True)["Parameter"]["Value"]
        for text in messages:
            post(webhook, text)
    print(json.dumps({"checked": len(ages), "sent": len(messages)}))
    return {"sent": len(messages)}
