# No output holds a credential.

output "endpoint" {
  value = aws_db_instance.this.address
}

output "port" {
  value = aws_db_instance.this.port
}

output "database_security_group_id" {
  value = aws_security_group.database.id
}

output "lambda_security_group_id" {
  description = "Security group of the authentication function (automotive-workshop-lambda-auth)."
  value       = aws_security_group.lambda.id
}

output "environments" {
  description = "Database and user names per environment (bootstrap-databases.sh)."
  value       = var.environments
}

output "master_secret_arn" {
  value = aws_secretsmanager_secret.master.arn
}

output "database_secret_arns" {
  value = { for name, secret in aws_secretsmanager_secret.database : name => secret.arn }
}

output "database_lambda_secret_arns" {
  value = { for name, secret in aws_secretsmanager_secret.database_lambda : name => secret.arn }
}
