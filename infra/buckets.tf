locals {
  buckets = {
    restic  = "backup-tool-restic-${var.account_id}"
    critico = "backup-tool-critico-${var.account_id}"
    archive = "backup-tool-archive-${var.account_id}"
  }
}

resource "aws_s3_bucket" "this" {
  for_each = local.buckets
  bucket   = each.value

  # Object Lock can only be switched on when the bucket is created.
  object_lock_enabled = each.key == "archive"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Data is already encrypted on the Mac (restic, age). Server-side encryption is the
# free default on top, not the protection that matters.
resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "archive" {
  bucket = aws_s3_bucket.this["archive"].id

  rule {
    default_retention {
      mode = var.archive_lock_mode
      days = var.archive_lock_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.this]
}

resource "aws_s3_bucket_lifecycle_configuration" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  # An upload interrupted for good would otherwise keep its parts, and their cost, forever.
  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # restic prune and Critico retention delete objects on purpose; with versioning they
  # would stay billed as old versions. They are also what scripts/undelete.sh brings back if
  # stolen credentials delete the backups: 90 days on restic, where everything else depends
  # on them, 30 on critico, where each version is a full archive.
  dynamic "rule" {
    for_each = each.key == "archive" ? [] : [1]
    content {
      id     = "expire-old-versions"
      status = "Enabled"
      filter {}
      noncurrent_version_expiration {
        noncurrent_days = each.key == "restic" ? 90 : 30
      }
    }
  }

  # Monthly history: the Mac cannot delete in the archive bucket (access.tf), so the
  # rotation is done here. A monthly copy is deleted a year after its upload. Its old
  # version stays 30 days more: past the Object Lock (180 days) the Mac's credentials can
  # still overwrite a copy, and the version below is what RECOVERY.md brings back.
  # December's copies are in history/yearly/ and are never deleted.
  dynamic "rule" {
    for_each = each.key == "archive" ? [1] : []
    content {
      id     = "history-monthly-one-year"
      status = "Enabled"
      filter {
        prefix = "history/monthly/"
      }
      expiration {
        days = 365
      }
      noncurrent_version_expiration {
        noncurrent_days = 30
      }
    }
  }

  depends_on = [aws_s3_bucket_versioning.this]
}
