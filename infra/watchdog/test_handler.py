import contextlib
import datetime
import io
import os
import types
import unittest
from unittest import mock

import handler
from handler import check_webhook, deleted_since, escape, not_in_vault, plan, post

# In parts: secret scanners take the whole string for a real webhook.
WEBHOOK = "https://hooks.slack.com/" + "services/T000/B000/abcDEF123"


class PlanTests(unittest.TestCase):
    def test_quiet_when_recent_and_not_heartbeat_day(self):
        self.assertEqual(plan({"posta": 0.5, "claude": 1.2}, 3, weekday=2, heartbeat_weekday=4), [])

    def test_heartbeat_once_a_week(self):
        messages = plan({"posta": 0.5}, 3, weekday=4, heartbeat_weekday=4)
        self.assertEqual(len(messages), 1)
        self.assertIn("running", messages[0])

    def test_stale_alert_every_day_from_day_three(self):
        alert = lambda age: plan({"posta": age}, 3, weekday=2, heartbeat_weekday=4)
        self.assertEqual(alert(2.9), [])
        self.assertEqual(len(alert(3.1)), 1)
        self.assertEqual(len(alert(4.5)), 1)
        self.assertEqual(len(alert(10.2)), 1)

    def test_stale_replaces_the_all_good_heartbeat(self):
        messages = plan({"posta": 3.5, "claude": 0.2}, 3, weekday=4, heartbeat_weekday=4)
        self.assertEqual(len(messages), 1)
        self.assertIn("posta", messages[0])

    def test_missing_backup_reported_every_day(self):
        for weekday in (2, 4):
            messages = plan({"posta": None}, 3, weekday=weekday, heartbeat_weekday=4)
            self.assertEqual(len(messages), 1)
            self.assertIn("no backup", messages[0])

    def test_mass_delete_alert_only_above_the_limit(self):
        alert = lambda count, limit: plan({"posta": 0.5}, 3, 2, 4, {"restic": count}, limit)
        self.assertEqual(alert(100, 100), [])
        self.assertIn("101 objects deleted", alert(101, 100)[0])
        self.assertEqual(alert(5000, 0), [])  # 0: only measured, in the log

    def test_counts_the_delete_markers_of_the_last_day(self):
        now = datetime.datetime(2026, 1, 10, tzinfo=datetime.timezone.utc)
        hours = lambda n: {"LastModified": now - datetime.timedelta(hours=n)}

        class S3:
            def get_paginator(self, name):
                assert name == "list_object_versions"
                return self

            def paginate(self, Bucket):
                return [{"DeleteMarkers": [hours(1), hours(30)]}, {"Versions": [hours(1)]}, {"DeleteMarkers": [hours(23)]}]

        self.assertEqual(deleted_since(S3(), "b", now - datetime.timedelta(days=1)), 2)

    def test_counts_what_did_not_reach_the_vault_in_time(self):
        day = lambda n: datetime.datetime(2026, 1, n, tzinfo=datetime.timezone.utc)
        source = {"restic/a/data/1": (5, day(1)), "restic/a/data/2": (5, day(1)), "restic/a/index/3": (5, day(1)),
                  "restic/a/data/new": (5, day(9)), "restic/a/locks/x": (1, day(1))}
        vault = {"restic/a/data/1": (5, day(1)), "restic/a/index/3": (4, day(1))}
        self.assertEqual(not_in_vault(source, vault, day(8)), 2)  # one missing, one of another size
        self.assertEqual(not_in_vault(source, source, day(10)), 0)

    def test_a_late_vault_is_an_alert_and_replaces_the_heartbeat(self):
        late = plan({"posta": 0.5}, 3, 4, 4, vault={"restic": (3, 1), "archive": (0, 14)})
        self.assertEqual(len(late), 1)
        self.assertIn("3 objects of *restic* are not in the vault", late[0])
        self.assertIn("running", plan({"posta": 0.5}, 3, 4, 4, vault={"restic": (0, 1)})[0])

    def test_labels_are_escaped(self):
        self.assertEqual(escape("<!channel> & x"), "&lt;!channel&gt; &amp; x")

    def test_only_slack_webhooks(self):
        with self.assertRaises(RuntimeError):
            post("https://evil.example.com/services/x", "hi")

    def test_only_a_whole_webhook_url_and_never_shown(self):
        check_webhook(WEBHOOK)
        for bad in ("", "\x1b[D\x1b[D" + WEBHOOK, WEBHOOK + "\n", " " + WEBHOOK, WEBHOOK + "\x1b[D", WEBHOOK + "/more",
                    WEBHOOK.replace("https", "http"), WEBHOOK.rsplit("/", 1)[0], WEBHOOK + "?x=1"):
            with self.assertRaises(RuntimeError) as caught:
                check_webhook(bad)
            self.assertNotIn("hooks.slack.com", str(caught.exception))
            self.assertNotIn("abcDEF123", str(caught.exception))


class HandlerTests(unittest.TestCase):
    """A whole run, with a fake AWS and a fake Slack."""

    def run_handler(self, stored):
        calls, sent, output = [], [], io.StringIO()

        class AWS:
            def __init__(self, service):
                self.service = service

            def get_parameter(self, Name, WithDecryption):
                calls.append("ssm")
                return {"Parameter": {"Value": stored}}

            def get_paginator(self, name):
                calls.append("s3")
                return self

            def paginate(self, **_):
                return [{"Contents": [{"LastModified": datetime.datetime.now(datetime.timezone.utc)}]}]

        quiet_day = datetime.datetime.now(datetime.timezone.utc).isoweekday() % 7 + 1  # tomorrow, whatever the hour
        environment = {"TARGETS": '{"posta": {"bucket": "b", "prefix": "p"}}', "WEBHOOK_PARAMETER": "/w",
                       "HEARTBEAT_WEEKDAY": str(quiet_day)}
        error = None
        with mock.patch.dict("sys.modules", boto3=types.SimpleNamespace(client=AWS)), \
                mock.patch.dict(os.environ, environment, clear=True), \
                mock.patch.object(handler, "post", lambda webhook, text: sent.append(text)), \
                contextlib.redirect_stdout(output):
            try:
                handler.handler({}, None)
            except RuntimeError as caught:
                error = str(caught)
        return calls, sent, output.getvalue(), error

    def test_a_bad_webhook_fails_the_run_even_with_nothing_to_send(self):
        calls, sent, output, error = self.run_handler("\x1b[D\x1b[D" + WEBHOOK)
        self.assertEqual((calls, sent, output), (["ssm"], [], ""))  # before the S3 checks
        self.assertNotIn("abcDEF123", error)

    def test_a_good_webhook_is_read_on_a_quiet_day_and_not_printed(self):
        calls, sent, output, error = self.run_handler(WEBHOOK)
        self.assertEqual((calls, sent, error), (["ssm", "s3"], [], None))
        self.assertNotIn("abcDEF123", output)


if __name__ == "__main__":
    unittest.main()
