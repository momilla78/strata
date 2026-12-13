# The watchdog: an alarm that does not depend on the Mac (see watchdog/handler.py).
# Once a day a small function looks at the newest backup of each job; if one is older
# than var.watchdog_stale_days it writes to Slack, and once a week it says it is alive.
#
# The Slack webhook is not in Terraform (it would end up in the state): you create it
# for a dedicated channel and stores it by hand as an SSM SecureString named
# var.watchdog_webhook_parameter. Standard parameters are free.

locals {
  watchdog_name = "backup-tool-watchdog"
  watchdog_targets = {
    for label, target in var.watchdog_targets : label => {
      bucket = aws_s3_bucket.this[target.bucket].id
      prefix = target.prefix
    }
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
    actions   = ["s3:ListBucket"]
    resources = distinct([for t in var.watchdog_targets : aws_s3_bucket.this[t.bucket].arn])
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
