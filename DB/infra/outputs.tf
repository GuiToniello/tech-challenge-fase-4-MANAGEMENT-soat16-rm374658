output "rds_identifier" {
  value = aws_db_instance.this.identifier
}

output "rds_endpoint" {
  value = aws_db_instance.this.address
}

output "rds_port" {
  value = aws_db_instance.this.port
}

output "rds_database" {
  value = var.rds_db_name
}

output "rds_security_group_id" {
  value = aws_security_group.rds.id
}

# Sem segredos: as senhas e as connection strings ficam so no SSM (e no state)
output "bancos_dos_servicos" {
  value = {
    for k, b in local.bancos : k => {
      banco             = b.banco
      usuario           = b.usuario
      connection_string = aws_ssm_parameter.banco_connection_string[k].name
    }
  }
}

output "dynamodb_historico_estoque_nome" {
  value = aws_dynamodb_table.historico_estoque.name
}

output "dynamodb_historico_estoque_arn" {
  value = aws_dynamodb_table.historico_estoque.arn
}
