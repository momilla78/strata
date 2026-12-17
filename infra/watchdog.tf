# The watchdog: an alarm that does not depend on the Mac (see watchdog/handler.py).
# Once a day a small function looks at the newest backup of each job; if one is older
# than var.watchdog_stale_days it writes to Slack, and once a week it says it is alive. It
# also counts the objects deleted in the last day, looks for backups that did not reach the
# vault account, and an alarm emails when it fails.
#
# The Slack webhook is not in Terraform (it would end up in the state): you create it
# for a dedicated channel and store it by hand as an SSM SecureString named
# var.watchdog_webhook_parameter. Standard parameters are free.
# Then check that a message really arrives: the function checks the shape of the URL at every
# run, but writes only once a week or when something is wrong. This sends one with the value
# as it is stored, without showing it. It must print "ok", and the message must be in the channel:
#
#   printf 'url = "%s"\n' "$(aws ssm get-parameter --profile backup-tool --region eu-central-1 --name /backup-tool/watchdog-slack-webhook --with-decryption --query Parameter.Value --output text)" | curl -sS -K - --json '{"text":"Backup watchdog: test message"}'

locals {
  watchdog_name = "backup-tool-watchdog"
  # The buckets where the Mac can delete: the ones worth watching.
  watchdog_buckets = { for k in ["critico", "restic"] : k => aws_s3_bucket.this[k] }
  watchdog_targets = {
    for label, target in var.watchdog_targets : label => {
      bucket = aws_s3_bucket.this[target.bucket].id
      prefix = target.prefix
    }
  }
  # What must also be in the vault, and after how many days it is late: the daily backups are
  # replicated within minutes, the archive is copied by hand (scripts/copy-to-vault.py).
  watchdog_vault = !var.watchdog_checks_vault ? {} : {
    restic  = { prefixes = [""], days = 1 }
    critico = { prefixes = [""], days = 1 }
    archive = { prefixes = concat([for j in var.vault_archive_jobs : "archive/${j}/"], ["history/yearly/", "recovery-kit/"]), days = 14 }
  }
}

data "archive_file" "watchdog" {
  type        = "zip"
  source_file = "${path.module}/watchdog/handler.py"
  output_path = "${path.module}/.terraform/watchdog.zip"
}

data "aws_iam_policy_document" "watchdog_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "watchdog" {
  name               = local.watchdog_name
  assume_role_policy = data.aws_iam_policy_document.watchdog_trust.json
}

# Read only: it lists the backup buckets and reads its webhook. It cannot read, write or
# delete a single backup object.
data "aws_iam_policy_document" "watchdog" {
  statement {
    sid       = "ListBackups"
    actions   = ["s3:ListBucket", "s3:ListBucketVersions"]
    resources = [for b in local.watchdog_buckets : b.arn]
  }

  dynamic "statement" {
    for_each = length(local.watchdog_vault) > 0 ? [1] : []
    content {
      sid     = "CompareWithTheVault"
      actions = ["s3:ListBucket"]
      resources = concat([aws_s3_bucket.this["archive"].arn],
      [for k in keys(local.watchdog_vault) : "arn:aws:s3:::backup-vault-${k}-${var.vault_account_id}"])
    }
  }

  statement {
    sid       = "ReadWebhook"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.region}:${var.account_id}:parameter${var.watchdog_webhook_parameter}"]
  }

  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.watchdog.arn}:*"]
  }
}

resource "aws_iam_role_policy" "watchdog" {
  name   = local.watchdog_name
  role   = aws_iam_role.watchdog.id
  policy = data.aws_iam_policy_document.watchdog.json
}

resource "aws_cloudwatch_log_group" "watchdog" {
  name              = "/aws/lambda/${local.watchdog_name}"
  retention_in_days = 14
}

resource "aws_lambda_function" "watchdog" {
  function_name    = local.watchdog_name
  description      = "Writes to Slack when a backup has not arrived for days"
  role             = aws_iam_role.watchdog.arn
  runtime          = "python3.13"
  handler          = "handler.handler"
  filename         = data.archive_file.watchdog.output_path
  source_code_hash = data.archive_file.watchdog.output_base64sha256
  memory_size      = 128
  timeout          = 60

  environment {
    variables = {
      TARGETS           = jsonencode(local.watchdog_targets)
      STALE_DAYS        = tostring(var.watchdog_stale_days)
      HEARTBEAT_WEEKDAY = tostring(var.watchdog_heartbeat_weekday)
      WEBHOOK_PARAMETER = var.watchdog_webhook_parameter
      DELETE_BUCKETS    = jsonencode({ for k, b in local.watchdog_buckets : k => b.id })
      DELETE_ALERT      = tostring(var.watchdog_delete_alert)
      VAULT = jsonencode({ for k, v in local.watchdog_vault : k => merge(v, {
        source = aws_s3_bucket.this[k].id
        vault  = "backup-vault-${k}-${var.vault_account_id}"
      }) })
    }
  }

  lifecycle {
    precondition {
      condition     = !var.watchdog_checks_vault || (can(regex("^[0-9]{12}$", var.vault_account_id)) && length(var.vault_archive_jobs) > 0)
      error_message = "watchdog_checks_vault needs vault_account_id and vault_archive_jobs (infra/.env.local)."
    }
  }

  depends_on = [aws_cloudwatch_log_group.watchdog, aws_iam_role_policy.watchdog]
}

resource "aws_cloudwatch_event_rule" "watchdog" {
  name                = local.watchdog_name
  description         = "Daily run of the backup watchdog"
  schedule_expression = "cron(0 8 * * ? *)" # 08:00 UTC, after the night's backups
}

resource "aws_cloudwatch_event_target" "watchdog" {
  rule = aws_cloudwatch_event_rule.watchdog.name
  arn  = aws_lambda_function.watchdog.arn
}

resource "aws_lambda_permission" "watchdog" {
  statement_id  = "AllowDailyRule"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.watchdog.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.watchdog.arn
}

# Who watches the watchdog: if it fails (Slack refuses the webhook, a permission is missing)
# its own message cannot arrive, so CloudWatch sends an email instead. The address gets a
# message from AWS to confirm the subscription, once.
resource "aws_sns_topic" "watchdog" {
  name = "${local.watchdog_name}-errors"
}

resource "aws_sns_topic_subscription" "watchdog" {
  topic_arn = aws_sns_topic.watchdog.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "watchdog" {
  alarm_name          = "${local.watchdog_name}-errors"
  alarm_description   = "The backup watchdog failed: its Slack alerts may not be arriving"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.watchdog.function_name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.watchdog.arn]
}
