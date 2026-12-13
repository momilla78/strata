# How the Mac reaches AWS without a stored password (README, "How the Mac authenticates"):
# the CA in roles-anywhere-ca.crt is the trust anchor; a certificate it signed, whose key
# lives in the Mac's Keychain, is exchanged by aws_signing_helper for 12-hour credentials
# of the backup-tool-mac role, which can only do what backup-tool-client allows.
#
# Revoking everything at once: disable the trust anchor (enabled = false) and apply.

resource "aws_rolesanywhere_trust_anchor" "ca" {
  name    = "backup-tool-ca"
  enabled = true

  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = file("${path.module}/roles-anywhere-ca.crt")
    }
  }
}

data "aws_iam_policy_document" "mac_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
    principals {
      type        = "Service"
      identifiers = ["rolesanywhere.amazonaws.com"]
    }
    # Only through this trust anchor, and only with the Mac's certificate: another
    # certificate from the same CA (a future second machine) needs its own decision.
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_rolesanywhere_trust_anchor.ca.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalTag/x509Subject/CN"
      values   = [var.mac_certificate_cn]
    }
  }
}

resource "aws_iam_role" "mac" {
  name                 = "backup-tool-mac"
  description          = "Assumed by the BackupTool app on the Mac through IAM Roles Anywhere"
  assume_role_policy   = data.aws_iam_policy_document.mac_trust.json
  max_session_duration = var.session_seconds
}

resource "aws_iam_role_policy_attachment" "mac" {
  role       = aws_iam_role.mac.name
  policy_arn = aws_iam_policy.backup_client.arn
}

# 12 hours: restic receives its credentials once and does not renew them, and the first
# Attivo backup can take hours (README, "Known limitations").
resource "aws_rolesanywhere_profile" "mac" {
  name             = "backup-tool-mac"
  enabled          = true
  role_arns        = [aws_iam_role.mac.arn]
  duration_seconds = var.session_seconds
}
