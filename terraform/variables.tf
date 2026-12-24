variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "name" {
  type    = string
  default = "automotive-workshop"
}

variable "state_bucket" {
  description = "S3 bucket of the remote states (reads automotive-workshop-infra-k8s stacks/cluster)."
  type        = string
}

variable "cluster_state_key" {
  type    = string
  default = "infra-k8s/cluster.tfstate"
}

variable "instance_class" {
  description = "One instance for both environments (D7)."
  type        = string
  default     = "db.t3.micro"
}

variable "engine_version" {
  description = "PostgreSQL major version — the same as Compose, CI and the Fase 2 cluster (16)."
  type        = string
  default     = "16"
}

variable "allocated_storage" {
  type    = number
  default = 20
}

variable "backup_retention_days" {
  type    = number
  default = 1
}

variable "deletion_protection" {
  description = "Off by default: the Learner Lab is torn down between sessions. Turn on for the final demonstration if desired."
  type        = bool
  default     = false
}

variable "environments" {
  description = "One database and two users (API read-write, authentication function read-only) per environment (D7)."
  type        = map(object({ database = string, app_user = string, lambda_user = string }))
  default = {
    homologacao = {
      database    = "automotive_workshop_hml"
      app_user    = "workshop_hml"
      lambda_user = "lambda_auth_hml"
    }
    producao = {
      database    = "automotive_workshop_prd"
      app_user    = "workshop_prd"
      lambda_user = "lambda_auth_prd"
    }
  }
}

variable "secret_recovery_window_days" {
  type    = number
  default = 0
}
