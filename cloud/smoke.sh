#!/usr/bin/env bash
# Runs the workflow twice with the same job ID. After each run it reads the
# table by job ID and checks it holds exactly 3 rows (areas 10, 20, 30), all
# saved by the first run.
#
# How to run (after terraform apply):  cd cloud && bash smoke.sh

set -euo pipefail
cd "$(dirname "$0")"

# Fixes for Git Bash on Windows.
export MSYS_NO_PATHCONV=1
aws() { command aws "$@" | tr -d '\r'; }

SM_ARN=$(terraform output -raw state_machine_arn)
TABLE=$(terraform output -raw table_name)
REGION=$(terraform output -raw region)
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"

JOB_ID="smoke-$(date -u +%Y%m%d-%H%M%S)"
INPUT="{\"job_id\":\"$JOB_ID\",\"pages\":[1,2,3]}"
FIRST="$JOB_ID-run1"
SECOND="$JOB_ID-run2"

# Start a run with the given name, wait for it to finish, and show the result.
start_run() {
  local name=$1 arn status
  echo
  echo "\$ aws stepfunctions start-execution --state-machine-arn $SM_ARN --name $name --input '$INPUT'"
  arn=$(aws stepfunctions start-execution --state-machine-arn "$SM_ARN" \
    --name "$name" --input "$INPUT" --query executionArn --output text)

  status=RUNNING
  while [ "$status" = RUNNING ]; do
    sleep 2
    status=$(aws stepfunctions describe-execution --execution-arn "$arn" --query status --output text)
  done

  echo
  echo "\$ aws stepfunctions describe-execution --execution-arn $arn --query '{status: status, output: output}'"
  aws stepfunctions describe-execution --execution-arn "$arn" --query '{status: status, output: output}'

  if [ "$status" != SUCCEEDED ]; then
    echo "FAIL: run $name ended as $status"
    exit 1
  fi
}

# Read this job's rows from the table and check there are exactly the 3 expected.
check_rows() {
  local rows expected
  echo
  echo "\$ aws dynamodb query --table-name $TABLE --consistent-read --key-condition-expression 'job_id = :j' --expression-attribute-values '{\":j\":{\"S\":\"$JOB_ID\"}}' --query 'Items[].[page_no.N, area_sqft.N, stored_by_execution.S]' --output text"
  rows=$(aws dynamodb query --table-name "$TABLE" --consistent-read \
    --key-condition-expression "job_id = :j" \
    --expression-attribute-values "{\":j\":{\"S\":\"$JOB_ID\"}}" \
    --query 'Items[].[page_no.N, area_sqft.N, stored_by_execution.S]' \
    --output text)
  echo "$rows"

  expected=$(printf '1\t10\t%s\n2\t20\t%s\n3\t30\t%s' "$FIRST" "$FIRST" "$FIRST")
  if [ "$rows" != "$expected" ]; then
    echo "FAIL: expected exactly 3 rows (10, 20, 30), all saved by $FIRST"
    exit 1
  fi
  echo "OK: exactly 3 rows (10, 20, 30), all saved by $FIRST"
}

echo "Job ID: $JOB_ID"

start_run "$FIRST"
check_rows

start_run "$SECOND"
check_rows

echo
echo "SMOKE TEST PASSED"
