variable "account_id" {
  description = "Id of the dedicated AWS account for the backups (from infra/.env.local)"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Must be the 12-digit id of the dedicated account."
  }
}

variable "management_account_id" {
  description = "The organisation's management account: Terraform refuses to run there. Empty if there is none."
  type        = string
  default     = ""
}

variable "owner" {
  description = "Value of the Owner tag on every resource (from infra/.env.local)"
  type        = string
}

variable "aws_profile" {
  description = "SSO profile for the backup-tool account (ProjectAdmin)"
  type        = string
  default     = "backup-tool"
}

variable "region" {
  description = "The organisation's region-lock SCP allows eu-central-1 only"
  type        = string
  default     = "eu-central-1"
}

variable "archive_lock_days" {
  description = "Object Lock retention on the archive bucket. 180 matches the Deep Archive minimum billed duration."
  type        = number
  default     = 180
}

variable "archive_lock_mode" {
  description = "GOVERNANCE (an admin with a special permission can still delete) or COMPLIANCE (nobody can, not even root). It can become COMPLIANCE later, not the other way round."
  type        = string
  default     = "GOVERNANCE"

  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.archive_lock_mode)
    error_message = "archive_lock_mode must be GOVERNANCE or COMPLIANCE."
  }
}

variable "budget_limit_usd" {
  description = "Monthly budget, in USD. AWS Budgets emails at 80% and 100% of actual spend, and when the forecast for the month passes 100%."
  type        = number
  default     = 10
}

variable "alert_email" {
  description = "Where AWS Budgets sends its alerts (from infra/.env.local)"
  type        = string
}

variable "mac_certificate_cn" {
  description = "Common name of the Mac's Roles Anywhere certificate: the only one the role trusts"
  type        = string
  default     = "backup-tool-mac"
}

variable "session_seconds" {
  description = "Lifetime of the Mac's temporary credentials. 12 hours, the maximum: restic does not renew them during a long backup"
  type        = number
  default     = 43200
}

variable "watchdog_targets" {
  description = "Backups the watchdog watches: label → bucket (restic or critico) and key prefix. Must match the jobs in config.json (from infra/.env.local)."
  type = map(object({
    bucket = string
    prefix = string
  }))
  default = {}

  validation {
    condition     = alltrue([for t in values(var.watchdog_targets) : contains(["restic", "critico"], t.bucket)])
    error_message = "bucket must be restic or critico: the archive is uploaded by hand and never goes stale."
  }
}

variable "watchdog_stale_days" {
  description = "A backup older than this raises a Slack alert"
  type        = number
  default     = 3
}

variable "watchdog_delete_alert" {
  description = "More objects than this deleted in a day, in one bucket, raise a Slack alert. 0 only measures: the daily count is in the function's log."
  type        = number
  default     = 0
}

variable "watchdog_heartbeat_weekday" {
  description = "Day of the weekly 'watchdog is running' message, 1 = Monday … 7 = Sunday. Default Thursday, halfway from the Mac's Monday summary."
  type        = number
  default     = 4
}

variable "watchdog_webhook_parameter" {
  description = "Name of the SSM SecureString holding the watchdog's Slack webhook (created by hand, never in Terraform)"
  type        = string
  default     = "/backup-tool/watchdog-slack-webhook"
}

variable "vault_account_id" {
  description = "Account with the second copy (from infra/.env.local, shared with infra/vault). Empty: no vault"
  type        = string
  default     = ""
}

variable "vault_archive_jobs" {
  description = "Archivio jobs copied into the vault (from infra/.env.local, shared with infra/vault)"
  type        = list(string)
  default     = []
}

variable "watchdog_checks_vault" {
  description = "The watchdog also warns when a backup is missing from the vault. Turn it on only after infra/vault is applied and the first copy is finished and verified"
  type        = bool
  default     = false
}
