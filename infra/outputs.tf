output "buckets" {
  description = "Bucket names, to copy into config.json destinations"
  value       = { for k, b in aws_s3_bucket.this : k => b.bucket }
}

output "client_policy_arn" {
  description = "What the Mac may do, attached to the backup-tool-mac role"
  value       = aws_iam_policy.backup_client.arn
}

output "roles_anywhere" {
  description = "The three ARNs that go into aws_signing_helper's credential-process command in config.json"

  # Checked at every plan: the backups never go to the organisation's management account.
  precondition {
    condition     = var.account_id != var.management_account_id
    error_message = "account_id is the management account: use the dedicated account."
  }
  value = {
    trust_anchor_arn = aws_rolesanywhere_trust_anchor.ca.arn
    profile_arn      = aws_rolesanywhere_profile.mac.arn
    role_arn         = aws_iam_role.mac.arn
  }
}
