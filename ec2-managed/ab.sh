#!/usr/bin/env bash
# On the runner: the ec2-managed counterpart of scripts/ab.sh. Runs the same test for each build
# in AB_BUILDS in turn, ROUNDS times, each on its own database reset from its baseline, so the
# builds see the same conditions. Run names end in -<label>-<round>.
#   AB_BUILDS="alpha12:6.6.0-alpha.12-postgres:webiny_alpha12 alpha13:6.6.0-alpha.13-postgres-s3:webiny_alpha13" \
#       ROUNDS=3 ec2-managed/ab.sh mixed-ramp ramp.js -e SCENARIO=mixed -e START=40 -e STEP=40
# Every build named must have been shipped by push.sh, and every database have a <db>_baseline.
set -euo pipefail
cd /opt/lt
name=$1
shift
rounds=${ROUNDS:-3}
dc() { docker compose --project-directory /opt/lt -f ec2-managed/compose.runner.yml "$@"; }
for round in $(seq 1 "$rounds"); do
    for entry in ${AB_BUILDS:?set AB_BUILDS}; do
        IFS=: read -r label build db <<< "$entry"
        export WEBINY_BUILD=$build WEBINY_PG_DATABASE=$db
        ec2-managed/api.sh up > /dev/null
        ec2-managed/reset-db.sh > /dev/null
        # Each baseline has its own load-test key: the one with the hand-added `tasks` permission.
        LT_API_KEY=$(dc run --rm -T psql -d "$db" -Atc \
            "select token from webiny_core_api_keys where data like '%\"tasks\"%'")
        export LT_API_KEY
        ec2-managed/run.sh "$name-$label-$round" "$@" > /dev/null 2>&1 || true
        dir=$(ls -td results/*-"$name-$label-$round" | head -1)
        echo "== $dir"
        cat "$dir/steps.md" 2> /dev/null || tail -5 "$dir/summary.txt"
    done
done
