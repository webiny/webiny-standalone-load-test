#!/usr/bin/env bash
# On the runner: the ec2-managed counterpart of scripts/reset-db.sh. Puts the database back to
# its saved baseline, so every run starts from the same data. Both API processes are stopped while
# the database is swapped, since Postgres can't copy or drop a database with open connections.
#   ec2-managed/reset-db.sh          restore $WEBINY_PG_DATABASE from <name>_baseline
#   ec2-managed/reset-db.sh --save   save the current database as <name>_baseline
# Uploaded files in the bucket are not part of the baseline and are not touched.
set -euo pipefail
cd /opt/lt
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
psql() {
    docker compose --project-directory /opt/lt -f ec2-managed/compose.runner.yml run --rm -T psql \
        -d postgres -v ON_ERROR_STOP=1 -qc "$1"
}
# Anything still connected (a psql left over, a sampler) blocks the swap; the API is stopped first.
terminate() {
    psql "select pg_terminate_backend(pid) from pg_stat_activity where datname in ('$db', '${db}_baseline') and pid <> pg_backend_pid()" > /dev/null
}
ec2-managed/api.sh stop
terminate
if [ "${1:-}" = "--save" ]; then
    psql "drop database if exists ${db}_baseline"
    psql "create database ${db}_baseline template ${db}"
else
    psql "drop database ${db}"
    psql "create database ${db} template ${db}_baseline"
fi
# The baseline keeps no scheduler, task or websocket rows; the processes rebuild their state.
ec2-managed/api.sh start
echo "database reset, both API machines answering and healthy behind the load balancer"
