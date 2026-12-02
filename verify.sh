#!/usr/bin/env bash
#
# Read the deployment back and prove it does what the README says.
#
#   ./verify.sh                  configuration and a SQL round trip
#   ./verify.sh --with-failover  the same, then force a Multi-AZ failover and
#                                check the same rows are still there
#
# Everything here is either a read or, with --with-failover, one reboot of
# the database. It never writes to S3 or IAM.

set -uo pipefail

# The CLI occasionally loses a connection mid call. Retry instead of failing
# a whole verification run on one dropped request.
export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-rds-postgres-backups"
DB_ID="rds-postgres-backups"
DB_USER="dbadmin"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WITH_FAILOVER=0
[ "${1:-}" = "--with-failover" ] && WITH_FAILOVER=1

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ok    %s\033[0m\n' "$*"; }
bad()  { printf '\033[1;31m  FAIL  %s\033[0m\n' "$*" >&2; FAILED=1; }
FAILED=0

awsq()  { aws "$@" --region "$REGION" --output text; }

expect() {
  local label="$1" actual="$2" want="$3"
  if [ "$actual" = "$want" ]; then ok "$label $actual"; else bad "$label is $actual, expected $want"; fi
}

say "Instance"
INFO=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].[Engine,EngineVersion,DBInstanceClass,MultiAZ,PubliclyAccessible,StorageEncrypted,BackupRetentionPeriod,AvailabilityZone,SecondaryAvailabilityZone,DBInstanceStatus]')
read -r ENGINE VERSION CLASS MULTIAZ PUBLIC ENCRYPTED BACKUP AZ SECONDARY STATUS <<< "$INFO"
ok "engine $ENGINE $VERSION on $CLASS, status $STATUS"
expect "MultiAZ" "$MULTIAZ" "True"
expect "PubliclyAccessible" "$PUBLIC" "False"
expect "StorageEncrypted" "$ENCRYPTED" "True"
[ "$BACKUP" -ge 7 ] 2>/dev/null && ok "backup retention $BACKUP days" || bad "backup retention is $BACKUP"
ok "primary $AZ, standby $SECONDARY"
[ "$SECONDARY" != "None" ] && [ -n "$SECONDARY" ] && ok "a standby in a second AZ" || bad "no secondary AZ"

SECRET_ARN=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].MasterUserSecret.SecretArn')
[ -n "$SECRET_ARN" ] && [ "$SECRET_ARN" != "None" ] && ok "password managed in $SECRET_ARN" || bad "no managed secret"
ENDPOINT=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].Endpoint.Address')

say "Network exposure"
VPC_ID=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].DBSubnetGroup.VpcId')
RDS_SG=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId')
ADMIN_SG=$(awsq ec2 describe-security-groups \
  --filters "Name=group-name,Values=$PROJECT-admin" --query 'SecurityGroups[0].GroupId')

IN=$(awsq ec2 describe-security-groups --group-ids "$RDS_SG" \
  --query 'SecurityGroups[0].IpPermissions')
if echo "$IN" | grep -q '0\.0\.0\.0/0'; then bad "database group allows 0.0.0.0/0"; else ok "database group has no 0.0.0.0/0 rule"; fi
PORTS=$(awsq ec2 describe-security-groups --group-ids "$RDS_SG" \
  --query 'SecurityGroups[0].IpPermissions[].FromPort')
expect "database inbound ports" "$(echo $PORTS)" "5432"
SOURCE=$(awsq ec2 describe-security-groups --group-ids "$RDS_SG" \
  --query 'SecurityGroups[0].IpPermissions[0].UserIdGroupPairs[0].GroupId')
expect "database accepts only from" "$SOURCE" "$ADMIN_SG"

ADMIN_IN=$(awsq ec2 describe-security-groups --group-ids "$ADMIN_SG" \
  --query 'length(SecurityGroups[0].IpPermissions)')
expect "admin instance inbound rules" "$ADMIN_IN" "0"

KEYCOUNT=$(awsq ec2 describe-key-pairs --query 'length(KeyPairs)')
ok "ssh key pairs in the region: $KEYCOUNT (this project creates none)"

say "Monitoring"
for name in cpu free-storage; do
  A=$(awsq cloudwatch describe-alarms --alarm-names "$PROJECT-$name" \
    --query 'MetricAlarms[0].AlarmName')
  [ "$A" = "$PROJECT-$name" ] && ok "alarm $A exists" || bad "alarm $name missing"
done
LOGS=$(awsq logs describe-log-groups \
  --log-group-name-prefix "/aws/rds/instance/$DB_ID/postgresql" \
  --query 'logGroups[0].logGroupName')
[ "$LOGS" = "/aws/rds/instance/$DB_ID/postgresql" ] && ok "postgres logs exported to $LOGS" || bad "no postgres log group"

say "SQL through SSM"
INSTANCE_ID=$(awsq ec2 describe-instances \
  --filters "Name=tag:Name,Values=$PROJECT-admin" \
           "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId')
[ -n "$INSTANCE_ID" ] && [ "$INSTANCE_ID" != "None" ] || { bad "admin instance is not running"; exit 1; }
ok "admin instance $INSTANCE_ID"

run_sql() {
  local payload cid status
  payload=$(mktemp)
  # Build the Run Command request in a file. Using cli-input-json keeps the
  # multi line script away from shell quoting, and the file holds no secret:
  # the instance fetches the password itself.
  python3 - "$ROOT" "$ENDPOINT" "$SECRET_ARN" "$REGION" "$DB_USER" "$INSTANCE_ID" > "$payload" <<'PY'
import json, sys
root, endpoint, secret, region, user, instance = sys.argv[1:7]
script = open(f"{root}/sql/remote-runner.sh").read()
sql = open(f"{root}/sql/check.sql").read().strip()
for key, value in {
    "__ENDPOINT__": endpoint,
    "__SECRET__": secret,
    "__REGION__": region,
    "__USER__": user,
    "__SQL__": sql,
}.items():
    script = script.replace(key, value)
print(json.dumps({
    "DocumentName": "AWS-RunShellScript",
    "Comment": "RDS connectivity check",
    "InstanceIds": [instance],
    "Parameters": {"commands": [script], "executionTimeout": ["180"]},
}))
PY
  chmod 600 "$payload"

  cid=$(aws ssm send-command --region "$REGION" --cli-input-json "file://$payload" \
    --query 'Command.CommandId' --output text 2>/dev/null || true)
  rm -f "$payload"

  if [ -z "$cid" ] || [ "$cid" = "None" ]; then
    bad "could not send the SQL command"
    return 1
  fi

  for _ in $(seq 1 40); do
    status=$(awsq ssm get-command-invocation --command-id "$cid" \
      --instance-id "$INSTANCE_ID" --query 'Status')
    case "$status" in
      Success|Failed|Cancelled|TimedOut) break ;;
    esac
    sleep 10
  done

  if [ "$status" = "Success" ]; then
    awsq ssm get-command-invocation --command-id "$cid" --instance-id "$INSTANCE_ID" \
      --query 'StandardOutputContent'
    ok "SQL command $cid succeeded"
  else
    awsq ssm get-command-invocation --command-id "$cid" --instance-id "$INSTANCE_ID" \
      --query 'StandardErrorContent' >&2
    bad "SQL command ended $status"
  fi
  [ "$status" = "Success" ]
}

BEFORE_AZ=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].AvailabilityZone')
run_sql || FAILED=1

if [ "$WITH_FAILOVER" = "1" ] && [ -z "$BEFORE_AZ" ]; then
  bad "could not read the current AZ, not rebooting"
elif [ "$WITH_FAILOVER" = "1" ]; then
  say "Forcing a Multi-AZ failover"
  START_TIME=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  awsq rds reboot-db-instance --db-instance-identifier "$DB_ID" --force-failover >/dev/null
  ok "failover requested at $START_TIME"
  awsq rds wait db-instance-available --db-instance-identifier "$DB_ID"

  # The AZ can come back as the same value depending on how RDS re elects, so
  # it is reported rather than asserted. The event log is the real evidence.
  AFTER_AZ=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
    --query 'DBInstances[0].AvailabilityZone')
  ok "endpoint is still $ENDPOINT"
  ok "primary was $BEFORE_AZ, now $AFTER_AZ"

  EVENTS=$(awsq rds describe-events --source-identifier "$DB_ID" \
    --source-type db-instance --start-time "$START_TIME" \
    --query 'Events[].Message' | tr '\t' '\n')
  if printf '%s' "$EVENTS" | grep -q "failover completed"; then
    ok "RDS logged a completed failover after $START_TIME"
  else
    bad "no completed failover event since $START_TIME"
  fi

  say "Same rows after the failover"
  run_sql || FAILED=1
fi

if [ "$FAILED" = "1" ]; then
  printf '\n\033[1;31mSome checks failed.\033[0m\n' >&2
  exit 1
fi
printf '\n\033[1;32mAll checks passed.\033[0m\n'
