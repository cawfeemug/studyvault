#!/bin/bash
# Launch template, load balancer and Auto Scaling (Role A, part 2). Run in AWS CloudShell.
#   bash scaling.sh template REPO_URL TAG   launch template with the startup script
#   bash scaling.sh first                   one test instance, before scaling
#   bash scaling.sh balancer                load balancer + Auto Scaling Group (2 to 4)
#   bash scaling.sh start                   begin a lab session: database on, 2 instances
#   bash scaling.sh stop                    end a lab session: 0 instances, database off
#   bash scaling.sh url                     print the app address
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
cd "$(dirname "$0")"
LT=studyvault-lt ALB=studyvault-alb TG=studyvault-tg ASG=studyvault-asg DB_ID=studyvault-db
# Seconds before a new instance's health checks count. A real boot took 61 s, so the
# design's 120 s is enough. Too short means healthy instances get replaced in a loop.
GRACE="${GRACE:-120}"

by_name() {  # by_name subnets|security-groups QUERY NAME
  local id
  id=$(aws ec2 "describe-$1" --filters "Name=tag:Name,Values=$3" --query "$2" --output text)
  [[ -n $id && $id != None ]] || { echo "$3 not found. Run network.sh first." >&2; exit 1; }
  echo "$id"
}
subnet() { by_name subnets 'Subnets[0].SubnetId' "$1"; }
group() { by_name security-groups 'SecurityGroups[0].GroupId' "$1"; }

template() {
  local ami data sg
  sg=$(group sg-app)
  ami=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query Parameter.Value --output text)
  data=$(sed -e "s|^REPO_URL=.*|REPO_URL=\"$1\"|" -e "s|^VERSION=.*|VERSION=\"$2\"|" startup.sh | base64 | tr -d '\n')
  cat > /tmp/studyvault-lt.json <<JSON
{
  "ImageId": "$ami",
  "InstanceType": "t3.micro",
  "IamInstanceProfile": {"Name": "LabInstanceProfile"},
  "SecurityGroupIds": ["$sg"],
  "CreditSpecification": {"CpuCredits": "unlimited"},
  "MetadataOptions": {"HttpTokens": "required"},
  "BlockDeviceMappings": [{"DeviceName": "/dev/xvda",
    "Ebs": {"VolumeSize": 8, "VolumeType": "gp3", "Encrypted": true, "DeleteOnTermination": true}}],
  "TagSpecifications": [{"ResourceType": "instance", "Tags": [{"Key": "Name", "Value": "studyvault-app"}]}],
  "UserData": "$data"
}
JSON
  if aws ec2 describe-launch-templates --launch-template-names "$LT" >/dev/null 2>&1; then
    local version
    version=$(aws ec2 create-launch-template-version --launch-template-name "$LT" \
      --launch-template-data file:///tmp/studyvault-lt.json --query LaunchTemplateVersion.VersionNumber --output text)
    aws ec2 modify-launch-template --launch-template-name "$LT" --default-version "$version" >/dev/null
    echo "$LT updated to version $version"
  else
    aws ec2 create-launch-template --launch-template-name "$LT" \
      --launch-template-data file:///tmp/studyvault-lt.json >/dev/null
    echo "$LT created"
  fi
}

first() {
  local id subnet_id
  subnet_id=$(subnet public-a)
  id=$(aws ec2 run-instances --launch-template "LaunchTemplateName=$LT,Version=\$Default" \
    --subnet-id "$subnet_id" --count 1 --query 'Instances[0].InstanceId' --output text)
  echo "Test instance: $id"
  echo "When you have finished with it: aws ec2 terminate-instances --instance-ids $id"
}

balancer() {
  local vpc a b sg alb tg
  a=$(subnet public-a); b=$(subnet public-b); sg=$(group sg-alb)
  vpc=$(aws ec2 describe-subnets --subnet-ids "$a" --query 'Subnets[0].VpcId' --output text)
  tg=$(aws elbv2 describe-target-groups --names "$TG" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null ||
    aws elbv2 create-target-group --name "$TG" --protocol HTTP --port 3000 --vpc-id "$vpc" \
    --health-check-path /health --health-check-interval-seconds 15 --healthy-threshold-count 2 \
    --unhealthy-threshold-count 3 --query 'TargetGroups[0].TargetGroupArn' --output text)
  alb=$(aws elbv2 describe-load-balancers --names "$ALB" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null ||
    aws elbv2 create-load-balancer --name "$ALB" --type application --scheme internet-facing \
    --subnets "$a" "$b" --security-groups "$sg" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  aws elbv2 wait load-balancer-available --load-balancer-arns "$alb"
  [[ $(aws elbv2 describe-listeners --load-balancer-arn "$alb" --query 'length(Listeners)' --output text) != 0 ]] ||
    aws elbv2 create-listener --load-balancer-arn "$alb" --protocol HTTP --port 80 \
      --default-actions "Type=forward,TargetGroupArn=$tg" >/dev/null
  [[ $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
      --query 'length(AutoScalingGroups)' --output text) != 0 ]] ||
    aws autoscaling create-auto-scaling-group --auto-scaling-group-name "$ASG" \
      --launch-template "LaunchTemplateName=$LT,Version=\$Default" --min-size 2 --desired-capacity 2 --max-size 4 \
      --vpc-zone-identifier "$a,$b" --target-group-arns "$tg" --health-check-type ELB \
      --health-check-grace-period "$GRACE" --default-instance-warmup 180
  aws autoscaling put-scaling-policy --auto-scaling-group-name "$ASG" --policy-name studyvault-cpu-50 \
    --policy-type TargetTrackingScaling --target-tracking-configuration \
    '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ASGAverageCPUUtilization"},"TargetValue":50}' >/dev/null
  echo "Load balancer and Auto Scaling Group ready. Two instances are starting."
  url
}

start() {
  aws rds start-db-instance --db-instance-identifier "$DB_ID" >/dev/null 2>&1 || echo "Database is already on."
  aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --min-size 2 --desired-capacity 2 --max-size 4
  echo "Database on, two instances starting."
  url
}

stop() {
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --min-size 0 --desired-capacity 0
  aws rds stop-db-instance --db-instance-identifier "$DB_ID" >/dev/null
  echo "Instances and database are stopping. The load balancer still costs about USD 0.02 an hour."
}

url() {
  echo "http://$(aws elbv2 describe-load-balancers --names "$ALB" --query 'LoadBalancers[0].DNSName' --output text)"
}

case "${1:-}" in
  template) template "${2:?give the repo URL}" "${3:?give the Git tag}" ;;
  first|balancer|start|stop|url) "$1" ;;
  *) sed -n '2,9p' "$0" ;;
esac
