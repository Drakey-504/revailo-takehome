# Part 2: Cloud proof

Everything below comes from one command, run in Git Bash on Windows:

```
cd cloud && bash capture_proof.sh
```

The full output is saved locally as `cloud/proof-run.log` (not committed).
Account IDs are shown as `<ACCOUNT_ID>`. Long commands are split over several
lines with `\` so they are easier to read and can be pasted as they are. Long
Terraform output is shortened with `...`; all other output is exactly as printed.

## 1. Region and time

| | |
|---|---|
| Region | `us-east-2` |
| Run started (UTC) | `2026-12-07T18:08:31Z` |
| Clean-up checked (UTC) | `2026-12-07T18:10:36Z` |
| Tools | Terraform 1.17.2, AWS provider 5.100.0, AWS CLI 2.43.3 |

## 2. Deploy and first run

**Format and validate:**

```
$ terraform fmt -check -recursive

$ terraform validate
Success! The configuration is valid.
```

`terraform fmt -check` prints nothing when every file is already correctly
formatted, so the empty output means it passed.

**Apply:**

```
$ terraform apply -auto-approve -input=false
...
Plan: 8 to add, 0 to change, 0 to destroy.
...
Apply complete! Resources: 8 added, 0 changed, 0 destroyed.

Outputs:

function_name = "takeoff-demo-page-worker"
log_group_name = "/aws/lambda/takeoff-demo-page-worker"
region = "us-east-2"
state_machine_arn = "arn:aws:states:us-east-2:<ACCOUNT_ID>:stateMachine:takeoff-demo-job"
table_name = "takeoff-demo-page-results"
```

The 8 resources are:
- the DynamoDB table
- the Lambda function and its log group
- the Step Functions state machine
- an IAM role and policy for the Lambda
- an IAM role and policy for the state machine

**First run** (job ID `smoke-20261207-180905`, run name `...-run1`):

```
$ aws stepfunctions start-execution \
    --state-machine-arn arn:aws:states:us-east-2:<ACCOUNT_ID>:stateMachine:takeoff-demo-job \
    --name smoke-20261207-180905-run1 \
    --input '{"job_id":"smoke-20261207-180905","pages":[1,2,3]}'

$ aws stepfunctions describe-execution \
    --execution-arn arn:aws:states:us-east-2:<ACCOUNT_ID>:execution:takeoff-demo-job:smoke-20261207-180905-run1 \
    --query '{status: status, output: output}'
{
    "status": "SUCCEEDED",
    "output": "[{\"job_id\":\"smoke-20261207-180905\",\"page_no\":1,\"area_sqft\":10,\"stored\":true},{\"job_id\":\"smoke-20261207-180905\",\"page_no\":2,\"area_sqft\":20,\"stored\":true},{\"job_id\":\"smoke-20261207-180905\",\"page_no\":3,\"area_sqft\":30,\"stored\":true}]"
}
```

`start-execution` prints nothing here because the script captures the run's
ID and passes it to `describe-execution`. The run **succeeded**, and all 3
pages were saved (`"stored": true`).

## 3. Table contents after each run

The table is read **by job ID** using a query, not a scan. The same command is
used both times:

```
$ aws dynamodb query \
    --table-name takeoff-demo-page-results \
    --consistent-read \
    --key-condition-expression 'job_id = :j' \
    --expression-attribute-values '{":j":{"S":"smoke-20261207-180905"}}' \
    --query 'Items[].[page_no.N, area_sqft.N, stored_by_execution.S]' \
    --output text
```

The columns are page number, area (sq ft), and the run that saved the row.

**After the first run:**

```
1       10      smoke-20261207-180905-run1
2       20      smoke-20261207-180905-run1
3       30      smoke-20261207-180905-run1
```

**The replay:** a new run name (`...-run2`) with the **same** job ID:

```
$ aws stepfunctions start-execution \
    --state-machine-arn arn:aws:states:us-east-2:<ACCOUNT_ID>:stateMachine:takeoff-demo-job \
    --name smoke-20261207-180905-run2 \
    --input '{"job_id":"smoke-20261207-180905","pages":[1,2,3]}'

$ aws stepfunctions describe-execution \
    --execution-arn arn:aws:states:us-east-2:<ACCOUNT_ID>:execution:takeoff-demo-job:smoke-20261207-180905-run2 \
    --query '{status: status, output: output}'
{
    "status": "SUCCEEDED",
    "output": "[{\"job_id\":\"smoke-20261207-180905\",\"page_no\":1,\"area_sqft\":10,\"stored\":false},{\"job_id\":\"smoke-20261207-180905\",\"page_no\":2,\"area_sqft\":20,\"stored\":false},{\"job_id\":\"smoke-20261207-180905\",\"page_no\":3,\"area_sqft\":30,\"stored\":false}]"
}
```

**After the replay:**

```
1       10      smoke-20261207-180905-run1
2       20      smoke-20261207-180905-run1
3       30      smoke-20261207-180905-run1
```

**Result:**
- The replay **succeeded** but saved nothing (`"stored": false` for every page).
- The table still has **exactly the same 3 rows**, with areas 10, 20 and 30.
- Every row still says `run1`, so the replay did not change any values.

**How it works:** the table's key is `(job_id, page_no)`. The worker only saves
a row if that key is not already in the table. On a replay, DynamoDB refuses
the save, and the worker treats that as success.

## 4. Teardown

**Destroy:**

```
$ terraform destroy -auto-approve -input=false
...
Plan: 0 to add, 0 to change, 8 to destroy.
...
Destroy complete! Resources: 8 destroyed.
```

**Check that everything is gone:**

```
$ terraform state list

$ aws dynamodb describe-table --table-name takeoff-demo-page-results
aws: [ERROR]: An error occurred (ResourceNotFoundException) when calling the DescribeTable operation: Requested resource not found: Table: takeoff-demo-page-results not found

$ aws lambda get-function --function-name takeoff-demo-page-worker
aws: [ERROR]: An error occurred (ResourceNotFoundException) when calling the GetFunction operation: Function not found: arn:aws:lambda:us-east-2:<ACCOUNT_ID>:function:takeoff-demo-page-worker

$ aws logs describe-log-groups \
    --log-group-name-prefix /aws/lambda/takeoff-demo-page-worker \
    --query 'logGroups[].logGroupName'
[]

$ aws stepfunctions describe-state-machine \
    --state-machine-arn arn:aws:states:us-east-2:<ACCOUNT_ID>:stateMachine:takeoff-demo-job \
    --query status
aws: [ERROR]: An error occurred (StateMachineDoesNotExist) when calling the DescribeStateMachine operation: State Machine Does Not Exist: 'arn:aws:states:us-east-2:<ACCOUNT_ID>:stateMachine:takeoff-demo-job'
```

`terraform state list` prints nothing because Terraform no longer manages any
resources. The AWS checks confirm the table, Lambda, log group and state
machine are all gone. The two IAM roles and their policies are covered by
`8 destroyed` and the empty `terraform state list`.

## 5. Not verified, and what I would test next

**What this run doesn't prove:**
- **Two saves at the same moment.** My replay only started after the first
  run had finished, so I haven't seen what happens when two saves of the same
  page race each other. I'd expect DynamoDB to accept one and refuse the
  other, but this run doesn't show it.
- **The retry.** As far as the output shows, nothing failed during the run,
  so I haven't seen the retry I set up in the state machine actually run.
- **That the permissions are as tight as I intended.** The run shows the
  worker has enough access to do its job, but not that it's blocked from
  everything else.
- **Larger jobs.** I only tested 3 pages, so I don't know how it behaves with
  hundreds.

**What I'd test next:** a Lambda that saves its row but then times out before
it can reply. Step Functions would treat that as a failure and retry the
page, but the retry's save should be refused because the row is already
there, so the run should still succeed with just one row for that page. This
is the cloud version of bug 1 from Part 1, where a retry came after a save
that had already worked. To test it, I'd add a sleep longer than the
Lambda's timeout right after the save, then check that the table still has
exactly one row.
