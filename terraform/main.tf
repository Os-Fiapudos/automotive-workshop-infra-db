# One RDS PostgreSQL instance with one database per environment (D7), reachable only from
# the EKS nodes and the authentication function. The databases, users and grants are
# created by scripts/bootstrap-databases.sh (Terraform has no PostgreSQL connection: the
# instance is private); the schema by the API's migration Job (D12: no data migration).

data "terraform_remote_state" "cluster" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = var.cluster_state_key
    region = var.aws_region
  }
}

locals {
  cluster = data.terraform_remote_state.cluster.outputs
}

# ---- Network ----

resource "aws_db_subnet_group" "this" {
  name       = var.name
  subnet_ids = local.cluster.private_subnet_ids
}

resource "aws_security_group" "database" {
  name        = "${var.name}-database"
  description = "PostgreSQL: only the EKS nodes and the authentication function"
  vpc_id      = local.cluster.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "from_nodes" {
  security_group_id            = aws_security_group.database.id
  description                  = "API pods and migration/bootstrap Jobs"
  referenced_security_group_id = local.cluster.cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_ingress_rule" "from_lambda" {
  security_group_id            = aws_security_group.database.id
  description                  = "Authentication function"
  referenced_security_group_id = aws_security_group.lambda.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# The authentication function's security group lives here because the database rule
# references it; lambda-auth reads it from this stack's output.
resource "aws_security_group" "lambda" {
  name        = "${var.name}-lambda-auth"
  description = "Authentication function: PostgreSQL and HTTPS (Secrets Manager) only"
  vpc_id      = local.cluster.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "lambda_to_database" {
  security_group_id            = aws_security_group.lambda.id
  referenced_security_group_id = aws_security_group.database.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_egress_rule" "lambda_https" {
  security_group_id = aws_security_group.lambda.id
  description       = "Secrets Manager through the NAT gateway"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# ---- Instance ----

resource "aws_db_parameter_group" "this" {
  name   = "${var.name}-pg${var.engine_version}"
  family = "postgres${var.engine_version}"

  # TLS is mandatory: every DATABASE_URL below uses sslmode=require.
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

resource "random_password" "master" {
  length = 32
  # RDS rejects / @ " and space in the master password.
  override_special = "!#$%^&*()-_=+[]{}<>:?"
}

resource "aws_db_instance" "this" {
  identifier     = var.name
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  allocated_storage = var.allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "postgres"
  username = "workshop_master"
  password = random_password.master.result

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.database.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period    = var.backup_retention_days
  auto_minor_version_upgrade = true
  deletion_protection        = var.deletion_protection
  skip_final_snapshot        = true
  apply_immediately          = true
}

# ---- Users and secrets ----

resource "random_password" "app" {
  for_each = var.environments
  length   = 32
  special  = false
}

resource "random_password" "lambda" {
  for_each = var.environments
  length   = 32
  special  = false
}

locals {
  endpoint = "${aws_db_instance.this.address}:${aws_db_instance.this.port}"
}

resource "aws_secretsmanager_secret" "master" {
  name                    = "${var.name}/rds/master"
  description             = "RDS master user - used only by scripts/bootstrap-databases.sh"
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "master" {
  secret_id = aws_secretsmanager_secret.master.id
  secret_string = jsonencode({
    host     = aws_db_instance.this.address
    port     = aws_db_instance.this.port
    username = aws_db_instance.this.username
    password = random_password.master.result
  })
}

# Read by the API's deploy (scripts/deploy.sh, SECRETS_SOURCE=aws, key DATABASE_URL).
resource "aws_secretsmanager_secret" "database" {
  for_each = var.environments

  name                    = "${var.name}/${each.key}/database"
  description             = "API database (${each.key})"
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "database" {
  for_each = var.environments

  secret_id = aws_secretsmanager_secret.database[each.key].id
  secret_string = jsonencode({
    DATABASE_URL = "postgres://${each.value.app_user}:${random_password.app[each.key].result}@${local.endpoint}/${each.value.database}?sslmode=require"
    username     = each.value.app_user
    password     = random_password.app[each.key].result
    database     = each.value.database
  })
}

# Read by the authentication function (DATABASE_URL_SECRET_ARN, key DATABASE_URL).
resource "aws_secretsmanager_secret" "database_lambda" {
  for_each = var.environments

  name                    = "${var.name}/${each.key}/database-lambda"
  description             = "Read-only database user of the authentication function (${each.key})"
  recovery_window_in_days = var.secret_recovery_window_days
}

resource "aws_secretsmanager_secret_version" "database_lambda" {
  for_each = var.environments

  secret_id = aws_secretsmanager_secret.database_lambda[each.key].id
  secret_string = jsonencode({
    DATABASE_URL = "postgres://${each.value.lambda_user}:${random_password.lambda[each.key].result}@${local.endpoint}/${each.value.database}?sslmode=require"
    username     = each.value.lambda_user
    password     = random_password.lambda[each.key].result
    database     = each.value.database
  })
}
