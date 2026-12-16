# A second copy of the backups in another AWS account, the vault: if the backup account is
# closed, suspended or taken over, this copy is still there. Its own state, so that a plan of
# the backups never touches it. Optional: it costs money and needs a second account.
#
#   source infra/.env.local      # with TF_VAR_vault_account_id and TF_VAR_vault_archive_jobs
#   aws sso login --profile backup-tool      # state, bucket policies, replication
#   eval "$(aws configure export-credentials --profile backup-tool --format env)"
#   cd infra/vault && terraform init && terraform plan

terraform {
  required_version = ">= 1.5.7"

  backend "s3" {
    # bucket: from TF_CLI_ARGS_init in infra/.env.local
    key            = "vault/terraform.tfstate"
    region         = "eu-central-1"
    dynamodb_table = "backup-tool-terraform-locks"
    encrypt        = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

locals {
  tags = {
    Project     = "backup-tool"
    Environment = "prod"
    Owner       = var.owner
    ManagedBy   = "terraform"
  }
}

provider "aws" {
  region              = var.region
  profile             = var.vault_profile
  allowed_account_ids = [var.vault_account_id]
  default_tags { tags = local.tags }
}

provider "aws" {
  alias               = "backup"
  region              = var.region
  profile             = var.aws_profile
  allowed_account_ids = [var.account_id]
  default_tags { tags = local.tags }
}
