# The daily backups (restic, critico) are in S3 Standard: S3 copies every new object into the
# vault by itself, in Glacier Instant Retrieval. The source buckets have no Object Lock, so the
# copies take the default lock of the vault (COMPLIANCE, var.daily_lock_days).
#
# Deletes are copied too, as delete markers: without them every pack that restic prune removes
# would stay in the vault for ever. A marker hides an object and deletes nothing; the version
# below it stays for 90 days. Deletes of a precise version are never replicated.
#
# If the replication fails, the lifecycle of the source bucket also stops expiring the objects
# that did not get through. The watchdog (infra/watchdog) compares the two sides every day.

data "aws_iam_policy_document" "replication_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_iam_role" "replication" {
  provider           = aws.backup
  name               = "backup-vault-replication"
  description        = "S3 Replication of the daily backups into the vault account"
  assume_role_policy = data.aws_iam_policy_document.replication_trust.json
}

data "aws_iam_policy_document" "replication" {
  statement {
    sid       = "ReadTheRules"
    actions   = ["s3:GetReplicationConfiguration", "s3:ListBucket"]
    resources = [for b in local.daily : "arn:aws:s3:::backup-tool-${b}-${var.account_id}"]
  }

  statement {
    sid       = "ReadTheBackups"
    actions   = ["s3:GetObjectVersionForReplication", "s3:GetObjectVersionAcl", "s3:GetObjectVersionTagging"]
    resources = [for b in local.daily : "arn:aws:s3:::backup-tool-${b}-${var.account_id}/*"]
  }

  statement {
    sid       = "AddToTheVault"
    actions   = ["s3:ReplicateObject", "s3:ReplicateDelete"]
    resources = [for b in local.daily : "${aws_s3_bucket.vault[b].arn}/*"]
  }
}

resource "aws_iam_role_policy" "replication" {
  provider = aws.backup
  name     = "backup-vault-replication"
  role     = aws_iam_role.replication.id
  policy   = data.aws_iam_policy_document.replication.json
}

resource "aws_s3_bucket_replication_configuration" "daily" {
  for_each = local.daily
  provider = aws.backup
  bucket   = "backup-tool-${each.key}-${var.account_id}"
  role     = aws_iam_role.replication.arn

  rule {
    id       = "to-the-vault"
    status   = "Enabled"
    priority = 1
    filter {}

    delete_marker_replication {
      status = "Enabled"
    }

    destination {
      bucket        = aws_s3_bucket.vault[each.key].arn
      storage_class = "GLACIER_IR"
    }
  }

  # The first object must find the lock and the permission already there.
  depends_on = [
    aws_iam_role_policy.replication, aws_s3_bucket_object_lock_configuration.vault,
    aws_s3_bucket_ownership_controls.vault, aws_s3_bucket_policy.vault,
  ]
}
