variable "account_id" {
  description = "Id of the AWS account of the backups, the source (from infra/.env.local)"
  type        = string
}

variable "vault_account_id" {
  description = "Id of the vault account, used for nothing else (from infra/.env.local)"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.vault_account_id))
    error_message = "Must be the 12-digit id of the vault account."
  }
}

variable "owner" {
  description = "Value of the Owner tag on every resource (from infra/.env.local)"
  type        = string
}

variable "aws_profile" {
  description = "SSO profile for the backup account"
  type        = string
  default     = "backup-tool"
}

variable "vault_profile" {
  description = "Profile with administrator access to the vault account, only while applying this"
  type        = string
  default     = "backup-vault"
}

variable "region" {
  description = "Same region as the backups: copies between accounts in one region cost no transfer"
  type        = string
  default     = "eu-central-1"
}

variable "lock_days" {
  description = "COMPLIANCE lock of every object: nobody can delete it before, not even root. 180 is the Deep Archive minimum billed duration."
  type        = number
  default     = 180
}

variable "copy_role_pattern" {
  description = "Who may assume the copy role: the administrators of the backup account who log in with SSO, never the Mac's role"
  type        = string
  default     = "AWSReservedSSO_ProjectAdmin_*"
}

variable "vault_archive_jobs" {
  description = "Archivio jobs copied into the vault (from infra/.env.local). Only these: the copy role cannot read the others"
  type        = list(string)

  validation {
    condition     = length(var.vault_archive_jobs) > 0 && alltrue([for j in var.vault_archive_jobs : can(regex("^[a-z0-9][a-z0-9-]*$", j))])
    error_message = "List at least one job, by the names in config.json."
  }
}

variable "daily_lock_days" {
  description = "COMPLIANCE lock of the copies of the daily backups. 90 is also the Glacier Instant Retrieval minimum billed duration"
  type        = number
  default     = 90
}
