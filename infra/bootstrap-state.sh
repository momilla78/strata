#!/usr/bin/env bash
# Creates the Terraform remote-state backend for infra/, once: Terraform cannot create the
# bucket that holds its own state. In the dedicated account, with SSO (profile
# backup-tool), never with access keys.
#
#   source infra/.env.local
#   aws sso login --profile backup-tool
#   infra/bootstrap-state.sh
#
# Idempotent: every step tolerates "already exists". Cost: a few KB of state in S3 and an
# on-demand DynamoDB table touched once per plan/apply, i.e. well under 0.01 USD a month.
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-backup-tool}"
REGION="eu-central-1"
EXPECTED_ACCOUNT="${TF_VAR_account_id:?load infra/.env.local first (see infra/.env.example)}"
OWNER="${TF_VAR_owner:?load infra/.env.local first}"
LOCK_TABLE="backup-tool-terraform-locks"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
if [[ "$ACCOUNT_ID" != "$EXPECTED_ACCOUNT" ]]; then
  echo "Wrong account ($ACCOUNT_ID): this must run in backup-tool ($EXPECTED_ACCOUNT)." >&2
  exit 1
fi
BUCKET="backup-tool-terraform-state-${ACCOUNT_ID}"

echo "State bucket s3://${BUCKET} (${REGION})..."
if aws s3api head-bucket --bucket "${BUCKET}" 2>/dev/null; then
  echo "  already exists"
else
  aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}" \
    --create-bucket-configuration LocationConstraint="${REGION}" >/dev/null
fi
aws s3api put-bucket-versioning --bucket "${BUCKET}" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "${BUCKET}" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
aws s3api put-public-access-block --bucket "${BUCKET}" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-tagging --bucket "${BUCKET}" --tagging \
  "TagSet=[{Key=Project,Value=backup-tool},{Key=Environment,Value=prod},{Key=Owner,Value=${OWNER}},{Key=ManagedBy,Value=bootstrap-script}]"

echo "Lock table ${LOCK_TABLE}..."
if aws dynamodb describe-table --table-name "${LOCK_TABLE}" --region "${REGION}" >/dev/null 2>&1; then
  echo "  already exists"
else
  aws dynamodb create-table --table-name "${LOCK_TABLE}" --region "${REGION}" \
    --attribute-definitions AttributeName=LockID,AttributeType=S \
    --key-schema AttributeName=LockID,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --tags Key=Project,Value=backup-tool Key=Environment,Value=prod \
           Key=Owner,Value=${OWNER} Key=ManagedBy,Value=bootstrap-script >/dev/null
  aws dynamodb wait table-exists --table-name "${LOCK_TABLE}" --region "${REGION}"
fi

echo "Done: backend ${BUCKET} / ${LOCK_TABLE}, as configured in infra/versions.tf."
