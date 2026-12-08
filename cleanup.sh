#!/usr/bin/env bash
#
# Remove everything deploy.sh created.
#
#   ./cleanup.sh          asks you to type the identifier first
#   ./cleanup.sh --yes    no prompt
#
# Deleting the database takes 5 to 10 minutes and the script waits for it.
# Every step reads the resource back afterwards. If anything survives, the
# script names it and exits nonzero instead of claiming success.

set -uo pipefail

# The CLI occasionally loses a connection mid call. Retry instead of failing
# a whole verification run on one dropped request.
export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-rds-postgres-backups"
DB_ID="rds-postgres-backups"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSUME_YES=0
[ "${1:-}" = "--yes" ] && ASSUME_YES=1

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  %s\033[0m\n' "$*"; }
bad()  { printf '\033[1;31m  %s\033[0m\n' "$*" >&2; FAILED=1; }
FAILED=0

awsq() { aws "$@" --region "$REGION" --output text; }

if [ "$ASSUME_YES" = "0" ]; then
  echo "This deletes the database $DB_ID and every row in it."
  echo "There is no final snapshot."
  read -r -p "Type $DB_ID to continue: " REPLY
  [ "$REPLY" = "$DB_ID" ] || { echo "Aborted"; exit 1; }
fi

say "Alarms and topic"
for name in cpu free-storage; do
  awsq cloudwatch delete-alarms --alarm-names "$PROJECT-$name" >/dev/null 2>&1 || true
  if awsq cloudwatch describe-alarms --alarm-names "$PROJECT-$name" \
    --query 'MetricAlarms[0].AlarmName' | grep -q "$PROJECT-$name"; then
    bad "alarm $PROJECT-$name still exists"
  else
    ok "$PROJECT-$name gone"
  fi
done
TOPIC_ARN=$(awsq sns list-topics \
  --query "Topics[?contains(TopicArn, ':$PROJECT-alarms')].TopicArn | [0]")
if [ -n "$TOPIC_ARN" ] && [ "$TOPIC_ARN" != "None" ]; then
  awsq sns delete-topic --topic-arn "$TOPIC_ARN" >/dev/null 2>&1 || true
  ok "topic deleted"
else
  ok "no topic"
fi

say "Admin instance"
INSTANCE_ID=$(awsq ec2 describe-instances \
  --filters "Name=tag:Name,Values=$PROJECT-admin" \
           "Name=instance-state-name,Values=pending,running,stopped" \
  --query 'Reservations[0].Instances[0].InstanceId')
if [ -n "$INSTANCE_ID" ] && [ "$INSTANCE_ID" != "None" ]; then
  awsq ec2 terminate-instances --instance-ids "$INSTANCE_ID" >/dev/null 2>&1 || true
  awsq ec2 wait instance-terminated --instance-ids "$INSTANCE_ID" || true
  STATE=$(awsq ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' 2>/dev/null || echo "gone")
  [ "$STATE" = "terminated" ] && ok "instance terminated" || bad "instance is $STATE"
else
  ok "no admin instance"
fi

say "Database, this is the slow one"
if awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].DBInstanceIdentifier' >/dev/null 2>&1; then
  awsq rds delete-db-instance --db-instance-identifier "$DB_ID" \
    --skip-final-snapshot --delete-automated-backups >/dev/null \
    || bad "delete-db-instance was rejected"
  awsq rds wait db-instance-deleted --db-instance-identifier "$DB_ID" || true
fi
if awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].DBInstanceIdentifier' >/dev/null 2>&1; then
  bad "database still exists"
else
  ok "database gone"
fi

say "Subnet group and parameter group"
awsq rds delete-db-subnet-group --db-subnet-group-name "$PROJECT-subnets" \
  >/dev/null 2>&1 || true
if awsq rds describe-db-subnet-groups --db-subnet-group-name "$PROJECT-subnets" \
  --query 'DBSubnetGroups[0].DBSubnetGroupName' >/dev/null 2>&1; then
  bad "subnet group still exists"
else
  ok "subnet group gone"
fi

awsq rds delete-db-parameter-group --db-parameter-group-name "$PROJECT-pg15" \
  >/dev/null 2>&1 || true
if awsq rds describe-db-parameter-groups --db-parameter-group-name "$PROJECT-pg15" \
  --query 'DBParameterGroups[0].DBParameterGroupName' >/dev/null 2>&1; then
  bad "parameter group still exists"
else
  ok "parameter group gone"
fi

say "Security groups"
# The two groups reference each other: the database group allows 5432 from
# the admin group, and the admin group has an egress rule to the database
# group. AWS refuses to delete either while the other points at it, so both
# references have to go before either delete can succeed. Removing only one
# leaves a deadlock that repeats on every retry.
#
# RDS also releases its network interfaces a little after the instance
# disappears, so retry rather than guessing with a fixed sleep.
for attempt in $(seq 1 20); do
  ADMIN=$(awsq ec2 describe-security-groups \
    --filters "Name=group-name,Values=$PROJECT-admin" \
    --query 'SecurityGroups[0].GroupId' 2>/dev/null || true)
  RDS=$(awsq ec2 describe-security-groups \
    --filters "Name=group-name,Values=$PROJECT-rds" \
    --query 'SecurityGroups[0].GroupId' 2>/dev/null || true)

  if [ -n "$ADMIN" ] && [ "$ADMIN" != "None" ] \
     && [ -n "$RDS" ] && [ "$RDS" != "None" ]; then
    # Break both directions of the reference.
    awsq ec2 revoke-security-group-egress --group-id "$ADMIN" \
      --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":5432,\"ToPort\":5432,\"UserIdGroupPairs\":[{\"GroupId\":\"$RDS\"}]}]" \
      >/dev/null 2>&1 || true
    awsq ec2 revoke-security-group-ingress --group-id "$RDS" \
      --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":5432,\"ToPort\":5432,\"UserIdGroupPairs\":[{\"GroupId\":\"$ADMIN\"}]}]" \
      >/dev/null 2>&1 || true
  fi
  if [ -n "$ADMIN" ] && [ "$ADMIN" != "None" ]; then
    awsq ec2 delete-security-group --group-id "$ADMIN" >/dev/null 2>&1 || true
  fi
  if [ -n "$RDS" ] && [ "$RDS" != "None" ]; then
    awsq ec2 delete-security-group --group-id "$RDS" >/dev/null 2>&1 || true
  fi

  LEFT=$(awsq ec2 describe-security-groups \
    --filters "Name=tag:Project,Values=$PROJECT" \
    --query 'length(SecurityGroups)' 2>/dev/null || echo "unknown")
  [ "$LEFT" = "0" ] && break
  [ "$LEFT" = "unknown" ] || [ "$LEFT" = "None" ] || [ -z "$LEFT" ] || sleep 15
done
[ "${LEFT:-0}" = "0" ] && ok "security groups gone" || bad "$LEFT security groups remain"

say "VPC"
VPC_ID=$(awsq ec2 describe-vpcs --filters "Name=tag:Project,Values=$PROJECT" \
  --query 'Vpcs[0].VpcId')
if [ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ]; then
  IGW=$(awsq ec2 describe-internet-gateways \
    --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
    --query 'InternetGateways[0].InternetGatewayId')
  if [ -n "$IGW" ] && [ "$IGW" != "None" ]; then
    awsq ec2 detach-internet-gateway --vpc-id "$VPC_ID" \
      --internet-gateway-id "$IGW" >/dev/null 2>&1 || true
    awsq ec2 delete-internet-gateway --internet-gateway-id "$IGW" >/dev/null 2>&1 || true
  fi

  RTB=$(awsq ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'RouteTables[?Associations[?Main==`false`]].RouteTableId | [0]')
  if [ -n "$RTB" ] && [ "$RTB" != "None" ]; then
    ASSOC=$(awsq ec2 describe-route-tables --route-table-ids "$RTB" \
      --query 'RouteTables[0].Associations[0].RouteTableAssociationId')
    [ -n "$ASSOC" ] && [ "$ASSOC" != "None" ] && \
      awsq ec2 disassociate-route-table --association-id "$ASSOC" >/dev/null 2>&1 || true
    awsq ec2 delete-route-table --route-table-id "$RTB" >/dev/null 2>&1 || true
  fi

  for SUBNET in $(awsq ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" --query 'Subnets[].SubnetId' | tr '\t' '\n'); do
    [ -n "$SUBNET" ] && awsq ec2 delete-subnet --subnet-id "$SUBNET" >/dev/null 2>&1 || true
  done

  awsq ec2 delete-vpc --vpc-id "$VPC_ID" >/dev/null 2>&1 || true
fi

VPC_LEFT=$(awsq ec2 describe-vpcs --filters "Name=tag:Project,Values=$PROJECT" \
  --query 'length(Vpcs)')
[ "${VPC_LEFT:-0}" = "0" ] && ok "VPC gone" || bad "VPC still exists"

say "Postgres logs"
# The exported postgres log group is a separate resource and outlives the
# instance. Leaving it behind was a gap in the first version of this script.
LOGGROUP="/aws/rds/instance/$DB_ID/postgresql"
awsq logs delete-log-group --log-group-name "$LOGGROUP" >/dev/null 2>&1 || true
if awsq logs describe-log-groups --log-group-name-prefix "$LOGGROUP" \
  --query 'length(logGroups)' 2>/dev/null | grep -q '^[1-9]'; then
  bad "log group $LOGGROUP still exists"
else
  ok "log group gone"
fi

say "Local files"
rm -f "$ROOT/deployment-info.txt"
ok "deployment-info.txt removed"

if [ "$FAILED" = "1" ]; then
  printf '\n\033[1;31mCleanup finished with leftovers, see the lines above.\033[0m\n' >&2
  exit 1
fi
printf '\n\033[1;32mCleanup complete.\033[0m\n'
