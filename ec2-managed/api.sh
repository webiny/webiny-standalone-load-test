#!/usr/bin/env bash
# On the runner: controls the API process on both API machines over SSH.
#   ec2-managed/api.sh up        (re)create the API container with WEBINY_BUILD and
#                                WEBINY_PG_DATABASE from the environment or /opt/lt/.env, then wait
#   ec2-managed/api.sh stop      stop both (SIGTERM, up to 30 s each, in parallel)
#   ec2-managed/api.sh start     start both again, then wait
#   ec2-managed/api.sh wait      wait until each process answers on its own port and the load
#                                balancer counts both as healthy
#   ec2-managed/api.sh logs <since> <dir>   both containers' logs since <since>, as <dir>/api-1.log
#                                           and <dir>/api-2.log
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
build=${WEBINY_BUILD:?}
db=${WEBINY_PG_DATABASE:?}
hosts=("api-1 $API1_IP" "api-2 $API2_IP")

on() {
    ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "ec2-user@$1" "cd /opt/lt && $2"
}
dc() {
    echo "WEBINY_BUILD='$build' WEBINY_PG_DATABASE='$db' LT_PROC_NAME='$1' docker compose --project-directory /opt/lt -f ec2-managed/compose.api.yml $2"
}
each() {
    local pids=() entry name ip
    for entry in "${hosts[@]}"; do
        read -r name ip <<< "$entry"
        on "$ip" "$(dc "$name" "$1")" > /dev/null 2>&1 &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do
        wait "$pid"
    done
}

wait_ready() {
    local entry name ip i healthy
    for entry in "${hosts[@]}"; do
        read -r name ip <<< "$entry"
        for i in $(seq 1 90); do
            curl -sf -o /dev/null -X POST "http://$ip:3000/graphql" -H 'content-type: application/json' \
                -d '{"query":"{__typename}"}' && break
            [ "$i" = 90 ] && { echo "$name did not come back" >&2; exit 1; }
            sleep 1
        done
    done
    # The load balancer only sends traffic to a target after two passing checks, 10 s apart.
    for i in $(seq 1 30); do
        healthy=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
            --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
        [ "$healthy" = 2 ] && return 0
        sleep 5
    done
    echo "the load balancer does not count both machines as healthy" >&2
    exit 1
}

case ${1:-} in
    up)
        each "up -d --force-recreate"
        wait_ready
        echo "API up on both machines: $build, database $db"
        ;;
    stop) each "stop" ;;
    start)
        each "start"
        wait_ready
        ;;
    wait) wait_ready ;;
    logs)
        for entry in "${hosts[@]}"; do
            read -r name ip <<< "$entry"
            on "$ip" "docker logs --since '$2' lt-api" > "$3/$name.log" 2>&1 || true
        done
        ;;
    *)
        sed -n '2,11p' "$0"
        exit 2
        ;;
esac
