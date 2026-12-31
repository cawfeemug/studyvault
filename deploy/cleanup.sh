#!/bin/bash
# Deletes EVERYTHING StudyVault created in this AWS account, including all uploaded
# files, user accounts and database backups. This cannot be undone.
# Run in AWS CloudShell:  bash cleanup.sh
# Safe to run again: anything already deleted is skipped.
set -uo pipefail
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || exit 1
BUCKET="studyvault-files-$ACCOUNT"

echo "This permanently deletes the StudyVault app, database, backups and files in account $ACCOUNT."
read -r -p "Type delete studyvault to continue: " answer
[[ $answer == "delete studyvault" ]] || { echo "Nothing was deleted."; exit 1; }

found() { [[ -n "$1" && "$1" != None ]]; }
quiet() { "$@" >/dev/null 2>&1; }
retry() {  # AWS releases network parts slowly, so keep trying for up to 10 minutes
  for _ in $(seq 40); do quiet "$@" && return 0; sleep "${RETRY_SECONDS:-15}"; done
  echo "COULD NOT RUN: $*" >&2
  return 1
}

echo "Scaling group, load balancer and instances..."
quiet aws autoscaling delete-auto-scaling-group --auto-scaling-group-name studyvault-asg --force-delete
ALB=$(aws elbv2 describe-load-balancers --names studyvault-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null)
if found "$ALB"; then
  aws elbv2 delete-load-balancer --load-balancer-arn "$ALB"
  aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB"
fi
TG=$(aws elbv2 describe-target-groups --names studyvault-tg --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null)
found "$TG" && retry aws elbv2 delete-target-group --target-group-arn "$TG"
IDS=$(aws ec2 describe-instances --filters Name=tag:Name,Values=studyvault-app \
  Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text)
if found "$IDS"; then
  # shellcheck disable=SC2086
  quiet aws ec2 terminate-instances --instance-ids $IDS
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $IDS
fi
quiet aws ec2 delete-launch-template --launch-template-name studyvault-lt

echo "Alarms, dashboard and alert topic..."
quiet aws cloudwatch delete-alarms --alarm-names studyvault-high-cpu studyvault-unhealthy-hosts studyvault-db-cpu studyvault-db-storage
quiet aws cloudwatch delete-dashboards --dashboard-names studyvault-ops
quiet aws sns delete-topic --topic-arn "arn:aws:sns:us-east-1:$ACCOUNT:studyvault-alerts"

echo "Database (this can take several minutes)..."
for db in studyvault-db studyvault-restore; do
  quiet aws rds describe-db-instances --db-instance-identifier "$db" || continue
  quiet aws rds delete-db-instance --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups
  aws rds wait db-instance-deleted --db-instance-identifier "$db"
done
quiet aws rds delete-db-snapshot --db-snapshot-identifier studyvault-test
quiet aws rds delete-db-parameter-group --db-parameter-group-name studyvault-mysql84
quiet aws rds delete-db-subnet-group --db-subnet-group-name studyvault-db-subnets

echo "Files and saved settings..."
if quiet aws s3api head-bucket --bucket "$BUCKET"; then
  # Versioning keeps old copies, so every version has to be removed first
  for kind in Versions DeleteMarkers; do
    aws s3api list-object-versions --bucket "$BUCKET" --query "$kind[].[Key,VersionId]" --output text |
      while IFS=$'\t' read -r key version; do
        [[ -n ${version:-} ]] && quiet aws s3api delete-object --bucket "$BUCKET" --key "$key" --version-id "$version" </dev/null
      done
  done
  aws s3api delete-bucket --bucket "$BUCKET"
fi
for name in $(aws ssm get-parameters-by-path --path /studyvault/ --recursive --query 'Parameters[].Name' --output text); do
  quiet aws ssm delete-parameter --name "$name"
done

echo "Network..."
VPC=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=studyvault-vpc --query 'Vpcs[0].VpcId' --output text)
if found "$VPC"; then
  ids() { aws ec2 "$1" --filters "Name=$4,Values=$VPC" --query "$2[].$3" --output text; }
  for id in $(ids describe-vpc-endpoints VpcEndpoints VpcEndpointId vpc-id); do
    quiet aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$id"
  done
  # Groups refer to each other, so delete them in this order
  for name in sg-db sg-app sg-alb; do
    id=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$name" \
      --query 'SecurityGroups[0].GroupId' --output text)
    found "$id" && retry aws ec2 delete-security-group --group-id "$id"
  done
  for id in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=studyvault-*" \
      --query 'RouteTables[].Associations[].RouteTableAssociationId' --output text); do
    quiet aws ec2 disassociate-route-table --association-id "$id"
  done
  for id in $(ids describe-subnets Subnets SubnetId vpc-id); do retry aws ec2 delete-subnet --subnet-id "$id"; done
  for id in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=studyvault-*" \
      --query 'RouteTables[].RouteTableId' --output text); do
    retry aws ec2 delete-route-table --route-table-id "$id"
  done
  for id in $(ids describe-internet-gateways InternetGateways InternetGatewayId attachment.vpc-id); do
    retry aws ec2 detach-internet-gateway --internet-gateway-id "$id" --vpc-id "$VPC"
    retry aws ec2 delete-internet-gateway --internet-gateway-id "$id"
  done
  retry aws ec2 delete-vpc --vpc-id "$VPC"
fi

VPC=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=studyvault-vpc --query 'Vpcs[0].VpcId' --output text)
if found "$VPC" || quiet aws s3api head-bucket --bucket "$BUCKET"; then
  echo "Some parts are left. Wait a few minutes and run this again."
  exit 1
fi
echo "Everything has been deleted."
