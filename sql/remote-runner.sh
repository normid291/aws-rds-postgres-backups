#!/bin/bash
# Runs on the admin instance through SSM Run Command.
#
# The four __PLACEHOLDER__ values are filled in by verify.sh. The database
# password is fetched by the instance from Secrets Manager using its instance
# role, so it never appears in this script, in the SSM command history, or in
# CloudWatch Logs.
set -euo pipefail

export PATH=/usr/local/bin:/usr/bin:/bin
export AWS_DEFAULT_REGION=__REGION__

if ! command -v psql >/dev/null 2>&1; then
  sudo dnf install -y postgresql15 >/dev/null 2>&1
fi

SECRET_JSON=$(aws secretsmanager get-secret-value \
  --region __REGION__ \
  --secret-id "__SECRET__" \
  --query SecretString --output text)

export PGPASSWORD=$(printf '%s' "$SECRET_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
unset SECRET_JSON

cat > /tmp/rds-check.sql <<'SQL'
__SQL__
SQL

psql "host=__ENDPOINT__ port=5432 user=__USER__ dbname=postgres sslmode=require" \
  -v ON_ERROR_STOP=1 -f /tmp/rds-check.sql

rm -f /tmp/rds-check.sql
unset PGPASSWORD
