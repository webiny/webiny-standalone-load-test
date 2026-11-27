#!/usr/bin/env bash
# On the runner: the ec2-managed counterpart of scripts/run.sh. Runs one k6 script, or a Node
# client script from scripts/ (name ending in .mjs), and keeps everything about the run in
# results/<timestamp>-<name>/, with the same file names, so scripts/steps.mjs and
# scripts/resources.mjs read it unchanged:
#   meta.txt        build, database, where everything runs, k6 arguments
#   k6.json.gz      every k6 data point
#   summary.txt     k6's end-of-test summary
#   steps.md        per-step report (scripts/steps.mjs)
#   stats.csv       every 5 s: CPU and memory of the API container on each machine (api-1, api-2),
#                   and the 1-minute load average of each machine (api-1-host, api-2-host, host)
#   pg.csv          Postgres connections by state every 5 s
#   pg-top.txt      the 15 statements with the most total time (pg_stat_statements)
#   cloudwatch.csv  RDS and ElastiCache CPU and connections per minute, from CloudWatch
#   logs/*.log      API logs from both machines; LTMON lines carry RSS and loop lag
#
#   ec2-managed/run.sh <name> <k6 script> [k6 run args...]
#   ec2-managed/run.sh read-ramp ramp.js -e SCENARIO=read -e START=20 -e STEP=20
set -euo pipefail
cd /opt/lt

name=$1
script=$2
shift 2

# WEBINY_BUILD and WEBINY_PG_DATABASE from the caller (ab.sh) win over .env.
caller_build=${WEBINY_BUILD:-}
caller_db=${WEBINY_PG_DATABASE:-}
set -a
# shellcheck disable=SC1091
source .env
set +a
WEBINY_BUILD=${caller_build:-$WEBINY_BUILD}
WEBINY_PG_DATABASE=${caller_db:-$WEBINY_PG_DATABASE}
export WEBINY_BUILD WEBINY_PG_DATABASE
db=${WEBINY_PG_DATABASE:?}
dc() { docker compose --project-directory /opt/lt -f ec2-managed/compose.runner.yml "$@"; }
psql() { dc run --rm -T psql -d "$db" -At -F, -c "$1"; }
# The load-test key of this run's database (the one with the hand-added `tasks` permission), so
# the key always matches the database whatever .env says. LT_API_KEY overrides it.
API_KEY=${LT_API_KEY:-$(psql "select token from webiny_core_api_keys where data like '%\"tasks\"%' limit 1")}
[ -n "$API_KEY" ] || { echo "no load-test key in $db (scripts/install.mjs creates one)" >&2; exit 1; }
export API_KEY

dir="results/$(date +%Y%m%d-%H%M%S)-${name}"
mkdir -p "$dir/logs"
chmod 777 "$dir"
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)

{
    echo "name: $name"
    echo "started: $started"
    echo "build: $WEBINY_BUILD"
    echo "database: $db"
    echo "k6: $script $*"
    echo "WEBINY_PG_POOL_MAX: ${WEBINY_PG_POOL_MAX:-10 (default)}"
    echo "host: $LT_HOST"
    echo "API: http://$ALB_DNS (internal ALB) -> api-1 $API1_IP, api-2 $API2_IP, port 3000, no container limits"
} > "$dir/meta.txt"

psql "create extension if not exists pg_stat_statements" > /dev/null
psql "select pg_stat_statements_reset()" > /dev/null

# One SSH connection per machine for the whole run, instead of one per sample.
ssh_opts=(-o BatchMode=yes -o ControlMaster=auto -o "ControlPath=/tmp/lt-ssh-%h" -o ControlPersist=10m)
echo "time,container,cpu,mem" > "$dir/stats.csv"
(
    while true; do
        now=$(date -u +%H:%M:%S)
        for entry in "api-1 $API1_IP" "api-2 $API2_IP"; do
            read -r svc ip <<< "$entry"
            ssh "${ssh_opts[@]}" "ec2-user@$ip" \
                "docker stats --no-stream --format '{{.CPUPerc}},{{.MemUsage}}' lt-api; echo \"\$(cut -d' ' -f1 /proc/loadavg),\$(nproc)\"" 2> /dev/null |
                awk -v now="$now" -v svc="$svc" 'NR == 1 { print now "," svc "," $0 } NR == 2 { print now "," svc "-host," $0 }' >> "$dir/stats.csv" || true
        done
        echo "$now,host,$(cut -d' ' -f1 /proc/loadavg),$(nproc)" >> "$dir/stats.csv"
        sleep 5
    done
) &
stats_pid=$!

# A single psql container for the whole run: starting one every 5 s would cost the runner, which
# also runs k6, more CPU than the samples are worth.
echo "time,state,wait_event_type,count" > "$dir/pg.csv"
pg_sampler=$(docker run -d --rm --network host -v /etc/rds-ca.pem:/etc/rds-ca.pem:ro -v "/opt/lt/$dir:/out" \
    -e PGHOST="$PG_HOST" -e PGUSER=postgres -e PGPASSWORD="$PG_PASSWORD" -e PGSSLMODE=verify-full \
    -e PGSSLROOTCERT=/etc/rds-ca.pem -e PGDATABASE="$db" --entrypoint sh postgres:17 -c \
    "while true; do now=\$(date -u +%H:%M:%S); psql -At -F, -c \"select state, coalesce(wait_event_type, ''), count(*) from pg_stat_activity where datname = '$db' and pid <> pg_backend_pid() group by 1, 2\" | sed \"s/^/\$now,/\" >> /out/pg.csv; sleep 5; done")

trap 'kill $stats_pid 2> /dev/null; docker stop -t 1 $pg_sampler > /dev/null 2>&1 || true' EXIT

set +e
if [[ "$script" == *.mjs ]]; then
    # A Node client script (scripts/). Extra arguments are `-e NAME=value` pairs, as for k6. OUT
    # points at the run's folder for the script's report.
    dc run --rm -e API_KEY="$API_KEY" -e OUT="/results/${dir#results/}/report.json" \
        "$@" client node "/lt/scripts/$script" 2>&1 | tee "$dir/summary.txt"
    k6_exit=${PIPESTATUS[0]}
else
    dc run --rm -e API_KEY="$API_KEY" k6 run \
        --out "json=/results/${dir#results/}/k6.json.gz" \
        "/scripts/$script" "$@" 2>&1 | tee "$dir/summary.txt"
    k6_exit=${PIPESTATUS[0]}
fi
set -e
ended=$(date -u +%Y-%m-%dT%H:%M:%SZ)

kill $stats_pid 2> /dev/null || true
docker stop -t 1 "$pg_sampler" > /dev/null 2>&1 || true

ec2-managed/api.sh logs "$started" "/opt/lt/$dir/logs"
psql "select round(total_exec_time)::text || ' ms total', calls, round(mean_exec_time::numeric, 2) || ' ms mean', left(regexp_replace(query, '\s+', ' ', 'g'), 300) from pg_stat_statements order by total_exec_time desc limit 15" > "$dir/pg-top.txt" || true

# CloudWatch has the managed services' own CPU, which nothing inside the VPC can sample. Per
# minute; the last minute of the run may not be in yet.
echo "time,metric,average,maximum" > "$dir/cloudwatch.csv"
metric() {
    aws cloudwatch get-metric-statistics --namespace "$1" --metric-name "$2" --dimensions "Name=$3,Value=$4" \
        --start-time "$started" --end-time "$ended" --period 60 --statistics Average Maximum \
        --query 'Datapoints[].[Timestamp,Average,Maximum]' --output text |
        sort | awk -v m="$5" -v OFS=, '{ print substr($1, 12, 8), m, $2, $3 }' >> "$dir/cloudwatch.csv" || true
}
metric AWS/RDS CPUUtilization DBInstanceIdentifier "$RDS_ID" rds-cpu
metric AWS/RDS DatabaseConnections DBInstanceIdentifier "$RDS_ID" rds-connections
metric AWS/RDS FreeableMemory DBInstanceIdentifier "$RDS_ID" rds-freeable-memory
metric AWS/ElastiCache EngineCPUUtilization ReplicationGroupId "$CACHE" valkey-cpu
metric AWS/ElastiCache CurrConnections ReplicationGroupId "$CACHE" valkey-connections

if [ -f "$dir/k6.json.gz" ]; then
    node scripts/steps.mjs "$dir/k6.json.gz" --md > "$dir/steps.md" || true
    cat "$dir/steps.md"
fi
echo "k6 exit: $k6_exit"
echo "results: $dir"
