#!/bin/bash
# Security and operations setup (Role C). Run in AWS CloudShell, in the account that holds the project.
#   bash security-ops.sh storage               S3 bucket, policy, secrets
#   bash security-ops.sh alerts you@email      SNS topic and email subscription
#   bash security-ops.sh database              RDS (run network.sh first)
#   bash security-ops.sh alarms                4 alarms and dashboard (run scaling.sh balancer first)
#   bash security-ops.sh test-alarm            sends one test alert email
# Names created by network.sh and scaling.sh
DB_SUBNET_GROUP=studyvault-db-subnets
ALB_NAME=studyvault-alb
TG_NAME=studyvault-tg
ASG_NAME=studyvault-asg

set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
DB_ID=studyvault-db
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
BUCKET="studyvault-files-$ACCOUNT"
TOPIC="arn:aws:sns:us-east-1:$ACCOUNT:studyvault-alerts"

save() {  # save NAME VALUE TYPE: keeps the old value if the setting already exists
  if aws ssm get-parameter --name "/studyvault/$1" >/dev/null 2>&1; then
    echo "kept existing /studyvault/$1"
  else
    aws ssm put-parameter --name "/studyvault/$1" --value "$2" --type "$3" >/dev/null
    echo "saved /studyvault/$1"
  fi
}

storage() {
  aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1 || aws s3api create-bucket --bucket "$BUCKET" >/dev/null
  aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3control put-public-access-block --account-id "$ACCOUNT" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true ||
    echo "NOTE: the lab refused the account-level block. The bucket-level block is on."
  aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
  aws s3api put-bucket-versioning --bucket "$BUCKET" --versioning-configuration Status=Enabled
  aws s3api put-bucket-policy --bucket "$BUCKET" --policy "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [
      {\"Sid\": \"DenyNonHttps\", \"Effect\": \"Deny\", \"Principal\": \"*\", \"Action\": \"s3:*\",
       \"Resource\": [\"arn:aws:s3:::$BUCKET\", \"arn:aws:s3:::$BUCKET/*\"],
       \"Condition\": {\"Bool\": {\"aws:SecureTransport\": \"false\"}}},
      {\"Sid\": \"OnlyLabRoles\", \"Effect\": \"Deny\", \"Principal\": \"*\",
       \"Action\": [\"s3:GetObject\", \"s3:PutObject\", \"s3:DeleteObject\"],
       \"Resource\": \"arn:aws:s3:::$BUCKET/*\",
       \"Condition\": {\"StringNotLike\": {\"aws:PrincipalArn\": [
         \"arn:aws:iam::$ACCOUNT:role/LabRole\", \"arn:aws:iam::$ACCOUNT:role/voclabs\"]}}}
    ]}"
  save S3_BUCKET "$BUCKET" String
  save DB_NAME studyvault String
  save DB_USER studyvault_app String
  save SECRET_KEY "$(openssl rand -hex 32)" SecureString
  save DB_PASSWORD "$(openssl rand -hex 16)" SecureString
  save admin/DB_PASSWORD "$(openssl rand -hex 16)" SecureString
  echo "Bucket ready: $BUCKET"
}

alerts() {
  aws sns create-topic --name studyvault-alerts >/dev/null
  aws sns subscribe --topic-arn "$TOPIC" --protocol email --notification-endpoint "$1" >/dev/null
  echo "Now open the email from AWS and click Confirm subscription."
}

database() {
  local sg
  sg=$(aws ec2 describe-security-groups --filters Name=tag:Name,Values=sg-db \
    --query 'SecurityGroups[0].GroupId' --output text)
  [[ $sg == sg-* ]] || { echo "sg-db not found. Run network.sh first."; exit 1; }
  aws rds create-db-parameter-group --db-parameter-group-name studyvault-mysql84 \
    --db-parameter-group-family mysql8.4 --description "StudyVault: TLS required" >/dev/null 2>&1 || true
  aws rds modify-db-parameter-group --db-parameter-group-name studyvault-mysql84 --parameters \
    "ParameterName=require_secure_transport,ParameterValue=1,ApplyMethod=immediate" >/dev/null
  # Extended Support is disabled so the database can never start charging for it.
  # Safe to run again if CloudShell disconnects while waiting.
  aws rds describe-db-instances --db-instance-identifier "$DB_ID" >/dev/null 2>&1 ||
  aws rds create-db-instance --db-instance-identifier "$DB_ID" --db-name studyvault \
    --engine mysql --engine-version 8.4 --db-instance-class db.t3.micro \
    --engine-lifecycle-support open-source-rds-extended-support-disabled \
    --allocated-storage 20 --storage-type gp2 --storage-encrypted \
    --no-multi-az --availability-zone us-east-1a --no-publicly-accessible \
    --db-subnet-group-name "$DB_SUBNET_GROUP" --vpc-security-group-ids "$sg" \
    --db-parameter-group-name studyvault-mysql84 --backup-retention-period 7 \
    --master-username admin --master-user-password \
    "$(aws ssm get-parameter --name /studyvault/admin/DB_PASSWORD --with-decryption --query Parameter.Value --output text)" >/dev/null
  echo "Creating the database. This can take several minutes..."
  aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
  save DB_HOST "$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
    --query 'DBInstances[0].Endpoint.Address' --output text)" String
}

alarm() {  # alarm NAME NAMESPACE METRIC STATISTIC PERIOD COUNT OPERATOR THRESHOLD DIMENSIONS...
  local name=$1 space=$2 metric=$3 stat=$4 period=$5 count=$6 op=$7 limit=$8; shift 8
  aws cloudwatch put-metric-alarm --alarm-name "$name" --namespace "$space" --metric-name "$metric" \
    --statistic "$stat" --period "$period" --evaluation-periods "$count" --comparison-operator "$op" \
    --threshold "$limit" --dimensions "$@" --alarm-actions "$TOPIC" --ok-actions "$TOPIC"
  echo "alarm ready: $name"
}

alarms() {
  local alb tg
  alb=$(aws elbv2 describe-load-balancers --names "$ALB_NAME" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  tg=$(aws elbv2 describe-target-groups --names "$TG_NAME" --query 'TargetGroups[0].TargetGroupArn' --output text)
  alb=${alb#*:loadbalancer/}; tg=${tg##*:}
  alarm studyvault-high-cpu AWS/EC2 CPUUtilization Average 300 2 GreaterThanThreshold 70 "Name=AutoScalingGroupName,Value=$ASG_NAME"
  alarm studyvault-unhealthy-hosts AWS/ApplicationELB UnHealthyHostCount Maximum 60 2 GreaterThanOrEqualToThreshold 1 \
    "Name=LoadBalancer,Value=$alb" "Name=TargetGroup,Value=$tg"
  alarm studyvault-db-cpu AWS/RDS CPUUtilization Average 300 2 GreaterThanThreshold 80 "Name=DBInstanceIdentifier,Value=$DB_ID"
  alarm studyvault-db-storage AWS/RDS FreeStorageSpace Average 300 1 LessThanThreshold 2147483648 "Name=DBInstanceIdentifier,Value=$DB_ID"

  chart() { echo "{\"type\":\"metric\",\"width\":12,\"height\":6,\"properties\":{\"region\":\"us-east-1\",\"title\":\"$1\",\"stat\":\"$2\",\"period\":$3,\"metrics\":[$4]}}"; }
  aws cloudwatch put-dashboard --dashboard-name studyvault-ops --dashboard-body "{\"widgets\":[
    $(chart 'EC2 average CPU (%)' Average 300 "[\"AWS/EC2\",\"CPUUtilization\",\"AutoScalingGroupName\",\"$ASG_NAME\"]"),
    $(chart 'Healthy and unhealthy instances' Maximum 60 "[\"AWS/ApplicationELB\",\"HealthyHostCount\",\"TargetGroup\",\"$tg\",\"LoadBalancer\",\"$alb\"],[\".\",\"UnHealthyHostCount\",\".\",\".\",\".\",\".\"]"),
    $(chart 'Requests' Sum 60 "[\"AWS/ApplicationELB\",\"RequestCount\",\"LoadBalancer\",\"$alb\"]"),
    $(chart 'RDS CPU (%)' Average 300 "[\"AWS/RDS\",\"CPUUtilization\",\"DBInstanceIdentifier\",\"$DB_ID\"]"),
    $(chart 'RDS free storage (bytes)' Average 300 "[\"AWS/RDS\",\"FreeStorageSpace\",\"DBInstanceIdentifier\",\"$DB_ID\"]")
  ]}" >/dev/null
  echo "Dashboard ready: studyvault-ops"
}

test-alarm() {
  aws cloudwatch set-alarm-state --alarm-name studyvault-db-storage --state-value ALARM --state-reason "Testing the alert email"
  echo "Check your inbox. The alarm returns to OK by itself."
}

case "${1:-}" in
  storage|database|alarms|test-alarm) "$1" ;;
  alerts) alerts "${2:?give your email address}" ;;
  *) sed -n '2,8p' "$0" ;;
esac
