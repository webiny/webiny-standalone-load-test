#!/usr/bin/env bash
# Removes everything ec2-managed/up.sh created (ids from ec2-managed/state.env), both buckets'
# contents included. Pull results first (ec2-managed/pull.sh). Takes about 10 minutes, most of it
# waiting for RDS. Every step runs even when one before it failed, so a half-made setup goes too;
# run it again if something was still in use.
set -uo pipefail
cd "$(dirname "$0")"
# shellcheck disable=SC1091
source state.env
export AWS_REGION
failed=""
step() { "$@" > /dev/null || failed=1; }

[ -n "${LISTENER:-}" ] && step aws elbv2 delete-listener --listener-arn "$LISTENER"
[ -n "${ALB:-}" ] && step aws elbv2 delete-load-balancer --load-balancer-arn "$ALB"
[ -n "${RDS_ID:-}" ] && step aws rds delete-db-instance --db-instance-identifier "$RDS_ID" --skip-final-snapshot --delete-automated-backups
[ -n "${CACHE:-}" ] && step aws elasticache delete-replication-group --replication-group-id "$CACHE"
instances="${API1:-} ${API2:-} ${RUNNER:-}"
if [ -n "${instances// /}" ]; then
    # shellcheck disable=SC2086
    step aws ec2 terminate-instances --instance-ids $instances
    # shellcheck disable=SC2086
    step aws ec2 wait instance-terminated --instance-ids $instances
fi
[ -n "${ALB:-}" ] && step aws elbv2 wait load-balancers-deleted --load-balancer-arns "$ALB"
[ -n "${TG:-}" ] && step aws elbv2 delete-target-group --target-group-arn "$TG"
if [ -n "${ROLE:-}" ]; then
    step aws iam remove-role-from-instance-profile --instance-profile-name "$ROLE" --role-name "$ROLE"
    step aws iam delete-instance-profile --instance-profile-name "$ROLE"
    step aws iam detach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
    step aws iam delete-role-policy --role-name "$ROLE" --policy-name lt
    step aws iam delete-role --role-name "$ROLE"
fi
[ -n "${BUCKET:-}" ] && step aws s3 rb "s3://$BUCKET" --force
[ -n "${FILES_BUCKET:-}" ] && step aws s3 rb "s3://$FILES_BUCKET" --force
if [ -n "${RDS_ID:-}" ]; then
    echo "waiting for RDS to go..."
    step aws rds wait db-instance-deleted --db-instance-identifier "$RDS_ID"
fi
[ -n "${DB_SUBNET_GROUP:-}" ] && step aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP"
if [ -n "${CACHE:-}" ]; then
    while aws elasticache describe-replication-groups --replication-group-id "$CACHE" > /dev/null 2>&1; do
        sleep 15
    done
fi
[ -n "${CACHE_SUBNET_GROUP:-}" ] && step aws elasticache delete-cache-subnet-group --cache-subnet-group-name "$CACHE_SUBNET_GROUP"
# The load balancer's network interfaces go a little after it does; the group can't go before them.
for i in $(seq 1 20); do
    aws ec2 delete-security-group --group-id "$SG" > /dev/null 2>&1 && break
    [ "$i" = 20 ] && failed=1
    sleep 15
done
step aws ec2 delete-subnet --subnet-id "$SUBNET_A"
step aws ec2 delete-subnet --subnet-id "$SUBNET_B"
step aws ec2 delete-route-table --route-table-id "$RTB"
step aws ec2 detach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC"
step aws ec2 delete-internet-gateway --internet-gateway-id "$IGW"
step aws ec2 delete-vpc --vpc-id "$VPC"
if [ -n "$failed" ]; then
    echo "some steps failed (see above); state.env kept, run down.sh again"
    exit 1
fi
mv state.env "state.env.deleted-$(date +%Y%m%d-%H%M%S)"
echo "removed"
