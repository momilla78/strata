import unittest

from handler import escape, plan, post


class PlanTests(unittest.TestCase):
    def test_quiet_when_recent_and_not_heartbeat_day(self):
        self.assertEqual(plan({"posta": 0.5, "claude": 1.2}, 3, weekday=2, heartbeat_weekday=4), [])

    def test_heartbeat_once_a_week(self):
        messages = plan({"posta": 0.5}, 3, weekday=4, heartbeat_weekday=4)
        self.assertEqual(len(messages), 1)
        self.assertIn("running", messages[0])

    def test_stale_alert_on_day_three_then_weekly(self):
        alert = lambda age: plan({"posta": age}, 3, weekday=2, heartbeat_weekday=4)
        self.assertEqual(alert(2.9), [])
        self.assertEqual(len(alert(3.1)), 1)
        self.assertEqual(alert(4.5), [])
        self.assertEqual(len(alert(10.2)), 1)

    def test_stale_replaces_the_all_good_heartbeat(self):
        messages = plan({"posta": 3.5, "claude": 0.2}, 3, weekday=4, heartbeat_weekday=4)
        self.assertEqual(len(messages), 1)
        self.assertIn("posta", messages[0])

    def test_missing_backup_reported_weekly(self):
        self.assertEqual(plan({"posta": None}, 3, weekday=2, heartbeat_weekday=4), [])
        self.assertIn("no backup", plan({"posta": None}, 3, weekday=4, heartbeat_weekday=4)[0])

    def test_labels_are_escaped(self):
        self.assertEqual(escape("<!channel> & x"), "&lt;!channel&gt; &amp; x")

    def test_only_slack_webhooks(self):
        with self.assertRaises(RuntimeError):
            post("https://evil.example.com/services/x", "hi")


if __name__ == "__main__":
    unittest.main()
