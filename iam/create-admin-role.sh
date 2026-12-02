#!/usr/bin/env bash
#
# Run this once, yourself. IAM write calls are blocked for the assistant, so
# this script exists in the repo rather than being run by it.
#
#   ./iam/create-admin-role.sh
#
# It creates:
#   RDSAdminInstanceRole     the admin instance's identity
#   RDSAdminInstanceProfile  what EC2 attaches to the instance
#
# The role gets three things:
#   - AmazonSSMManagedInstanceCore, so Session Manager and Run Command work
#   - secretsmanager:GetSecretValue on the RDS managed secret only
#   - kms:Decrypt, but only when called through Secrets Manager
#
# It does not get any RDS, S3 or EC2 permission. The instance reads one
# secret and runs commands. It cannot change the database.

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
ROLE="RDSAdminInstanceRole"
PROFILE="RDSAdminInstanceProfile"
POLICY="ReadRdsMasterSecret"

say() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "Account $ACCOUNT_ID, region $REGION"

say "Trust policy"
if aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  echo "Role already exists, leaving the trust policy alone"
else
  TMP=$(mktemp)
  cat > "$TMP" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Service": "ec2.amazonaws.com" },
      "Action": "sts:AssumeRole"
    }
  ]
}
JSON
  aws iam create-role --role-name "$ROLE" \
    --description "Admin instance for the RDS project, SSM access only" \
    --assume-role-policy-document "file://$TMP" \
    --tags Key=Project,Value=aws-rds-postgres-backups Key=ManagedBy,Value=opencode Key=Environment,Value=demo \
    --query 'Role.RoleName' --output text
  rm -f "$TMP"
fi

say "Managed policy"
aws iam attach-role-policy --role-name "$ROLE" \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
echo "AmazonSSMManagedInstanceCore attached"

say "Inline policy for the RDS managed secret"
TMP=$(mktemp)
cat > "$TMP" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadRdsManagedSecret",
      "Effect": "Allow",
      "Action": "secretsmanager:GetSecretValue",
      "Resource": "arn:aws:secretsmanager:$REGION:$ACCOUNT_ID:secret:rds!db-*"
    },
    {
      "Sid": "DecryptOnlyThroughSecretsManager",
      "Effect": "Allow",
      "Action": "kms:Decrypt",
      "Resource": "*",
      "Condition": {
        "StringEquals": {
          "kms:ViaService": "secretsmanager.$REGION.amazonaws.com"
        }
      }
    }
  ]
}
JSON
aws iam put-role-policy --role-name "$ROLE" \
  --policy-name "$POLICY" --policy-document "file://$TMP"
rm -f "$TMP"
echo "Inline policy $POLICY written"

say "Instance profile"
if aws iam get-instance-profile --instance-profile-name "$PROFILE" >/dev/null 2>&1; then
  echo "Profile already exists"
else
  aws iam create-instance-profile --instance-profile-name "$PROFILE" \
    --tags Key=Project,Value=aws-rds-postgres-backups Key=ManagedBy,Value=opencode Key=Environment,Value=demo \
    --query 'InstanceProfile.InstanceProfileName' --output text
fi
if aws iam get-instance-profile --instance-profile-name "$PROFILE" \
  --query 'InstanceProfile.Roles[].RoleName' --output text | grep -q "$ROLE"; then
  echo "Role already attached to the profile"
else
  aws iam add-role-to-instance-profile --instance-profile-name "$PROFILE" --role-name "$ROLE"
  echo "Role attached"
fi

say "Done"
echo "Now run ./deploy.sh"
