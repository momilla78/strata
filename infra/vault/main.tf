# Two kinds of copy, because S3 Replication skips objects in Deep Archive, live and in batch:
#   archive          pulled by scripts/copy-to-vault.py after an archive changes (a few times a
#                    year): AWS restores the bundles for some days, the role below copies them
#   restic, critico  replicated by S3 as they arrive (replication.tf)
# https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-what-is-isnot-replicated.html

locals {
  source_bucket = "backup-tool-archive-${var.account_id}"
  # Bundles and file lists of the chosen jobs, the yearly full copies, and the kit to open them.
  source_prefixes = concat([for j in var.vault_archive_jobs : "archive/${j}/*"], ["history/yearly/*", "recovery-kit/*"])
  # Daily backups, copied once by the same script for what was there before the replication.
  daily         = toset(["restic", "critico"])
  readable      = concat([for p in local.source_prefixes : "arn:aws:s3:::${local.source_bucket}/${p}"], [for b in local.daily : "arn:aws:s3:::backup-tool-${b}-${var.account_id}/*"])
  listable      = concat(["arn:aws:s3:::${local.source_bucket}"], [for b in local.daily : "arn:aws:s3:::backup-tool-${b}-${var.account_id}"])
  vault_buckets = { for k in ["archive", "restic", "critico"] : k => "backup-vault-${k}-${var.vault_account_id}" }
}

resource "aws_s3_bucket" "vault" {
  for_each            = local.vault_buckets
  bucket              = each.value
  object_lock_enabled = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "vault" {
  for_each                = aws_s3_bucket.vault
  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# With ACLs off, what the other account writes here belongs to this one.
resource "aws_s3_bucket_ownership_controls" "vault" {
  for_each = aws_s3_bucket.vault
  bucket   = each.value.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "vault" {
  for_each = aws_s3_bucket.vault
  bucket   = each.value.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "vault" {
  for_each = aws_s3_bucket.vault
  bucket   = each.value.id

  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = each.key == "archive" ? var.lock_days : var.daily_lock_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.vault]
}

resource "aws_s3_bucket_lifecycle_configuration" "vault" {
  for_each = aws_s3_bucket.vault
  bucket   = each.value.id

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # What restic prune and the Critico retention delete is deleted here too, but stays 90 days
  # as an old version: the time to notice that the deletes were not yours.
  dynamic "rule" {
    for_each = each.key == "archive" ? [] : [1]
    content {
      id     = "expire-old-versions"
      status = "Enabled"
      filter {}
      noncurrent_version_expiration {
        noncurrent_days = 90
      }
      expiration {
        expired_object_delete_marker = true
      }
    }
  }

  depends_on = [aws_s3_bucket_versioning.vault]
}

# The vault's own buckets: S3 Replication may add copies and delete markers, the watchdog of
# the backup account may list names. Nothing there can read, or delete a version.
data "aws_iam_policy_document" "vault" {
  for_each = aws_s3_bucket.vault

  statement {
    sid       = "WatchdogLists"
    actions   = ["s3:ListBucket"]
    resources = [each.value.arn]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.account_id}:role/backup-tool-watchdog"]
    }
  }

  dynamic "statement" {
    for_each = contains(local.daily, each.key) ? [1] : []
    content {
      sid       = "DailyBackupsReplicate"
      actions   = ["s3:ReplicateObject", "s3:ReplicateDelete"]
      resources = ["${each.value.arn}/*"]
      principals {
        type        = "AWS"
        identifiers = [aws_iam_role.replication.arn]
      }
    }
  }
}

resource "aws_s3_bucket_policy" "vault" {
  for_each = aws_s3_bucket.vault
  bucket   = each.value.id
  policy   = data.aws_iam_policy_document.vault[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.vault]
}

# The copy role: reads the chosen backups, adds to the vault, deletes nothing.
data "aws_iam_policy_document" "copy_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.account_id}:root"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = ["arn:aws:iam::${var.account_id}:role/aws-reserved/sso.amazonaws.com/*${var.copy_role_pattern}"]
    }
  }
}

resource "aws_iam_role" "copy" {
  name               = "backup-vault-copy"
  description        = "Copies the chosen backups of the backup account into the vault"
  assume_role_policy = data.aws_iam_policy_document.copy_trust.json
}

data "aws_iam_policy_document" "copy" {
  statement {
    sid       = "ListBoth"
    actions   = ["s3:ListBucket"]
    resources = concat([for b in aws_s3_bucket.vault : b.arn], local.listable)
  }

  statement {
    sid       = "ReadTheBackups"
    actions   = ["s3:GetObject"]
    resources = local.readable
  }

  # Asks Deep Archive for a temporary copy: it changes nothing in the object.
  statement {
    sid       = "AskDeepArchive"
    actions   = ["s3:RestoreObject"]
    resources = [for p in local.source_prefixes : "arn:aws:s3:::${local.source_bucket}/${p}"]
  }

  statement {
    sid       = "AddToTheVault"
    actions   = ["s3:PutObject", "s3:GetObject", "s3:GetObjectRetention", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
    resources = [for b in aws_s3_bucket.vault : "${b.arn}/*"]
  }
}

resource "aws_iam_role_policy" "copy" {
  name   = "backup-vault-copy"
  role   = aws_iam_role.copy.id
  policy = data.aws_iam_policy_document.copy.json
}

# In the backup account: its buckets let the copy role read, and nothing more. No other policy
# is on those buckets (infra/buckets.tf).
data "aws_iam_policy_document" "source" {
  statement {
    sid       = "VaultCopyLists"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.source_bucket}"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.copy.arn]
    }
  }

  statement {
    sid       = "VaultCopyReads"
    actions   = ["s3:GetObject", "s3:RestoreObject"]
    resources = [for p in local.source_prefixes : "arn:aws:s3:::${local.source_bucket}/${p}"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.copy.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "source" {
  provider = aws.backup
  bucket   = local.source_bucket
  policy   = data.aws_iam_policy_document.source.json
}

data "aws_iam_policy_document" "daily_source" {
  for_each = local.daily

  statement {
    sid       = "VaultCopyReads"
    actions   = ["s3:ListBucket", "s3:GetObject"]
    resources = ["arn:aws:s3:::backup-tool-${each.key}-${var.account_id}", "arn:aws:s3:::backup-tool-${each.key}-${var.account_id}/*"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.copy.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "daily_source" {
  for_each = local.daily
  provider = aws.backup
  bucket   = "backup-tool-${each.key}-${var.account_id}"
  policy   = data.aws_iam_policy_document.daily_source[each.key].json
}

output "vault_buckets" {
  value = local.vault_buckets
}

output "copy_role_arn" {
  value = aws_iam_role.copy.arn
}
