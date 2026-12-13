# What the Mac may do, and nothing more. The role that carries it, backup-tool-mac, and
# its trust through IAM Roles Anywhere are in roles_anywhere.tf.

data "aws_iam_policy_document" "backup_client" {
  statement {
    sid       = "ListBuckets"
    actions   = ["s3:ListBucket", "s3:ListBucketMultipartUploads"]
    resources = [for b in aws_s3_bucket.this : b.arn]
  }

  # Read only: the old versions that prune, retention and the history rotation leave for a
  # while are billed, and the app's storage summary must count them to show the real size.
  statement {
    sid       = "ListOldVersions"
    actions   = ["s3:ListBucketVersions"]
    resources = [for b in aws_s3_bucket.this : b.arn]
  }

  statement {
    sid = "ReadWriteObjects"
    actions = [
      "s3:GetObject", "s3:PutObject", "s3:RestoreObject",
      "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts",
    ]
    resources = [for b in aws_s3_bucket.this : "${b.arn}/*"]
  }

  # Deleting is needed by restic prune and by Critico retention, never on the archive:
  # even stolen credentials cannot remove what is in Deep Archive.
  statement {
    sid       = "DeleteOnlyWhereRetentionApplies"
    actions   = ["s3:DeleteObject"]
    resources = ["${aws_s3_bucket.this["restic"].arn}/*", "${aws_s3_bucket.this["critico"].arn}/*"]
  }

  statement {
    sid       = "NeverBypassObjectLock"
    effect    = "Deny"
    actions   = ["s3:BypassGovernanceRetention", "s3:DeleteObjectVersion", "s3:PutObjectRetention", "s3:PutBucketObjectLockConfiguration"]
    resources = [aws_s3_bucket.this["archive"].arn, "${aws_s3_bucket.this["archive"].arn}/*"]
  }
}

resource "aws_iam_policy" "backup_client" {
  name        = "backup-tool-client"
  description = "Permissions of the BackupTool app on the Mac"
  policy      = data.aws_iam_policy_document.backup_client.json
}
