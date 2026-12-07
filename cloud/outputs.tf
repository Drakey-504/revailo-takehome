output "state_machine_arn" {
  value = aws_sfn_state_machine.job.arn
}

output "table_name" {
  value = aws_dynamodb_table.results.name
}

# Used by the scripts.
output "region" {
  value = var.region
}

output "function_name" {
  value = aws_lambda_function.worker.function_name
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.worker.name
}
