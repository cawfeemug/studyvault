#!/bin/bash
# Network for StudyVault (Role A, part 1). Run in AWS CloudShell:  bash network.sh
# Safe to run again: anything that already exists is reused.
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""

tag() { echo "ResourceType=$1,Tags=[{Key=Name,Value=$2}]"; }
found() { [[ -n "$1" && "$1" != None ]]; }

# VPC
VPC=$(aws ec2 describe-vpcs --filters Name=tag:Name,Values=studyvault-vpc --query 'Vpcs[0].VpcId' --output text)
found "$VPC" || VPC=$(aws ec2 create-vpc --cidr-block 10.0.0.0/16 \
  --tag-specifications "$(tag vpc studyvault-vpc)" --query Vpc.VpcId --output text)
aws ec2 modify-vpc-attribute --vpc-id "$VPC" --enable-dns-support
aws ec2 modify-vpc-attribute --vpc-id "$VPC" --enable-dns-hostnames
echo "studyvault-vpc: $VPC"

# Subnets
subnet() {  # subnet NAME CIDR ZONE: prints the subnet id
  local id
  id=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$1" \
    --query 'Subnets[0].SubnetId' --output text)
  found "$id" || id=$(aws ec2 create-subnet --vpc-id "$VPC" --cidr-block "$2" --availability-zone "$3" \
    --tag-specifications "$(tag subnet "$1")" --query Subnet.SubnetId --output text)
  echo "$id"
}
PUBLIC_A=$(subnet public-a 10.0.1.0/24 us-east-1a)
PUBLIC_B=$(subnet public-b 10.0.2.0/24 us-east-1b)
PRIVATE_A=$(subnet private-a 10.0.21.0/24 us-east-1a)
PRIVATE_B=$(subnet private-b 10.0.22.0/24 us-east-1b)
# EC2 needs a public address to download packages at boot (there is no NAT Gateway)
for id in "$PUBLIC_A" "$PUBLIC_B"; do
  aws ec2 modify-subnet-attribute --subnet-id "$id" --map-public-ip-on-launch
done
echo "subnets: public $PUBLIC_A $PUBLIC_B, private $PRIVATE_A $PRIVATE_B"

# Internet gateway
IGW=$(aws ec2 describe-internet-gateways --filters Name=tag:Name,Values=studyvault-igw \
  --query 'InternetGateways[0].InternetGatewayId' --output text)
found "$IGW" || IGW=$(aws ec2 create-internet-gateway --tag-specifications "$(tag internet-gateway studyvault-igw)" \
  --query InternetGateway.InternetGatewayId --output text)
ATTACHED=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW" \
  --query 'InternetGateways[0].Attachments[0].VpcId' --output text)
found "$ATTACHED" || aws ec2 attach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC"
echo "studyvault-igw: $IGW"

# Route tables
route_table() {  # route_table NAME SUBNET SUBNET: prints the route table id
  local id name=$1; shift
  id=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$name" \
    --query 'RouteTables[0].RouteTableId' --output text)
  if ! found "$id"; then
    id=$(aws ec2 create-route-table --vpc-id "$VPC" --tag-specifications "$(tag route-table "$name")" \
      --query RouteTable.RouteTableId --output text)
    for subnet_id in "$@"; do
      aws ec2 associate-route-table --route-table-id "$id" --subnet-id "$subnet_id" >/dev/null
    done
  fi
  echo "$id"
}
PUBLIC_RT=$(route_table studyvault-public-rt "$PUBLIC_A" "$PUBLIC_B")
PRIVATE_RT=$(route_table studyvault-private-rt "$PRIVATE_A" "$PRIVATE_B")  # local traffic only
DEFAULT_ROUTE=$(aws ec2 describe-route-tables --route-table-ids "$PUBLIC_RT" \
  --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].GatewayId | [0]" --output text)
found "$DEFAULT_ROUTE" || aws ec2 create-route --route-table-id "$PUBLIC_RT" \
  --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW" >/dev/null
echo "route tables: public $PUBLIC_RT, private $PRIVATE_RT"

# Free S3 gateway endpoint on the public route table
ENDPOINT=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC" \
  Name=service-name,Values=com.amazonaws.us-east-1.s3 --query 'VpcEndpoints[0].VpcEndpointId' --output text)
found "$ENDPOINT" || ENDPOINT=$(aws ec2 create-vpc-endpoint --vpc-id "$VPC" --vpc-endpoint-type Gateway \
  --service-name com.amazonaws.us-east-1.s3 --route-table-ids "$PUBLIC_RT" \
  --tag-specifications "$(tag vpc-endpoint studyvault-s3)" --query VpcEndpoint.VpcEndpointId --output text)
echo "S3 endpoint: $ENDPOINT"

# Security groups: internet -> ALB:80 -> app:3000 -> MySQL:3306
# AWS does not allow group names that start with "sg-", so the real names are
# studyvault-sg-alb and so on. The Name tag keeps the name used in the design.
group() {  # group NAME DESCRIPTION: prints the group id
  local id
  id=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$1" \
    --query 'SecurityGroups[0].GroupId' --output text)
  found "$id" || id=$(aws ec2 create-security-group --vpc-id "$VPC" --group-name "studyvault-$1" --description "$2" \
    --tag-specifications "$(tag security-group "$1")" --query GroupId --output text)
  echo "$id"
}
allow() {  # allow GROUP PORT --cidr X | --source-group X: skipped if the group already has a rule
  local rules
  rules=$(aws ec2 describe-security-groups --group-ids "$1" --query 'length(SecurityGroups[0].IpPermissions)' --output text)
  [[ $rules != 0 ]] || aws ec2 authorize-security-group-ingress --group-id "$1" --protocol tcp --port "$2" "$3" "$4" >/dev/null
}
SG_ALB=$(group sg-alb "Public web traffic")
SG_APP=$(group sg-app "App, reached only from the ALB")
SG_DB=$(group sg-db "MySQL, reached only from the app")
allow "$SG_ALB" 80 --cidr 0.0.0.0/0
allow "$SG_APP" 3000 --source-group "$SG_ALB"
allow "$SG_DB" 3306 --source-group "$SG_APP"
echo "security groups: sg-alb $SG_ALB, sg-app $SG_APP, sg-db $SG_DB"

# RDS subnet group (needs two zones, even for a Single-AZ database)
aws rds describe-db-subnet-groups --db-subnet-group-name studyvault-db-subnets >/dev/null 2>&1 ||
  aws rds create-db-subnet-group --db-subnet-group-name studyvault-db-subnets \
    --db-subnet-group-description "StudyVault private subnets" --subnet-ids "$PRIVATE_A" "$PRIVATE_B" >/dev/null
echo "RDS subnet group: studyvault-db-subnets"
echo "Network ready."
