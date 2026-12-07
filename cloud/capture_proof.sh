#!/usr/bin/env bash
# Runs all the steps for CLOUD-PROOF.md and saves the output to proof-run.log.
#
# How to run:  cd cloud && bash capture_proof.sh
#
# If it stops after "apply", run `terraform destroy -auto-approve` to clean up.

set -euo pipefail
cd "$(dirname "$0")"

# Fixes for Git Bash on Windows.
export MSYS_NO_PATHCONV=1
aws() { command aws "$@" | tr -d '\r'; }

# Save all output to proof-run.log and hide the AWS account number.
exec > >(sed -u -E 's/[0-9]{12}/<ACCOUNT_ID>/g' | tee proof-run.log) 2>&1
trap 'sleep 1' EXIT

step() { printf '\n===== %s =====\n' "$*"; }
run()  { printf '\n$ %s\n' "$*"; "$@"; }

step "1. Time"
echo "UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"

step "2. terraform fmt, validate, apply"
run terraform init -input=false
run terraform fmt -check -recursive
run terraform validate
run terraform apply -auto-approve -input=false

# Get the resource names now, before they are destroyed.
REGION=$(terraform output -raw region)
TABLE=$(terraform output -raw table_name)
FUNCTION=$(terraform output -raw function_name)
SM_ARN=$(terraform output -raw state_machine_arn)
LOG_GROUP=$(terraform output -raw log_group_name)
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
echo
echo "Region: $REGION"

step "3. Two runs with the same job ID"
run bash smoke.sh

step "4. terraform destroy"
run terraform destroy -auto-approve -input=false

step "5. Check that everything is gone"
echo "UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
run terraform state list
# Each of these should say "not found".
run aws dynamodb describe-table --table-name "$TABLE" || true
run aws lambda get-function --function-name "$FUNCTION" || true
run aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" --query 'logGroups[].logGroupName'
run aws stepfunctions describe-state-machine --state-machine-arn "$SM_ARN" --query status || true

step "DONE: copy the sections of proof-run.log into CLOUD-PROOF.md"
