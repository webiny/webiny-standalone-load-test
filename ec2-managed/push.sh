#!/usr/bin/env bash
# Copies this setup to the three instances through the bucket and starts the API on both API
# machines. Run again after changing a script, or to ship another build.
#   ec2-managed/push.sh <build folder> [more build folders...]
#   DB=webiny_alpha13 ec2-managed/push.sh 6.6.0-alpha.13-postgres-s3 6.6.0-alpha.12-postgres
# The first build is the one started, on database $DB (required). Every build named is
# shipped, so ab.sh can switch between them.
#
# DUMPS names databases to copy from the local Docker stack's Postgres (`<db>_baseline` each) into
# RDS, where <db> is then made from <db>_baseline. Without it, nothing is restored and a new
# database starts empty (fresh install, then scripts/seed.mjs, then reset-db.sh --save).
#   DUMPS="webiny_alpha12" DB=webiny_alpha12 ec2-managed/push.sh 6.6.0-alpha.12-postgres
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -ge 1 ] || { sed -n '2,13p' "$0"; exit 2; }
db=${DB:?set DB, the database to start the API on, e.g. DB=webiny_alpha13}
# shellcheck disable=SC1091
source ec2-managed/state.env
export AWS_REGION
dumps=${DUMPS:-}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for build in "$@"; do
    [ -d "builds/$build/api" ] || { echo "builds/$build/api is missing"; exit 1; }
done

mkdir -p ec2-managed/.ssh
[ -f ec2-managed/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C lt-runner -f ec2-managed/.ssh/id_ed25519

# The API machines: the secrets from the local .env, and the managed services instead of the
# containers compose.yml runs locally.
{
    grep -E '^WEBINY_(ENCRYPTION|HASHING|UPLOAD|SELF_HOSTED)' .env
    echo "AWS_REGION=$AWS_REGION"
    echo "WEBINY_API_URL=http://$ALB_DNS"
    echo "WEBINY_ADMIN_URL=http://$ALB_DNS"
    echo "WEBINY_PG_HOST=$PG_HOST"
    echo "WEBINY_PG_PORT=5432"
    echo "WEBINY_PG_USER=postgres"
    echo "WEBINY_PG_PASSWORD=$PG_PASSWORD"
    echo "WEBINY_PG_SSL=true"
    echo "WEBINY_PG_SSL_CA=/etc/rds-ca.pem"
    echo "WEBINY_PG_POOL_MAX=${WEBINY_PG_POOL_MAX:-10}"
    echo "WEBINY_REDIS_URL=redis://$REDIS_HOST:6379"
    echo "WEBINY_S3_BUCKET=$FILES_BUCKET"
    echo "WEBINY_S3_REGION=$AWS_REGION"
} > "$tmp/env-api"

# The runner: what the load-test scripts read (API_KEY, ADMIN_*), and where everything is.
{
    grep -E '^(API_KEY|ADMIN_EMAIL|ADMIN_PASSWORD)=' .env || true
    echo "AWS_REGION=$AWS_REGION"
    echo "ALB_DNS=$ALB_DNS"
    echo "PG_HOST=$PG_HOST"
    echo "PG_PASSWORD=$PG_PASSWORD"
    echo "API1_IP=$API1_IP"
    echo "API2_IP=$API2_IP"
    echo "TG=$TG"
    echo "RDS_ID=$RDS_ID"
    echo "CACHE=$CACHE"
    echo "WEBINY_BUILD=$1"
    echo "WEBINY_PG_DATABASE=$db"
    echo "LT_HOST=\"EC2 managed: 2x c7g.large API, RDS db.m7g.large, ElastiCache cache.t4g.small, ALB; runner c7g.xlarge\""
} > "$tmp/env-runner"

# Named, not excluded: bsdtar applies --exclude to every path component, and the builds carry
# node_modules of their own.
builds=()
for build in "$@"; do
    builds+=("builds/$build")
done
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$tmp/lt.tgz" ec2-managed/*.yml ec2-managed/*.sh k6 monitor scripts "${builds[@]}"

for d in $dumps; do
    docker compose exec -T postgres pg_dump -U postgres -Fc "${d}_baseline" > "$tmp/${d}_baseline.dump"
    aws s3 cp --quiet "$tmp/${d}_baseline.dump" "s3://$BUCKET/${d}_baseline.dump"
done
aws s3 cp --quiet "$tmp/lt.tgz" "s3://$BUCKET/lt.tgz"
aws s3 cp --quiet "$tmp/env-api" "s3://$BUCKET/env-api"
aws s3 cp --quiet "$tmp/env-runner" "s3://$BUCKET/env-runner"
aws s3 cp --quiet ec2-managed/.ssh/id_ed25519 "s3://$BUCKET/id_ed25519"
aws s3 cp --quiet ec2-managed/.ssh/id_ed25519.pub "s3://$BUCKET/id_ed25519.pub"

for host in api-1 api-2; do
    ec2-managed/ssm.sh "$host" "
set -e
test -f /var/lib/lt-ready
aws s3 cp --quiet s3://$BUCKET/lt.tgz /tmp/lt.tgz && tar -xzf /tmp/lt.tgz -C /opt/lt
aws s3 cp --quiet s3://$BUCKET/env-api /opt/lt/.env
aws s3 cp --quiet s3://$BUCKET/id_ed25519.pub /tmp/key.pub
grep -qf /tmp/key.pub /home/ec2-user/.ssh/authorized_keys 2> /dev/null || cat /tmp/key.pub >> /home/ec2-user/.ssh/authorized_keys
chown -R ec2-user /opt/lt
echo $host ready"
done

ec2-managed/ssm.sh runner "
set -e
test -f /var/lib/lt-ready
aws s3 cp --quiet s3://$BUCKET/lt.tgz /tmp/lt.tgz && tar -xzf /tmp/lt.tgz -C /opt/lt
aws s3 cp --quiet s3://$BUCKET/env-runner /opt/lt/.env
mkdir -p /root/.ssh /opt/lt/results && chmod 777 /opt/lt/results
aws s3 cp --quiet s3://$BUCKET/id_ed25519 /root/.ssh/id_ed25519 && chmod 600 /root/.ssh/id_ed25519
for ip in $API1_IP $API2_IP; do
    ssh -o StrictHostKeyChecking=accept-new ec2-user@\$ip true
done
dc() { docker compose --project-directory /opt/lt -f ec2-managed/compose.runner.yml \"\$@\"; }
for d in $dumps; do
    aws s3 cp --quiet s3://$BUCKET/\${d}_baseline.dump /tmp/\${d}_baseline.dump
    dc run --rm -T psql -d postgres -v ON_ERROR_STOP=1 -qc \"drop database if exists \${d}_baseline\" -c \"create database \${d}_baseline\"
    dc run --rm -T --entrypoint pg_restore psql --no-owner --no-privileges -d \${d}_baseline /tmp/\${d}_baseline.dump
    dc run --rm -T psql -d postgres -v ON_ERROR_STOP=1 -qc \"drop database if exists \$d\" -c \"create database \$d template \${d}_baseline\"
done
dc run --rm -T psql -d postgres -Atc \"select 1 from pg_database where datname = '$db'\" | grep -q 1 ||
    dc run --rm -T psql -d postgres -v ON_ERROR_STOP=1 -qc \"create database $db\"
dc run --rm -T psql -d postgres -Atc \"select datname from pg_database where not datistemplate order by 1\"
ec2-managed/api.sh up
echo runner ready"
