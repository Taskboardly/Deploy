#!/usr/bin/env bash
# Tạo hạ tầng AWS một lần: key pair, security group, EC2 (Ubuntu 24.04) + Elastic IP.
# Cần AWS CLI v2 đã đăng nhập (`aws login` hoặc `aws configure`).
# Chạy lại an toàn: tài nguyên đã có (theo tên/tag) sẽ được dùng lại.
# Dùng: ./provision.sh            (mặc định ap-southeast-2 Sydney, t3.micro)
#       REGION=ap-southeast-2 INSTANCE_TYPE=t3.small ./provision.sh
set -euo pipefail
cd "$(dirname "$0")"

REGION="${REGION:-ap-southeast-2}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
DISK_GB="${DISK_GB:-20}"
NAME=backlog
KEY_FILE="$HOME/.ssh/backlog-aws"
export AWS_REGION="$REGION" AWS_PAGER=""

[ -f "$KEY_FILE" ] || ssh-keygen -t ed25519 -N "" -C backlog-aws -f "$KEY_FILE"

if ! aws ec2 describe-key-pairs --key-names "$NAME" >/dev/null 2>&1; then
  aws ec2 import-key-pair --key-name "$NAME" --public-key-material "fileb://$KEY_FILE.pub" >/dev/null
  echo "+ key pair $NAME"
fi

VPC_ID=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$NAME-sg" Name=vpc-id,Values="$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG_ID" = "None" ]; then
  SG_ID=$(aws ec2 create-security-group --group-name "$NAME-sg" --description "Taskboardly web + ssh" \
    --vpc-id "$VPC_ID" --query GroupId --output text)
  MY_IP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
  aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$MY_IP/32,Description=ssh-admin}]" \
    "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0}]" \
    "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0}]" \
    "IpProtocol=udp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0}]" >/dev/null
  echo "+ security group $SG_ID (ssh chỉ mở cho $MY_IP)"
fi

INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values="$NAME" Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$INSTANCE_ID" = "None" ]; then
  AMI_ID=$(aws ssm get-parameter \
    --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
    --query Parameter.Value --output text)
  INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
    --key-name "$NAME" --security-group-ids "$SG_ID" \
    --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=$DISK_GB,VolumeType=gp3,DeleteOnTermination=true}" \
    --user-data file://server-init.sh \
    --metadata-options HttpTokens=required \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME}]" "ResourceType=volume,Tags=[{Key=Name,Value=$NAME}]" \
    --query 'Instances[0].InstanceId' --output text)
  echo "+ instance $INSTANCE_ID ($INSTANCE_TYPE, $AMI_ID)"
fi
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

ALLOC_ID=$(aws ec2 describe-addresses --filters Name=tag:Name,Values="$NAME" --query 'Addresses[0].AllocationId' --output text)
if [ "$ALLOC_ID" = "None" ]; then
  ALLOC_ID=$(aws ec2 allocate-address --domain vpc \
    --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=$NAME}]" --query AllocationId --output text)
  echo "+ elastic ip $ALLOC_ID"
fi
aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" >/dev/null
IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].PublicIp' --output text)

echo "$IP" > .server-ip
echo
echo "Server: ubuntu@$IP   (ssh -i $KEY_FILE ubuntu@$IP)"
echo "Domain mặc định: ${IP//./-}.sslip.io"
echo "Tiếp theo: ./deploy.sh"
