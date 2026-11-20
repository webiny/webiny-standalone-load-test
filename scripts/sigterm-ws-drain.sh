#!/usr/bin/env bash
# SIGTERM a process with a mutation in flight and check that the mutation's websocket message still
# reaches sockets on the other process (it goes through Valkey, which the process closes last).
#   scripts/sigterm-ws-drain.sh [lock_seconds=3] [delay_seconds=1]
# Sockets on api-2, the mutation on api-1, both direct (not through nginx). The CMS entries table
# (folders are entries) is held locked for `lock_seconds`, so the createFolder mutation waits in
# Postgres; `delay_seconds` after it is sent, api-1 gets SIGTERM. A lock longer than the 8 s shutdown limit shows what
# happens to a request that does not finish in time. api-1 is started again at the end.
# Writes report.json, timeline.txt and api-1.log into results/<timestamp>-sigterm-ws-drain-<lock>s/.
set -euo pipefail
cd "$(dirname "$0")/.."
lock=${1:-3}
delay=${2:-1}
set -a
# shellcheck disable=SC1091
source .env
set +a
db=${WEBINY_PG_DATABASE:-webiny}
now() { node -p 'Date.now()'; }

dir="results/$(date +%Y%m%d-%H%M%S)-sigterm-ws-drain-${lock}s"
mkdir -p "$dir"
rm -f "$dir/ready" "$dir/go"
docker compose start api-1 api-2 > /dev/null
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)

docker compose run --rm -T -e ADMIN_EMAIL="$ADMIN_EMAIL" -e ADMIN_PASSWORD="$ADMIN_PASSWORD" \
    -e READY="/results/${dir#results/}/ready" -e GO="/results/${dir#results/}/go" \
    -e OUT="/results/${dir#results/}/report.json" \
    client node /lt/scripts/sigterm-ws-drain.mjs > "$dir/client.txt" 2>&1 &
client_pid=$!

for _ in $(seq 1 120); do
    [ -f "$dir/ready" ] && break
    if ! kill -0 "$client_pid" 2> /dev/null; then
        cat "$dir/client.txt"
        exit 1
    fi
    sleep 0.25
done

docker compose exec -T postgres psql -U postgres -d "$db" -Atc \
    "begin; lock table webiny_cms_entries in exclusive mode; select pg_sleep($lock); commit;" > /dev/null &
lock_pid=$!
sleep 0.5
{
    echo "lock taken     $(now)"
    touch "$dir/go"
    echo "mutation sent  $(now)"
    sleep "$delay"
    echo "waiting on lock: $(docker compose exec -T postgres psql -U postgres -d "$db" -Atc \
        "select count(*) from pg_stat_activity where wait_event_type = 'Lock'")"
    echo "SIGTERM        $(now)"
    docker compose kill -s SIGTERM api-1 > /dev/null
    docker wait "$(docker compose ps -aq api-1)" > /dev/null
    echo "api-1 exited   $(now)"
} | tee "$dir/timeline.txt"

wait "$lock_pid" || true
echo "lock released  (after ${lock} s)" | tee -a "$dir/timeline.txt"
wait "$client_pid" || true
docker compose logs --no-log-prefix --since "$since" api-1 2> /dev/null | grep -v LTMON > "$dir/api-1.log" || true
docker compose start api-1 > /dev/null
cat "$dir/client.txt"
echo "--- api-1 log"
tail -20 "$dir/api-1.log"
