# Um banco e um usuario Postgres por servico na instancia unica (rds.tf), em vez de uma instancia por
# servico: o free plan da AWS recusou a 3a instancia RDS (InstanceQuotaExceeded). Ver a ADR-030.
# Aqui ficam so as senhas e os parametros SSM. Os bancos e os usuarios sao criados pelo Job DB/init
# (psql com o usuario master), que o _k8s-apply.yml roda no cluster antes dos manifests: o RDS e
# privado e o runner do GitHub nao alcanca o Postgres.
# Cada servico le so o proprio caminho (/<project>/rds/<servico>/...), como as chaves do SQS
# (SQS/infra/ssm.tf). O segredo tambem fica no state (bucket S3 criptografado), como a senha master.

# Sem caracteres especiais: ";" quebraria a connection string, e "'" o psql do Job
resource "random_password" "banco" {
  for_each = local.bancos

  length  = 32
  special = false
}

resource "aws_ssm_parameter" "banco_database" {
  for_each = local.bancos

  name  = "/${var.project_name}/rds/${each.key}/database"
  type  = "String"
  tier  = "Standard"
  value = each.value.banco
}

resource "aws_ssm_parameter" "banco_username" {
  for_each = local.bancos

  name  = "/${var.project_name}/rds/${each.key}/username"
  type  = "String"
  tier  = "Standard"
  value = each.value.usuario
}

# Lida so pelo Job DB/init (passo do _k8s-apply.yml da MANAGEMENT)
resource "aws_ssm_parameter" "banco_password" {
  for_each = local.bancos

  name  = "/${var.project_name}/rds/${each.key}/password"
  type  = "SecureString"
  tier  = "Standard"
  value = random_password.banco[each.key].result
}

# Lida so pelo _k8s-apply.yml do proprio servico, que a grava no Secret dos pods. O pool de 5
# conexoes por pod mantem os quatro servicos abaixo do limite de conexoes da db.t3.micro.
resource "aws_ssm_parameter" "banco_connection_string" {
  for_each = local.bancos

  name  = "/${var.project_name}/rds/${each.key}/connection-string"
  type  = "SecureString"
  tier  = "Standard"
  value = "Host=${aws_db_instance.this.address};Port=${aws_db_instance.this.port};Database=${each.value.banco};Username=${each.value.usuario};Password=${random_password.banco[each.key].result};Maximum Pool Size=5"
}
