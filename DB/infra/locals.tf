locals {
  common_tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "terraform"
  }

  # Um banco e um usuario Postgres por servico, todos na instancia unica do rds.tf (ADR-030). A chave
  # e a mesma do SQS/infra (local.services) e entra no caminho dos parametros SSM
  # (/<project>/rds/<servico>/...). O banco da Management e o banco inicial da instancia (rds_db_name),
  # o mesmo que a Lambda do repo LAMBDA le.
  bancos = {
    "management" = { banco = var.rds_db_name, usuario = "management" }
    "os-service" = { banco = "oficina_os", usuario = "os_service" }
    "billing"    = { banco = "oficina_billing", usuario = "billing" }
    "execution"  = { banco = "oficina_execution", usuario = "execution" }
  }
}
