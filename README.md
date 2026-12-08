# aws-rds-postgres-backups

A PostgreSQL database on Amazon RDS with Multi-AZ redundancy, seven days of
automated backups, encryption at rest and no public endpoint. There is no
bastion host and no SSH key: administration happens through SSM Session
Manager on a small instance that accepts no inbound connections at all.

Built as Project 4 of an AWS engineering series, where the brief was a managed
relational database that is highly available and automatically backed up.

## What it builds

```
                     your workstation
                            |
                    aws ssm start-session
                            |
   VPC 10.0.0.0/16          v
   +--------------------------------------------------------------+
   | public subnet 10.0.10.0/24                                   |
   |   admin instance, t3.micro, no inbound rules, IMDSv2 required |
   |        | 5432 only                                            |
   |        v                                                      |
   | private subnet 10.0.1.0/24        private subnet 10.0.2.0/24 |
   |   RDS primary (Multi-AZ)  <---->  RDS standby                |
   |        |                                                      |
   |        +---- automated backups, 7 days, PITR                 |
   +--------------------------------------------------------------+
```

The only inbound rule in the whole setup is TCP 5432 on the database security
group, and its source is the admin security group, not a CIDR. The admin
security group has zero inbound rules.

## Why there is no bastion

The original project put a public bastion host in the VPC with SSH open to the
administrator's address. That works, but it adds a public SSH service, a long
lived key pair on disk, and a host that has to be patched, all to run `psql`
once.

This version uses SSM Session Manager and Run Command instead:

- no key pair is created, and `verify.sh` confirms the region has zero
- the instance has no inbound rules, so there is nothing to connect to
- access is authorised by IAM, and every session is logged by SSM
- the instance role can read exactly one secret and nothing else

The instance does get a public IP, which it needs to reach the SSM endpoints
over 443 without a NAT gateway. With no inbound rules that address is not
reachable.

## Passwords

No password is created, stored in a script, put in an environment variable or
passed on a command line. `deploy.sh` creates the database with
`--manage-master-user-password`, and RDS generates a random password into
Secrets Manager. RDS rotates it every seven days. Read back from the account:

```
RotationEnabled: true   RotationDays: 7
Secret: rds!db-3c66e54b...  (managed by RDS)
```

The admin instance fetches it at run time with its instance role. That is why
`sql/remote-runner.sh` can connect without the secret ever appearing in the
SSM command history or in CloudWatch Logs.

The original README told you to pass the password inline as
`--master-user-password "<password>"`. That writes it into your shell history
on the first command and keeps it in the file forever.

## What the original project got wrong

| Problem | Effect |
|---|---|
| `--publicly-accessible false` | Not valid CLI syntax, a boolean flag takes no value. The script aborts with `Unknown options: false` after the VPC, subnets, gateway, route table and both security groups exist, so you pay for a network and have no database. |
| `shared_buffers 262144` | That is 2 GiB, counted in 8 KB blocks, on a 1 GiB `db.t3.micro`. The parameter applies on reboot, so creation succeeds and the instance cannot come back. |
| `engine-version 15.4` | No longer offered. In eu-west-2 the 15 line starts at 15.15. |
| CloudWatch alarms only in prose | The README has two steps for alarms that the deploy script never runs. |
| Cleanup decides success from an exit code | Every step is `|| true` followed by a green tick, so a failed delete is reported as done. Same bug that left a bucket behind in Project 3. |
| Fixed 30 second sleep before deleting security groups | A guess at how long RDS takes to release a network interface. It either wastes time or fails. |

`verify.sh` in this repo checks the first two directly: `shared_buffers` reads
back as 32768 and `PubliclyAccessible` reads back as `False`.

## Layout

```
deploy.sh                 network, database, alarms, admin instance
cleanup.sh                verified teardown, retries instead of fixed sleeps
verify.sh                 reads it all back, optional forced failover
iam/create-admin-role.sh  run once by you, IAM writes are blocked for the agent
sql/check.sql             table plus insert plus count
sql/remote-runner.sh      runs on the instance, fetches the password itself
```

## Deploy

Prerequisites, both outside the script:

1. Run `./iam/create-admin-role.sh` once. It creates `RDSAdminInstanceRole`
   and `RDSAdminInstanceProfile`, attaches `AmazonSSMManagedInstanceCore`, and
   adds an inline policy for `secretsmanager:GetSecretValue` on `rds!db-*`
   secrets plus `kms:Decrypt` only through Secrets Manager. It grants no RDS,
   EC2 or S3 permission.
2. Have `rds`, `ec2`, `iam:PassRole`, `cloudwatch`, `sns` and `ssm`
   permissions for the deploying identity.

Then:

```bash
./deploy.sh
```

Optional environment variables: `AWS_REGION` (default `eu-west-2`),
`ENGINE_VERSION` (default `15.20`), `ALERT_EMAIL` (subscribes an address to the
alarm topic).

The script looks for an existing tagged resource before creating anything, so a
rerun after a partial failure continues instead of duplicating. Creating a
Multi-AZ instance takes 10 to 15 minutes.

## Verify

```bash
./verify.sh                 # configuration and a SQL round trip
./verify.sh --with-failover # the same, then force a failover
```

What it proves, all of it read back from the account:

| Check | Result on this deployment |
|---|---|
| Engine and class | PostgreSQL 15.20, `db.t3.micro`, `available` |
| Multi-AZ | `True`, primary and standby in different AZs |
| Public access | `False` |
| Encryption at rest | `True` |
| Backups | retention 7 days, earliest restorable point advanced past creation |
| Password | managed by RDS in Secrets Manager, rotation every 7 days |
| Database inbound | port 5432 only, source is the admin security group, no `0.0.0.0/0` |
| Admin inbound rules | `0` |
| SSH key pairs in the region | `0` |
| Alarms | both exist and report `OK` |
| Postgres logs | exported to `/aws/rds/instance/rds-postgres-backups/postgresql`, retention 7 days |
| SQL through SSM | table created and rows inserted, 4 rows before the failover |

The failover check reboots the instance with `--force-failover` and then looks
for evidence rather than guessing at the AZ:

```
==> Forcing a Multi-AZ failover
  ok    failover requested at 2026-12-02T10:12:20Z
  ok    endpoint is still rds-postgres-backups.c9g060aa0j04.eu-west-2.rds.amazonaws.com
  ok    primary was eu-west-2a, now eu-west-2a
  ok    RDS logged a completed failover after 2026-12-02T10:12:20Z

==> Same rows after the failover
 rows |            oldest             |            newest
------+-------------------------------+-------------------------------
    5 | 2026-12-02 09:58:37.580688+00 | 2026-12-02 10:14:25.120883+00
```

The endpoint did not change, and the row written at 09:58 was still there
after the failover, with one more row added by the second run.

The instance then stayed up for six days, which gave the backup window time to
run unaided. The RDS event log from those days:

```
2026-12-05T03:12  Backing up DB instance / Finished DB Instance backup
2026-12-06T03:23  Backing up DB instance / Finished DB Instance backup
2026-12-07T03:08  Backing up DB instance / Finished DB Instance backup
2026-12-08T03:07  Backing up DB instance / Finished DB Instance backup
```

Every run started inside the 03:00 to 04:00 window and finished within about
six minutes. That is the automated backup claim checked against reality rather
than against the setting that asked for it.

One honest detail: in one of three failovers RDS reported the primary back in
the same AZ afterwards. The failover itself definitely happened, because the
event log records `Multi-AZ instance failover started` and `completed`, and the
instance restarted. Because of that the check asserts on the event log and
reports the AZ rather than requiring it to change. Observed failover duration
was 39 and 54 seconds.

## Cost

Approximate for eu-west-2, and the reason this has to be deleted the same day.

| Piece | Per month if left running |
|---|---|
| `db.t3.micro` Multi-AZ compute | about $30 to $35 |
| 20 GiB gp3, doubled for Multi-AZ | about $4.60 |
| `t3.micro` admin instance | about $7.60, free tier eligible |
| Backup storage beyond the free allocation | small |
| Session of 45 minutes including two failovers | roughly 4 to 8 cents |

RDS bills hourly whether anything connects or not. Deleting the instance is
the only way to stop it.

## Limitations

- The alarms have no actions unless you set `ALERT_EMAIL`, so they change state
  in the console and notify nobody. With `ALERT_EMAIL` set, the subscription
  needs one confirmation click before anything is delivered.
- Enhanced Monitoring is off. It needs an extra IAM role for the monitoring
  agent, and the default CloudWatch metrics were enough to prove the point.
- The admin instance is a single instance. It is throwaway, it holds no data,
  and losing it means running `./deploy.sh` again.
- The database is `db.t3.micro` because this is a demonstration of Multi-AZ and
  backups, not a capacity test.
- No read replica. Multi-AZ is availability only, not read scaling.

## Teardown

```bash
./cleanup.sh          # asks you to type rds-postgres-backups first
./cleanup.sh --yes    # no prompt
```

Deleting the database takes 5 to 10 minutes and the script waits. There is no
final snapshot. Every step reads the resource back afterwards and the script
exits nonzero naming anything that survived, so it cannot report a clean
teardown that did not happen. Tested against a stub in three states: all gone,
VPC left behind, security groups left behind.

The first real teardown showed why that matters. The database, subnet group,
parameter group, subnets, alarms, secret and admin instance all went, but both
security groups survived, which then blocked the VPC delete. The cause was a
cycle: the database group allowed 5432 from the admin group, and the admin
group had an egress rule to the database group, so deleting either one failed
with a dependency violation on every attempt. The same script also never
deleted the exported postgres log group. Both are fixed: the cleanup now
removes both references before deleting either group, and deletes and verifies
the log group. The second run removed everything, and the checks above confirm
it.

## Deployment record

The run this repository documents, read back from the account:

| Item | Value |
|---|---|
| Region | `eu-west-2` |
| Database | `rds-postgres-backups`, PostgreSQL 15.20, `db.t3.micro`, Multi-AZ |
| Endpoint | `rds-postgres-backups.c9g060aa0j04.eu-west-2.rds.amazonaws.com:5432` |
| Primary and standby | `eu-west-2a` and `eu-west-2b` |
| Parameter group | `aws-rds-postgres-backups-pg15`, `shared_buffers` 32768, `max_connections` 100 |
| Backups | 7 days, window 03:00 to 04:00, latest restorable point 09:53 UTC |
| Storage | 20 GiB gp3, encrypted, 3000 IOPS baseline |
| Network | VPC `vpc-08a1066399d720e49`, two private subnets for RDS |
| Database group | `sg-0ae98fe57f1ca6c4e`, 5432 from the admin group only |
| Admin group | `sg-0601b15fd33543dd5`, zero inbound rules |
| Admin instance | `i-0bf02367ba12cf52f`, `t3.micro`, IMDSv2 required, no key pair |
| Alarms | cpu above 80 percent, free storage below 2 GB, both `OK`, no actions |
| Failovers run | 3, all completed, endpoint unchanged each time |
| Teardown | Run on 8 December 2026. Database, subnet group, parameter group, VPC, subnets, security groups, alarms and log group removed. IAM role kept for reuse. |
