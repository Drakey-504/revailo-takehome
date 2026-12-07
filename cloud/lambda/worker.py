"""Lambda worker: measures one page and saves one result row.

Step Functions calls this once per page with:
    {"job_id": "abc", "page_no": 2, "execution": "run-1"}

The row is only saved if this job's page is not in the table yet. A retry or a
second run for the same job leaves the existing row untouched and still
succeeds, so the table never gets duplicates or changed values.
"""

import os

import boto3
from botocore.exceptions import ClientError

table = boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"])


def handler(event, context):
    job_id = event["job_id"]
    page_no = event["page_no"]
    area_sqft = page_no * 10  # stand-in for the real measuring service

    try:
        table.put_item(
            Item={
                "job_id": job_id,
                "page_no": page_no,
                "area_sqft": area_sqft,
                # Which run saved the row. A replay never overwrites it.
                "stored_by_execution": event["execution"],
            },
            # Only save if this (job_id, page_no) is not already in the table.
            ConditionExpression="attribute_not_exists(job_id)",
        )
        stored = True
    except ClientError as error:
        # "Already saved" is expected on a replay; anything else is a real error.
        if error.response["Error"]["Code"] != "ConditionalCheckFailedException":
            raise
        stored = False

    return {"job_id": job_id, "page_no": page_no, "area_sqft": area_sqft, "stored": stored}
