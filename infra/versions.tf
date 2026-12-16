# A dedicated AWS account. Its id, the state bucket and the other values of this
# installation are in infra/.env.local (see .env.example), never in the repository. The
# state backend is made once by bootstrap-state.sh. Credentials come from SSO, passed as
# environment variables (Terraform 1.5.7 does not read sso_session profiles in the backend):
#
#   source infra/.env.local
#   aws sso login --profile backup-tool
#   eval "$(aws configure export-credentials --profile backup-tool --format env)"

terraform {
  required_version = ">= 1.5.7"

  backend "s3" {
    # bucket: from TF_CLI_ARGS_init in infra/.env.local
    key            = "infra/terraform.tfstate"
    region         = "eu-central-1"
    dynamodb_table = "backup-tool-terraform-locks"
    encrypt        = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile

  # Refuses to run against any account but the dedicated one: a typo in the profile
  # must not create backup buckets in the management account.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project     = "backup-tool"
      Environment = "prod"
      Owner       = var.owner
      ManagedBy   = "terraform"
    }
  }
}
