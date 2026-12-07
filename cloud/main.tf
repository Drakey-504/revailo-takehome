# A Step Functions workflow sends each page of a job to a Lambda worker,
# which saves one row per (job_id, page_no) in a DynamoDB table.

locals {
  table_name         = "${var.name_prefix}-page-results"
  function_name      = "${var.name_prefix}-page-worker"
  state_machine_name = "${var.name_prefix}-job"
}

# table

resource "aws_dynamodb_table" "results" {
  name         = local.table_name
  billing_mode = "PAY_PER_REQUEST" # on-demand: pay per request, nothing when idle

  # One row per page of a job: a second save for the same page can't add a row.
  hash_key  = "job_id"
  range_key = "page_no"

  attribute {
    name = "job_id"
    type = "S"
  }

  attribute {
    name = "page_no"
    type = "N"
  }
}

# Lambda worker

# Zips worker.py so it can be uploaded to Lambda.
data "archive_file" "worker" {
  type        = "zip"
  source_file = "${path.module}/lambda/worker.py"
  output_path = "${path.module}/build/worker.zip"
}

# Created by Terraform so that `terraform destroy` removes it too.
resource "aws_cloudwatch_log_group" "worker" {
  name              = "/aws/lambda/${local.function_name}"
  retention_in_days = 1
}

resource "aws_iam_role" "worker" {
  name = "${local.function_name}-role"

  # Lets the Lambda service use this role.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

# The worker may only save rows to this table and write to its own logs.
resource "aws_iam_role_policy" "worker" {
  name = "page-worker"
  role = aws_iam_role.worker.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "dynamodb:PutItem"
        Resource = aws_dynamodb_table.results.arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.worker.arn}:*"
      },
    ]
  })
}

resource "aws_lambda_function" "worker" {
  function_name    = local.function_name
  role             = aws_iam_role.worker.arn
  runtime          = "python3.12"
  handler          = "worker.handler"
  filename         = data.archive_file.worker.output_path
  source_code_hash = data.archive_file.worker.output_base64sha256
  timeout          = 10

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.results.name
    }
  }
}

# state machine

resource "aws_iam_role" "sfn" {
  name = "${local.state_machine_name}-role"

  # Lets the Step Functions service use this role.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "states.amazonaws.com" }
    }]
  })
}

# The state machine may only call this one Lambda.
resource "aws_iam_role_policy" "sfn" {
  name = "invoke-page-worker"
  role = aws_iam_role.sfn.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = aws_lambda_function.worker.arn
    }]
  })
}

resource "aws_sfn_state_machine" "job" {
  name     = local.state_machine_name
  type     = "STANDARD"
  role_arn = aws_iam_role.sfn.arn

  # Input: {"job_id": "...", "pages": [1, 2, 3]}
  definition = jsonencode({
    StartAt = "MeasurePages"
    States = {
      # Map: run the steps below once for each page in "pages".
      MeasurePages = {
        Type      = "Map"
        ItemsPath = "$.pages"
        # What each page's run receives, e.g. {"job_id": "abc", "page_no": 2, "execution": "run-1"}
        ItemSelector = {
          "job_id.$"    = "$.job_id"
          "page_no.$"   = "$$.Map.Item.Value"
          "execution.$" = "$$.Execution.Name"
        }
        ItemProcessor = {
          ProcessorConfig = { Mode = "INLINE" }
          StartAt         = "MeasurePage"
          States = {
            MeasurePage = {
              Type     = "Task"
              Resource = "arn:aws:states:::lambda:invoke"
              Parameters = {
                FunctionName = aws_lambda_function.worker.arn
                "Payload.$"  = "$"
              }
              OutputPath = "$.Payload" # keep only what the worker returned
              # Safe to retry: the worker never saves a page twice.
              Retry = [{
                ErrorEquals = ["States.ALL"]
                MaxAttempts = 3
              }]
              End = true
            }
          }
        }
        End = true
      }
    }
  })
}
