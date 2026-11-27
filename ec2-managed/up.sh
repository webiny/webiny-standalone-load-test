#!/usr/bin/env bash
# Creates the multi-machine setup for the load tests on managed AWS services and records every id
# in ec2-managed/state.env, so ec2-managed/down.sh removes exactly what this made:
#   - a VPC of its own (10.89.0.0/16) with two public subnets: the load balancer, RDS and
#     ElastiCache need two availability zones. The instances all run in the first one. The
#     security group lets everything in the VPC reach everything else, and nothing in from outside.
#     Access is through SSM only.
#   - api-1, api-2: c7g.large each (2 Graviton cores, 4 GB), one API process per machine.
#   - runner: c7g.xlarge for k6, the Node clients and the samplers, so the load generator never
#     competes with what it measures. scripts run from here (ec2-managed/run.sh).
#   - RDS Postgres 17 on db.m7g.large (2 vCPUs, 8 GB), single-AZ, TLS required.
#   - ElastiCache Valkey 8 on cache.t4g.small, one node, no TLS (inside the VPC only).
#   - an internal Application Load Balancer, round-robin to the two API machines on port 3000.
#   - a bucket for uploaded files (WEBINY_S3_BUCKET), and one to move builds, dumps and results.
# Takes about 15 minutes, most of it waiting for RDS. Safe to run again after a failure: a step
# whose id is already in state.env is skipped, so it carries on where it stopped.
#   AWS_PROFILE=default ec2-managed/up.sh
set -euo pipefail
cd "$(dirname "$0")"
export AWS_REGION=${AWS_REGION:-eu-central-1}
state=state.env
touch "$state"
# shellcheck disable=SC1090
source "$state"
has() { grep -q "^$1=" "$state"; }

tag="webiny-lt-managed"
tags() { echo "ResourceType=$1,Tags=[{Key=Name,Value=$tag-$2},{Key=Project,Value=$tag}]"; }
save() { echo "$1=$2" >> "$state"; }

account=$(aws sts get-caller-identity --query Account --output text)
has AWS_REGION || save AWS_REGION "$AWS_REGION"

if ! has SG; then
vpc=$(aws ec2 create-vpc --cidr-block 10.89.0.0/16 --tag-specifications "$(tags vpc vpc)" --query Vpc.VpcId --output text)
save VPC "$vpc"
aws ec2 modify-vpc-attribute --vpc-id "$vpc" --enable-dns-hostnames
igw=$(aws ec2 create-internet-gateway --tag-specifications "$(tags internet-gateway igw)" --query InternetGateway.InternetGatewayId --output text)
save IGW "$igw"
aws ec2 attach-internet-gateway --vpc-id "$vpc" --internet-gateway-id "$igw"
rtb=$(aws ec2 create-route-table --vpc-id "$vpc" --tag-specifications "$(tags route-table rtb)" --query RouteTable.RouteTableId --output text)
save RTB "$rtb"
aws ec2 create-route --route-table-id "$rtb" --destination-cidr-block 0.0.0.0/0 --gateway-id "$igw" > /dev/null
subnet() {
    local id
    id=$(aws ec2 create-subnet --vpc-id "$vpc" --cidr-block "$1" --availability-zone "$2" \
        --tag-specifications "$(tags subnet "subnet-$2")" --query Subnet.SubnetId --output text)
    aws ec2 modify-subnet-attribute --subnet-id "$id" --map-public-ip-on-launch
    aws ec2 associate-route-table --route-table-id "$rtb" --subnet-id "$id" > /dev/null
    echo "$id"
}
subnet_a=$(subnet 10.89.1.0/24 "${AWS_REGION}a")
save SUBNET_A "$subnet_a"
subnet_b=$(subnet 10.89.2.0/24 "${AWS_REGION}b")
save SUBNET_B "$subnet_b"
# No inbound rule from outside: the public IPs are only for outbound (packages, images, SSM).
sg=$(aws ec2 create-security-group --vpc-id "$vpc" --group-name "$tag" --description "$tag: inside the VPC only" \
    --tag-specifications "$(tags security-group sg)" --query GroupId --output text)
save SG "$sg"
aws ec2 authorize-security-group-ingress --group-id "$sg" --protocol -1 --source-group "$sg" > /dev/null
fi
vpc=$(grep '^VPC=' "$state" | cut -d= -f2)
subnet_a=$(grep '^SUBNET_A=' "$state" | cut -d= -f2)
subnet_b=$(grep '^SUBNET_B=' "$state" | cut -d= -f2)
sg=$(grep '^SG=' "$state" | cut -d= -f2)

if ! has FILES_BUCKET; then
suffix="$account-$(openssl rand -hex 3)"
bucket() {
    aws s3api create-bucket --bucket "$1" --create-bucket-configuration LocationConstraint="$AWS_REGION" > /dev/null
    aws s3api put-public-access-block --bucket "$1" --public-access-block-configuration \
        BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
}
bucket "$tag-$suffix"
save BUCKET "$tag-$suffix"
bucket "$tag-files-$suffix"
save FILES_BUCKET "$tag-files-$suffix"
fi
bucket=$(grep '^BUCKET=' "$state" | cut -d= -f2)
files_bucket=$(grep '^FILES_BUCKET=' "$state" | cut -d= -f2)

# Started early: RDS and ElastiCache take the longest, and the rest is made while they come up.
if ! has RDS_ID; then
pg_password=$(openssl rand -hex 16)
save PG_PASSWORD "$pg_password"
aws rds create-db-subnet-group --db-subnet-group-name "$tag" --db-subnet-group-description "$tag" \
    --subnet-ids "$subnet_a" "$subnet_b" > /dev/null
save DB_SUBNET_GROUP "$tag"
aws rds create-db-instance --db-instance-identifier "$tag" --engine postgres --engine-version 17 \
    --db-instance-class db.m7g.large --storage-type gp3 --allocated-storage 50 \
    --master-username postgres --master-user-password "$pg_password" \
    --db-subnet-group-name "$tag" --vpc-security-group-ids "$sg" --availability-zone "${AWS_REGION}a" \
    --no-publicly-accessible --no-multi-az --backup-retention-period 0 \
    --enable-performance-insights --tags "Key=Project,Value=$tag" > /dev/null
save RDS_ID "$tag"
fi

if ! has CACHE; then
has CACHE_SUBNET_GROUP || aws elasticache create-cache-subnet-group --cache-subnet-group-name "$tag" --cache-subnet-group-description "$tag" \
    --subnet-ids "$subnet_a" "$subnet_b" > /dev/null
has CACHE_SUBNET_GROUP || save CACHE_SUBNET_GROUP "$tag"
# Plain redis:// inside the VPC; the API's WEBINY_REDIS_URL would need rediss:// otherwise.
aws elasticache create-replication-group --replication-group-id "$tag" --replication-group-description "$tag" \
    --engine valkey --engine-version 8.0 --cache-node-type cache.t4g.small --num-cache-clusters 1 --no-transit-encryption-enabled \
    --cache-subnet-group-name "$tag" --security-group-ids "$sg" --preferred-cache-cluster-a-zs "${AWS_REGION}a" \
    --tags "Key=Project,Value=$tag" > /dev/null
save CACHE "$tag"
fi

role="$tag-ec2"
if ! has ROLE; then
aws iam create-role --role-name "$role" --assume-role-policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
save ROLE "$role"
aws iam attach-role-policy --role-name "$role" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
# The API machines use the files bucket through the instance role (no WEBINY_S3_ACCESS_KEY_ID).
# The runner reads the load balancer's target health and the RDS and ElastiCache metrics.
aws iam put-role-policy --role-name "$role" --policy-name lt --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
    {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:DeleteObject\",\"s3:ListBucket\",\"s3:AbortMultipartUpload\",\"s3:ListMultipartUploadParts\"],
     \"Resource\":[\"arn:aws:s3:::$bucket\",\"arn:aws:s3:::$bucket/*\",\"arn:aws:s3:::$files_bucket\",\"arn:aws:s3:::$files_bucket/*\"]},
    {\"Effect\":\"Allow\",\"Action\":[\"elasticloadbalancing:DescribeTargetHealth\",\"cloudwatch:GetMetricStatistics\"],\"Resource\":\"*\"}]}"
aws iam create-instance-profile --instance-profile-name "$role" > /dev/null
aws iam add-role-to-instance-profile --instance-profile-name "$role" --role-name "$role"
# A new instance profile takes a few seconds before EC2 accepts it.
sleep 15
fi

if ! has RUNNER_IP; then
ami=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 --query Parameter.Value --output text)
userdata=$(base64 < userdata.sh)
launch() {
    aws ec2 run-instances --image-id "$ami" --instance-type "$1" --subnet-id "$subnet_a" --security-group-ids "$sg" \
        --iam-instance-profile Name="$role" --user-data "$userdata" \
        --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=40,VolumeType=gp3,DeleteOnTermination=true}' \
        --metadata-options HttpTokens=required,HttpPutResponseHopLimit=2 \
        --tag-specifications "$(tags instance "$2")" --query 'Instances[0].InstanceId' --output text
}
api1=$(launch c7g.large api-1)
save API1 "$api1"
api2=$(launch c7g.large api-2)
save API2 "$api2"
runner=$(launch c7g.xlarge runner)
save RUNNER "$runner"
aws ec2 wait instance-running --instance-ids "$api1" "$api2" "$runner"
ip() { aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text; }
save API1_IP "$(ip "$api1")"
save API2_IP "$(ip "$api2")"
save RUNNER_IP "$(ip "$runner")"
fi
api1=$(grep '^API1=' "$state" | cut -d= -f2)
api2=$(grep '^API2=' "$state" | cut -d= -f2)

if ! has LISTENER; then
# Internal: the runner is inside the VPC, and nothing outside needs to reach the API.
alb=$(aws elbv2 create-load-balancer --name "$tag" --scheme internal --type application \
    --subnets "$subnet_a" "$subnet_b" --security-groups "$sg" --tags "Key=Project,Value=$tag" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text)
save ALB "$alb"
save ALB_DNS "$(aws elbv2 describe-load-balancers --load-balancer-arns "$alb" --query 'LoadBalancers[0].DNSName' --output text)"
# There is no health route: any HTTP answer on /graphql (it is 4xx for a GET) means the process
# is up. Deregistration delay 30 s instead of 300, so a restarted machine's slot frees up as it
# did behind nginx; the idle timeout stays at the default 60 s.
tg=$(aws elbv2 create-target-group --name "$tag" --protocol HTTP --port 3000 --vpc-id "$vpc" --target-type instance \
    --health-check-path /graphql --matcher HttpCode=200-499 --health-check-interval-seconds 10 \
    --healthy-threshold-count 2 --unhealthy-threshold-count 2 \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
save TG "$tg"
aws elbv2 modify-target-group-attributes --target-group-arn "$tg" \
    --attributes Key=deregistration_delay.timeout_seconds,Value=30 > /dev/null
aws elbv2 register-targets --target-group-arn "$tg" --targets "Id=$api1" "Id=$api2"
listener=$(aws elbv2 create-listener --load-balancer-arn "$alb" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$tg" --query 'Listeners[0].ListenerArn' --output text)
save LISTENER "$listener"
fi

echo "waiting for RDS and ElastiCache..."
aws rds wait db-instance-available --db-instance-identifier "$tag"
has PG_HOST || save PG_HOST "$(aws rds describe-db-instances --db-instance-identifier "$tag" --query 'DBInstances[0].Endpoint.Address' --output text)"
while [ "$(aws elasticache describe-replication-groups --replication-group-id "$tag" --query 'ReplicationGroups[0].Status' --output text)" != available ]; do
    sleep 15
done
has REDIS_HOST || save REDIS_HOST "$(aws elasticache describe-replication-groups --replication-group-id "$tag" \
    --query 'ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address' --output text)"
grep -v PASSWORD "$state"
