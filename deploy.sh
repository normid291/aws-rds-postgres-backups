#!/usr/bin/env bash
#
# Deploy RDS for PostgreSQL with Multi-AZ, automated backups and a private
# endpoint. Administration goes through SSM Session Manager on a small
# instance that has no inbound security group rules, so there is no bastion
# host, no SSH port and no key pair.
#
#   ./deploy.sh
#
# Optional environment:
#   AWS_REGION      default eu-west-2
#   ENGINE_VERSION  default 15.20
#   ALERT_EMAIL     if set, subscribes this address to the alarm topic
#
# Prerequisites, both outside this script:
#   1. ./iam/create-admin-role.sh has been run once, which creates
#      RDSAdminInstanceRole and RDSAdminInstanceProfile.
#   2. The signer has rds, ec2, iam:PassRole and cloudwatch permissions.
#
# Every step looks for an existing tagged resource before creating one, so a
# rerun after a partial failure continues instead of duplicating. If a step
# fails, the script says which cleanup command to run.

set -euo pipefail

# The CLI occasionally loses a connection mid call. Retry instead of failing
# a whole verification run on one dropped request.
export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-rds-postgres-backups"
DB_ID="rds-postgres-backups"
INSTANCE_CLASS="${INSTANCE_CLASS:-db.t3.micro}"
ENGINE_VERSION="${ENGINE_VERSION:-15.20}"
DB_USER="dbadmin"
ADMIN_ROLE="RDSAdminInstanceRole"
ADMIN_PROFILE="RDSAdminInstanceProfile"
ALERT_EMAIL="${ALERT_EMAIL:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Each tag is a separate argument. Passing them as one quoted string makes the
# CLI read the whole thing as a single structure and reject the second Value.
TAGS=(Key=Project,Value=$PROJECT Key=ManagedBy,Value=opencode Key=Environment,Value=demo)

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m  %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mError: %s\033[0m\n' "$*" >&2; exit 1; }

on_error() {
  printf '\n\033[1;31mDeployment stopped part way through.\033[0m\n' >&2
  printf 'Run ./cleanup.sh to remove anything this created, then fix and rerun.\n' >&2
  printf 'Cleanup verifies each deletion and tells you what it could not remove.\n' >&2
}
trap on_error ERR

awsq() { aws "$@" --region "$REGION" --output text; }

say "Checking prerequisites"

ACCOUNT_ID=$(awsq sts get-caller-identity --query Account)
ok "account $ACCOUNT_ID, region $REGION"

awsq iam get-role --role-name "$ADMIN_ROLE" --query 'Role.RoleName' >/dev/null 2>&1 \
  || fail "Role $ADMIN_ROLE is missing. Run ./iam/create-admin-role.sh first."
awsq iam get-instance-profile --instance-profile-name "$ADMIN_PROFILE" \
  --query 'InstanceProfile.InstanceProfileName' >/dev/null 2>&1 \
  || fail "Instance profile $ADMIN_PROFILE is missing. Run ./iam/create-admin-role.sh first."
ok "instance role and profile exist"

ENGINE_AVAILABLE=$(awsq rds describe-db-engine-versions \
  --engine postgres --query "DBEngineVersions[].EngineVersion" \
  | tr '\t' '\n' | grep -c "^${ENGINE_VERSION}$" || true)
[ "$ENGINE_AVAILABLE" = "1" ] || fail "PostgreSQL $ENGINE_VERSION is not offered in $REGION. Pick one from: aws rds describe-db-engine-versions --engine postgres --region $REGION"
ok "PostgreSQL $ENGINE_VERSION is available"

say "Network"

VPC_ID=$(awsq ec2 describe-vpcs --filters "Name=tag:Project,Values=$PROJECT" \
  --query 'Vpcs[0].VpcId')
if [ "$VPC_ID" = "None" ] || [ -z "$VPC_ID" ]; then
  VPC_ID=$(awsq ec2 create-vpc --cidr-block 10.0.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=$PROJECT},{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=opencode},{Key=Environment,Value=demo}]" \
    --query 'Vpc.VpcId')
  awsq ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support >/dev/null
  awsq ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames >/dev/null
  ok "created VPC $VPC_ID"
else
  ok "reusing VPC $VPC_ID"
fi

subnet_id() {
  local name="$1" cidr="$2" az="$3" public="$4" id
  id=$(awsq ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$name" \
    --query 'Subnets[0].SubnetId')
  if [ "$id" = "None" ] || [ -z "$id" ]; then
    id=$(awsq ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$cidr" \
      --availability-zone "$az" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$name},{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=opencode},{Key=Environment,Value=demo}]" \
      --query 'Subnet.SubnetId')
    # Status goes to stderr: this function's stdout is the subnet id.
    printf '\033[1;32m  created subnet %s %s\033[0m\n' "$name" "$id" >&2
  fi
  if [ "$public" = "yes" ]; then
    awsq ec2 modify-subnet-attribute --subnet-id "$id" --map-public-ip-on-launch >/dev/null
  fi
  printf '%s' "$id"
}

PRIVATE_1=$(subnet_id "rds-private-1" "10.0.1.0/24" "${REGION}a" no)
PRIVATE_2=$(subnet_id "rds-private-2" "10.0.2.0/24" "${REGION}b" no)
PUBLIC_1=$(subnet_id "rds-admin-1"  "10.0.10.0/24" "${REGION}a" yes)
ok "subnets: $PRIVATE_1 $PRIVATE_2 $PUBLIC_1"

IGW_ID=$(awsq ec2 describe-internet-gateways \
  --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
  --query 'InternetGateways[0].InternetGatewayId')
if [ "$IGW_ID" = "None" ] || [ -z "$IGW_ID" ]; then
  IGW_ID=$(awsq ec2 create-internet-gateway \
    --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=$PROJECT},{Key=Project,Value=$PROJECT}]" \
    --query 'InternetGateway.InternetGatewayId')
  awsq ec2 attach-internet-gateway --vpc-id "$VPC_ID" \
    --internet-gateway-id "$IGW_ID" >/dev/null
  ok "created and attached internet gateway $IGW_ID"
else
  ok "reusing internet gateway $IGW_ID"
fi

RTB_ID=$(awsq ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$PROJECT-public" \
  --query 'RouteTables[0].RouteTableId')
if [ "$RTB_ID" = "None" ] || [ -z "$RTB_ID" ]; then
  RTB_ID=$(awsq ec2 create-route-table --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=$PROJECT-public},{Key=Project,Value=$PROJECT}]" \
    --query 'RouteTable.RouteTableId')
  awsq ec2 create-route --route-table-id "$RTB_ID" \
    --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" >/dev/null
  awsq ec2 associate-route-table --route-table-id "$RTB_ID" \
    --subnet-id "$PUBLIC_1" >/dev/null
  ok "created route table $RTB_ID for outbound only"
else
  ok "reusing route table $RTB_ID"
fi

say "Security groups"

sg_id() {
  local name="$1" id
  id=$(awsq ec2 describe-security-groups \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$name" \
    --query 'SecurityGroups[0].GroupId')
  [ "$id" = "None" ] && id=""
  printf '%s' "$id"
}

RDS_SG=$(sg_id "$PROJECT-rds")
if [ -z "$RDS_SG" ]; then
  RDS_SG=$(awsq ec2 create-security-group --group-name "$PROJECT-rds" \
    --description "PostgreSQL, reachable only from the admin instance" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=opencode},{Key=Environment,Value=demo}]" \
    --query 'GroupId')
  ok "created database security group $RDS_SG"
else
  ok "reusing database security group $RDS_SG"
fi

ADMIN_SG=$(sg_id "$PROJECT-admin")
if [ -z "$ADMIN_SG" ]; then
  ADMIN_SG=$(awsq ec2 create-security-group --group-name "$PROJECT-admin" \
    --description "SSM managed instance, no inbound rules" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=opencode},{Key=Environment,Value=demo}]" \
    --query 'GroupId')
  # A new group allows all egress. Replace that with only what the instance
  # needs: 443 for the SSM agent, 5432 to the database.
  awsq ec2 revoke-security-group-egress --group-id "$ADMIN_SG" \
    --ip-permissions '[{"IpProtocol":"-1","IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]' >/dev/null
  awsq ec2 authorize-security-group-egress --group-id "$ADMIN_SG" \
    --ip-permissions '[{"IpProtocol":"tcp","FromPort":443,"ToPort":443,"IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]' >/dev/null
  awsq ec2 authorize-security-group-egress --group-id "$ADMIN_SG" \
    --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":5432,\"ToPort\":5432,\"UserIdGroupPairs\":[{\"GroupId\":\"$RDS_SG\"}]}]" >/dev/null
  ok "created admin security group $ADMIN_SG with no inbound rules"
else
  ok "reusing admin security group $ADMIN_SG"
fi

# 5432 from the admin group only. Idempotent: ignore the duplicate error.
awsq ec2 authorize-security-group-ingress --group-id "$RDS_SG" \
  --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":5432,\"ToPort\":5432,\"UserIdGroupPairs\":[{\"GroupId\":\"$ADMIN_SG\"}]}]" \
  >/dev/null 2>&1 && ok "allowed 5432 from the admin group" \
  || ok "5432 rule already present"

say "Database configuration"

SUBNET_GROUP="$PROJECT-subnets"
if awsq rds describe-db-subnet-groups --db-subnet-group-name "$SUBNET_GROUP" \
  --query 'DBSubnetGroups[0].DBSubnetGroupName' >/dev/null 2>&1; then
  ok "reusing subnet group $SUBNET_GROUP"
else
  awsq rds create-db-subnet-group --db-subnet-group-name "$SUBNET_GROUP" \
    --db-subnet-group-description "Private subnets for $PROJECT" \
    --subnet-ids "$PRIVATE_1" "$PRIVATE_2" \
    --tags "${TAGS[@]}" >/dev/null
  ok "created subnet group $SUBNET_GROUP"
fi

PARAM_GROUP="$PROJECT-pg15"
if awsq rds describe-db-parameter-groups --db-parameter-group-name "$PARAM_GROUP" \
  --query 'DBParameterGroups[0].DBParameterGroupName' >/dev/null 2>&1; then
  ok "reusing parameter group $PARAM_GROUP"
else
  awsq rds create-db-parameter-group --db-parameter-group-name "$PARAM_GROUP" \
    --db-parameter-group-family postgres15 \
    --description "Sized for a 1 GiB instance" \
    --tags "${TAGS[@]}" >/dev/null
  # shared_buffers is counted in 8 KB blocks. 32768 is 256 MB, which is a
  # sane quarter of the 1 GiB on db.t3.micro. The original project set
  # 262144, which is 2 GiB, and that cannot start on this instance class.
  awsq rds modify-db-parameter-group --db-parameter-group-name "$PARAM_GROUP" \
    --parameters "ParameterName=shared_buffers,ParameterValue=32768,ApplyMethod=pending-reboot" \
                 "ParameterName=max_connections,ParameterValue=100,ApplyMethod=pending-reboot" >/dev/null
  ok "created parameter group $PARAM_GROUP with shared_buffers 256 MB"
fi

say "RDS instance"

if awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].DBInstanceIdentifier' >/dev/null 2>&1; then
  ok "$DB_ID already exists, leaving it alone"
else
  warn "creating $INSTANCE_CLASS Multi-AZ, this takes 10 to 15 minutes"
  awsq rds create-db-instance \
    --db-instance-identifier "$DB_ID" \
    --db-instance-class "$INSTANCE_CLASS" \
    --engine postgres \
    --engine-version "$ENGINE_VERSION" \
    --master-username "$DB_USER" \
    --manage-master-user-password \
    --allocated-storage 20 \
    --storage-type gp3 \
    --storage-encrypted \
    --db-subnet-group-name "$SUBNET_GROUP" \
    --vpc-security-group-ids "$RDS_SG" \
    --db-parameter-group-name "$PARAM_GROUP" \
    --backup-retention-period 7 \
    --preferred-backup-window "03:00-04:00" \
    --preferred-maintenance-window "mon:04:00-mon:05:00" \
    --multi-az \
    --no-auto-minor-version-upgrade \
    --no-publicly-accessible \
    --no-deletion-protection \
    --enable-cloudwatch-logs-exports postgresql \
    --tags "${TAGS[@]}" >/dev/null
  ok "create requested, no password was supplied: RDS made one in Secrets Manager"
fi

say "Waiting for the instance to become available"
# The built in waiter polls every 30 seconds for up to 30 minutes.
awsq rds wait db-instance-available --db-instance-identifier "$DB_ID"
ok "available"

say "Alarms"

if [ -n "$ALERT_EMAIL" ]; then
  TOPIC_ARN=$(awsq sns list-topics --query "Topics[?contains(TopicArn, ':$PROJECT-alarms')].TopicArn | [0]")
  if [ -z "$TOPIC_ARN" ] || [ "$TOPIC_ARN" = "None" ]; then
    TOPIC_ARN=$(awsq sns create-topic --name "$PROJECT-alarms" --query TopicArn)
    awsq sns tag-resource --resource-arn "$TOPIC_ARN" --tags "${TAGS[@]}" >/dev/null 2>&1 || true
    ok "created alarm topic"
  fi
  awsq sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
    --notification-endpoint "$ALERT_EMAIL" --query SubscriptionArn >/dev/null 2>&1 || true
  warn "check $ALERT_EMAIL and confirm the subscription, until then nothing is delivered"
fi

alarm() {
  local name="$1" metric="$2" threshold="$3" comparison="$4" periods="$5"
  local args=(put-metric-alarm --alarm-name "$PROJECT-$name" \
    --alarm-description "$name for $DB_ID" \
    --metric-name "$metric" --namespace AWS/RDS \
    --dimensions "Name=DBInstanceIdentifier,Value=$DB_ID" \
    --period 300 --evaluation-periods "$periods" \
    --threshold "$threshold" --comparison-operator "$comparison" \
    --statistic Average)
  if [ -n "${TOPIC_ARN:-}" ] && [ "${TOPIC_ARN}" != "None" ]; then
    args+=(--alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN")
  fi
  awsq cloudwatch "${args[@]}" >/dev/null
  ok "$PROJECT-$name"
}

# Without this the exported postgres log group is kept forever.
awsq logs put-retention-policy \
  --log-group-name "/aws/rds/instance/$DB_ID/postgresql" \
  --retention-in-days 7 >/dev/null 2>&1 || warn "could not set log retention"
ok "postgres log retention 7 days"

alarm cpu         CPUUtilization      80            GreaterThanThreshold 2
alarm free-storage FreeStorageSpace   2000000000    LessThanThreshold    1
if [ -z "$ALERT_EMAIL" ]; then
  warn "no ALERT_EMAIL set, so the alarms record state but notify nobody"
fi

say "Admin instance"

INSTANCE_ID=$(awsq ec2 describe-instances \
  --filters "Name=tag:Name,Values=$PROJECT-admin" \
           "Name=instance-state-name,Values=pending,running,stopped" \
  --query 'Reservations[0].Instances[0].InstanceId')
if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  AMI=$(awsq ssm get-parameter \
    --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query Parameter.Value)
  INSTANCE_ID=$(awsq ec2 run-instances \
    --image-id "$AMI" \
    --instance-type t3.micro \
    --iam-instance-profile "Name=$ADMIN_PROFILE" \
    --security-group-ids "$ADMIN_SG" \
    --subnet-id "$PUBLIC_1" \
    --associate-public-ip-address \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$PROJECT-admin},{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=opencode},{Key=Environment,Value=demo}]" \
    --query 'Instances[0].InstanceId')
  ok "launched $INSTANCE_ID, no key pair, no inbound rules"
else
  ok "reusing admin instance $INSTANCE_ID"
fi
awsq ec2 wait instance-running --instance-ids "$INSTANCE_ID"
ok "running"

say "Waiting for the instance to register with SSM"
for _ in $(seq 1 60); do
  PING=$(aws ssm describe-instance-information --region "$REGION" \
    --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
  [ "$PING" = "Online" ] && break
  sleep 10
done
[ "${PING:-}" = "Online" ] || fail "instance did not register with SSM within 10 minutes"
ok "SSM sees it as Online"

say "Record"

DB_ENDPOINT=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].Endpoint.Address')
SECRET_ARN=$(awsq rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].MasterUserSecret.SecretArn')

cat > "$ROOT/deployment-info.txt" <<INFO
Project: $PROJECT
Region: $REGION
Account: $ACCOUNT_ID

Database
- Identifier: $DB_ID
- Engine: PostgreSQL $ENGINE_VERSION
- Class: $INSTANCE_CLASS, Multi-AZ
- Endpoint: $DB_ENDPOINT port 5432
- Master user: $DB_USER
- Password: managed by RDS in Secrets Manager, ARN below
- Secret: $SECRET_ARN
- Backups: 7 days, window 03:00 to 04:00
- Storage: 20 GiB gp3, encrypted with the default RDS key

Network
- VPC: $VPC_ID
- Private subnets: $PRIVATE_1 $PRIVATE_2
- Admin subnet: $PUBLIC_1, outbound only
- Database security group: $RDS_SG
- Admin security group: $ADMIN_SG, no inbound rules

Admin instance
- Instance: $INSTANCE_ID
- Access: aws ssm start-session --target $INSTANCE_ID --region $REGION
- No key pair and no SSH port are involved

Connect from the admin instance
  sudo dnf install -y postgresql15
  SECRET=\$(aws secretsmanager get-secret-value --secret-id $SECRET_ARN --query SecretString --output text)
  PGPASSWORD=\$(echo "\$SECRET" | python3 -c 'import json,sys;print(json.load(sys.stdin)["password"])') \\
    psql -h $DB_ENDPOINT -U $DB_USER -d postgres

Teardown
  ./cleanup.sh
INFO

ok "wrote deployment-info.txt"

say "Done"
printf '  Database  %s\n' "$DB_ENDPOINT"
printf '  Admin     %s\n' "$INSTANCE_ID"
printf '  Next      ./verify.sh\n'
