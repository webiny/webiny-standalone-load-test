#!/usr/bin/env bash
# Copies the runner's results/ into the local results/ (through the bucket). Run names already say
# where they ran: meta.txt has the host line.
#   ec2-managed/pull.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source ec2-managed/state.env
export AWS_REGION
ec2-managed/ssm.sh runner "aws s3 sync --quiet results s3://$BUCKET/results && ls results | tail -20"
aws s3 sync --quiet "s3://$BUCKET/results" results
