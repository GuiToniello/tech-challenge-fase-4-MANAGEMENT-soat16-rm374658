# DB: Amazon RDS PostgreSQL e Amazon DynamoDB

Infraestrutura do banco de dados do projeto **Tech Challenge Oficina** (SOAT16, fase 4). Aqui ficam a instância Amazon RDS PostgreSQL, única para os quatro serviços, com um banco e um usuário para cada um ([ADR-030](../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md)), e a tabela do Amazon DynamoDB com o histórico de movimentações de estoque da Management ([ADR-027](../docs/adr/ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md)). A instância, as senhas dos usuários (no SSM) e a tabela são criadas com Terraform em [infra/](infra), e os bancos e os usuários, pelo Job de [init/](init). Tudo é aplicado pelas pipelines do monorepo ([.github/workflows](../.github/workflows/README.md)). A política IAM da tabela não fica aqui: ela vai para o usuário IAM da Management, no [SQS/](../SQS/README.md) (seção 1).

A pasta tem o próprio Terraform state e não lê o state de outra pasta. Para rodar, porém, depende do cluster EKS e da rede criados em [kubernetes/infra/foundation](../kubernetes/infra/README.md) (seção 3). As tabelas de cada banco são criadas pela API do serviço dono, quando ela sobe: as do banco `oficina`, pela Management API ([server/](../server)).

A instância hospeda os bancos dos quatro serviços. Até a ADR-030, o OS Service, o Billing e o Execução e Produção tinham o próprio RDS, criado no repositório de cada um, mas o free plan da AWS recusou a terceira instância (`InstanceQuotaExceeded`). Agora cada um tem, nesta instância, um banco e um usuário próprios (seção 1): `oficina_os`, do [repo OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658), `oficina_billing`, do [repo BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658), e `oficina_execution`, do [repo EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658). Cada um continua com a própria tabela DynamoDB, criada no repositório dele. Um serviço não acessa o banco do outro: cada usuário é dono só do próprio banco, e o PostgreSQL recusa a conexão nos outros ([ADR-019](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-019-OS-Service-Microsservico-com-Banco-Proprio.md), [ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md), [ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md) e [ADR-030](../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md)).

> Na fase 3, esta pasta era um repositório separado (`tech-challenge-fase-3-DB-soat16-rm374658`).

## 1. O que é provisionado

Tudo fica na AWS, região `us-east-1`:

| Recurso | Nome | Detalhes |
|---|---|---|
| `aws_db_instance` | `techchallenge-oficina-postgres` | PostgreSQL 17, `db.t3.micro`, 20 GiB `gp3` criptografado, single-AZ, sem acesso público, porta `5432`, database inicial `oficina`, usuário master `sa`. É a única instância do projeto: hospeda os bancos dos quatro serviços |
| `aws_db_subnet_group` | `techchallenge-oficina-rds-subnets` | Usa as duas subnets privadas criadas pela foundation (duas AZs) |
| `aws_security_group` | `techchallenge-oficina-rds-sg` | Esta pasta cria só a entrada na porta `5432` a partir do SG dos nodes do EKS. O repo LAMBDA adiciona a própria regra (seção 3) |
| `random_password` | `banco` (um por serviço) | Senha do usuário de cada serviço ([bancos-dos-servicos.tf](infra/bancos-dos-servicos.tf)): 32 caracteres, só letras e números |
| `aws_ssm_parameter` | `/techchallenge-oficina/rds/<serviço>/database`, `/username`, `/password` e `/connection-string` | Quatro por serviço (`management`, `os-service`, `billing` e `execution`), no tier Standard: `database` e `username` em `String`, `password` e `connection-string` em `SecureString` |
| `aws_dynamodb_table` | `techchallenge-oficina-management-estoque-historico` | Histórico de movimentações de estoque ([dynamodb.tf](infra/dynamodb.tf)): sob demanda (`PAY_PER_REQUEST`), chave de partição `InsumoId` (S) e de ordenação `OcorridoEm` (S), TTL em `ExpiraEm` (180 dias), sem proteção contra exclusão, sem PITR e sem streams. Fica fora da VPC: os pods chegam a ela pela saída das subnets públicas, como chegam ao SQS |

É um ambiente acadêmico e descartável: `deletion_protection = false`, `skip_final_snapshot = true` e `backup_retention_period = 0`, e a tabela DynamoDB também não tem proteção contra exclusão. Por isso, **um destroy apaga todos os dados**: os bancos dos quatro serviços e o histórico de movimentações.

A tabela é complementar: o saldo de cada insumo continua no PostgreSQL (`insumos.quantidade_disponivel`), que é a fonte da verdade, e a API grava no DynamoDB em *best-effort* (ADR-027). A política inline `dynamodb-historico-estoque` (só `dynamodb:PutItem` e `dynamodb:Query` nesta tabela) fica no [SQS/infra/iam.tf](../SQS/infra/iam.tf), no mesmo state do usuário IAM da Management (`techchallenge-oficina-management-sqs`), porque o `DB/infra` e o `SQS/infra` rodam em paralelo nas pipelines. O nome da tabela é repetido lá, no ARN da política: mudar o nome exige mudar os dois.

```mermaid
flowchart TD
  subgraph AWS[AWS - us-east-1]
    subgraph VPC[VPC - criada por kubernetes/infra/foundation]
      subgraph PublicSubnets[Sub-redes publicas]
        Nodes[Nodes do EKS\nSG techchallenge-oficina-nodes-sg\npods das quatro APIs e Job oficina-db-init]
      end

      subgraph PrivateSubnets[Sub-redes privadas - duas AZs]
        subgraph RDS[Amazon RDS PostgreSQL 17 - techchallenge-oficina-postgres - sem acesso publico]
          BM[(oficina\ndono management)]
          BO[(oficina_os\ndono os_service)]
          BB[(oficina_billing\ndono billing)]
          BX[(oficina_execution\ndono execution)]
        end
      end
    end

    SSM[(SSM Parameter Store\n/techchallenge-oficina/rds/servico/...\nsenha e connection string de cada usuario)]
    DDB[(Amazon DynamoDB\ntechchallenge-oficina-management-estoque-historico\nhistorico de movimentacoes de estoque)]
    S3[(S3 terraform-state-soat16\ntechchallenge-oficina/fase-4/database.tfstate)]
  end

  Nodes -->|PostgreSQL 5432\nSG techchallenge-oficina-rds-sg\ncada API com o proprio usuario| RDS
  Nodes -->|HTTPS, pela saida das subnets publicas\nPutItem e Query| DDB
  SSM -.->|lido pelos K8s Apply\ne gravado nos Secrets| Nodes
```

### Bancos e usuários dos serviços

| Serviço | Banco | Usuário, dono do banco | Parâmetros no SSM | Quem lê a connection string |
|---|---|---|---|---|
| Management | `oficina`, o banco inicial da instância | `management` | `/techchallenge-oficina/rds/management/*` | K8s Apply deste monorepo |
| OS Service | `oficina_os` | `os_service` | `/techchallenge-oficina/rds/os-service/*` | K8s Apply do repo OS-SERVICE |
| Billing | `oficina_billing` | `billing` | `/techchallenge-oficina/rds/billing/*` | K8s Apply do repo BILLING |
| Execução e Produção | `oficina_execution` | `execution` | `/techchallenge-oficina/rds/execution/*` | K8s Apply do repo EXECUTION |

Os nomes ficam num lugar só, o `local.bancos` ([infra/locals.tf](infra/locals.tf)). A connection string de cada serviço é `Host=<endpoint>;Port=5432;Database=<banco>;Username=<usuário>;Password=<senha>;Maximum Pool Size=5`.

O isolamento é imposto pelo PostgreSQL, e não só por convenção:
- cada usuário só tem `LOGIN`, sem `SUPERUSER`, `CREATEDB` nem `CREATEROLE`, e abre no máximo 20 conexões (`CONNECTION LIMIT 20`);
- cada banco é do usuário do serviço, inclusive o schema `public`, onde as migrations criam as tabelas;
- o acesso padrão de `PUBLIC` aos bancos é revogado, e qualquer outro usuário recebe `permission denied for database`.

A credencial também é separada: cada pipeline lê no SSM só o próprio caminho, e cada pod recebe só a própria connection string.

Nenhum pod usa o usuário master (`sa`). Ele fica só com o Job (abaixo) e com a Lambda buscar-cliente, do repo LAMBDA, que lê a tabela `clientes` do banco `oficina`. Para criar um banco com outro dono, o RDS exige que o master seja membro desse usuário, e é por isso que a Lambda continua lendo `clientes`, que é do usuário `management`. Os motivos, os riscos da instância compartilhada e o diagrama de quem acessa o quê estão na [ADR-030](../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md).

Com o pool de 5 conexões por pod, as quatro APIs, com até 3 pods cada (2 do HPA e 1 a mais durante o rollout), usam no máximo 60 das cerca de 80 conexões da `db.t3.micro`.

### Job `oficina-db-init` ([init/](init))

O RDS fica em subnets privadas, e o runner do GitHub não alcança o PostgreSQL. Por isso, os bancos e os usuários são criados por um Job no cluster. O [_k8s-apply.yml](../.github/workflows/_k8s-apply.yml) roda esse Job em todo K8s Apply deste monorepo (Bootstrap, Deploy e o workflow manual), antes dos manifests da API:
1. **Descobrir endpoint e usuário master do RDS**, com `aws rds describe-db-instances`.
2. **Criar os bancos e os usuários dos serviços (Job no cluster)**:
   - lê no SSM o banco, o usuário e a senha dos quatro serviços e mascara as senhas no log;
   - gera o `DB/init/.env`, com a conexão do master e o secret `RDS_PASSWORD`, e o `DB/init/servicos.txt`, com uma linha `banco usuario senha` por serviço;
   - aplica o [kustomization.yaml](init/kustomization.yaml) e espera o Job terminar, por até 180 s. Se ele falhar, o passo mostra o log e falha.
3. **Apagar o Job e o Secret dos bancos**: roda mesmo depois de um erro e apaga o Job, o Secret e o ConfigMap.

O [job.yml](init/job.yml) usa a imagem oficial `postgres:17-alpine`, pelo ECR Public, e só o `psql`. Ele roda o [criar-banco.sql](init/criar-banco.sql) para cada linha do `servicos.txt`. O script é idempotente: cria o que falta e reaplica a senha, o dono e as permissões do que já existe. Por isso, rodar de novo não tem efeito colateral, e uma senha nova gerada pelo Terraform vale a partir do próximo K8s Apply. Num ambiente de antes da ADR-030, o script também passa para o `management` as tabelas do `oficina`, que eram do master, porque as migrations rodavam com ele.

O Job não imprime senhas, e o label `admission.datadoghq.com/enabled: "false"` impede o Datadog de injetar o tracer .NET no pod. O `.env` e o `servicos.txt` ficam fora do Git: a validação offline (`validate-k8s`) usa os templates `.env.example` e `servicos.txt.example`.

### Como conferir o isolamento

Com o ambiente de pé, tente entrar no banco de um serviço com o usuário de outro. Use um pod temporário no cluster, porque o RDS não tem acesso público. O endpoint é o output `rds_endpoint`, e a senha de cada usuário fica no SSM, em `/techchallenge-oficina/rds/<serviço>/password`. O `-W` faz o `psql` pedir a senha sem mostrá-la:

```sh
kubectl run psql-teste -n oficina --rm -it --restart=Never \
  --labels=admission.datadoghq.com/enabled=false \
  --image=public.ecr.aws/docker/library/postgres:17-alpine -- \
  psql -h <endpoint-do-rds> -U os_service -d oficina_billing -W
# FATAL:  permission denied for database "oficina_billing"
# DETAIL:  User does not have CONNECT privilege.
```

Com `-d oficina_os`, o mesmo usuário conecta. A ADR-030 registra o teste local das 12 combinações de usuário com o banco de outro serviço.

## 2. Escolha do banco

A aplicação precisa de persistência relacional: clientes, veículos, serviços, insumos e a referência de cada ordem de serviço, ligados por chaves estrangeiras e com índices únicos (por exemplo, a identificação CPF/CNPJ do cliente). O banco escolhido é o PostgreSQL, acessado com Entity Framework Core e Npgsql. O **RDS** assume a operação do banco (provisionamento, patches, armazenamento criptografado) e o mantém isolado em subnets privadas.

Na fase 4, a migration `ExtrairOrdemServico` tirou deste banco as tabelas de OS, histórico de status e indicadores, que agora ficam no banco do OS Service, e criou `ordens_servico_referencias`, `orcamentos` e `orcamentos_servicos`. Depois, a migration `ExtrairOrcamento` tirou `orcamentos` e `orcamentos_servicos`, porque o orçamento foi para o banco do Billing, e criou a coluna `estoque_debitado` em `ordens_servico_referencias`. As duas apagam as tabelas antigas sem levar os dados. As tabelas e os relacionamentos atuais estão na ADR-017.

A decisão está documentada em [docs/](../docs):
- [ADR-017: PostgreSQL no Amazon RDS e Modelo de Dados](../docs/adr/ADR-017-PostgreSQL-no-Amazon-RDS-e-Modelo-de-Dados.md): justificativa formal, diagrama ER e explicação de cada relacionamento.
- [RFC-002: Escolha do banco de dados](../docs/rfc/RFC-002-Escolha-do-Banco-de-Dados.md): as opções comparadas (Aurora, MySQL, SQL Server, DynamoDB, MongoDB e PostgreSQL dentro do EKS).
- [ADR-027: Histórico de Movimentações de Estoque no Amazon DynamoDB](../docs/adr/ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md): a tabela DynamoDB, complementar ao saldo do PostgreSQL, e por que a política dela fica no `SQS/infra`.
- [ADR-030: Instância RDS Única com Banco por Serviço](../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md): o limite do free plan, por que os quatro serviços dividem esta instância, com um banco e um usuário cada, e por que o isolamento continua.

A visão geral do sistema inteiro está no [docs/arquitetura.md](../docs/arquitetura.md).

Os detalhes do acesso a dados e das migrations estão na [ADR-007](../docs/adr/ADR-007-EFCore-com-PostgreSQL.md) (*EF Core com PostgreSQL*) e na [ADR-009](../docs/adr/ADR-009-Migracoes-Automaticas-no-Startup.md) (*Migrações automáticas no startup*). Esta pasta cria a instância, com o database vazio `oficina`, as senhas e os parâmetros SSM dos usuários e a tabela DynamoDB. O Job de [init/](init) cria os outros bancos, vazios, e os usuários. Cada API cria as tabelas do próprio banco quando sobe, com o próprio usuário. Na AWS, a Management API nunca cria nem descreve a tabela DynamoDB, só grava e consulta.

## 3. Dependências

### Ordem

| Operação | Ordem |
|---|---|
| Subir | **Bootstrap** deste monorepo: testes → foundation (rede, EKS e API Gateway) → addons → **DB** (RDS, senhas e parâmetros SSM dos bancos e tabela DynamoDB) → imagem no ECR → K8s Apply (Job dos bancos, manifests e Secret da API com a connection string do SSM); o SQS (com a política da tabela) em paralelo. Depois, os **Bootstraps** dos repos OS-SERVICE e EXECUTION, nesta ordem, e o do BILLING (a qualquer momento), e o **Deploy** do repo LAMBDA |
| Destruir | **Destroy** dos repos LAMBDA, OS-SERVICE, BILLING e EXECUTION → **Destroy** deste monorepo: **DB** → addons → foundation (o SQS em paralelo com o DB) |

- O DB roda depois do cluster porque usa a VPC, as subnets privadas e o SG dos nodes criados pela foundation. No Destroy, ele sai antes: a regra do RDS referencia o SG dos nodes, e as subnets privadas têm as ENIs do RDS. Se o destroy do DB falhar, o da foundation não roda.
- O LAMBDA é o único consumidor do banco `oficina` fora do monorepo. Antes de destruir, o Destroy deste monorepo confere se o SG da Lambda (`techchallenge-oficina-lambda-sg`) já foi removido e falha se ele ainda existir.
- O OS Service, o Billing e o Execução e Produção usam os bancos desta instância, e a política IAM da tabela DynamoDB de cada um fica no usuário IAM que o [SQS/](../SQS/README.md) cria. Por isso, o Destroy deste monorepo também confere, pela tabela DynamoDB de cada um, se os repos deles já foram destruídos, e falha se alguma tabela ainda existir: o `os-service-check` olha a `techchallenge-oficina-os-saga-historico`, o `billing-check`, a `techchallenge-oficina-billing-pagamentos-historico`, e o `execution-check`, a `techchallenge-oficina-execution-producao-historico`. O Destroy de um serviço não apaga o banco dele, que fica nesta instância até o Destroy deste monorepo.
- **SG do RDS recriado**, com outro ID. Acontece em Destroy + Bootstrap, ou quando muda o `name`, a `description` ou a VPC do SG. Rode de novo o Deploy do repo **LAMBDA**: a regra de acesso dele sumiu junto com o SG antigo.
- **Instância do RDS recriada**. Acontece em Destroy + Bootstrap, ou numa mudança que force replace da instância. Os quatro bancos voltam vazios. O Bootstrap e o Deploy de uma mudança em `DB/infra/**` já terminam com o K8s Apply com restart: o Job recria os bancos e os usuários, o Secret recebe a connection string e a API aplica as migrations ao subir. Fora desses casos, rode o workflow **K8s Apply** (`restart-pods = true`). Num replace fora do Destroy + Bootstrap, rode depois também o K8s Apply dos repos OS-SERVICE, BILLING e EXECUTION, para as APIs deles aplicarem as migrations de novo.
- **Senha de um banco recriada** (um `random_password` substituído): o próximo K8s Apply deste monorepo aplica a senha nova no PostgreSQL, pelo Job, e atualiza o Secret da Management API. Se a senha for de outro serviço, rode depois o **K8s Apply** do repo dele, para ele receber a connection string nova: até lá, a API desse serviço não consegue abrir conexões novas.

### Contrato consumido (criado por `kubernetes/infra/foundation`)

O DB encontra o cluster e a rede via data sources ([infra/data.tf](infra/data.tf)), sem ler o state da foundation:

| O que | Como é encontrado |
|---|---|
| Cluster EKS | Nome `techchallenge-oficina-eks` (variável `cluster_name`) |
| VPC | A do cluster (`vpc_config.vpc_id` do `data "aws_eks_cluster"`). Não usa a tag `Project`, que pode casar com VPCs órfãs de applies anteriores |
| Subnets privadas | Tag `Name = techchallenge-oficina-private-*`, na VPC do cluster, pelo menos 2, em AZs diferentes |
| SG dos nodes | Nome `techchallenge-oficina-nodes-sg`, na mesma VPC, **anexado aos worker nodes** (launch template do node group) |

Se algum desses itens não existir, o `plan` falha antes de criar qualquer recurso. Desde a ADR-030, os `DB/infra` dos repos OS-SERVICE, BILLING e EXECUTION não fazem mais essa busca: eles só criam a tabela DynamoDB e a política IAM do serviço.

### Contrato produzido (usado por `kubernetes/`, pelo repo LAMBDA e pelos repos dos serviços)

O Secret da API (`oficina-api-secrets`) é gerado pelo K8s Apply ([_k8s-apply.yml](../.github/workflows/_k8s-apply.yml)), com a connection string do usuário `management` lida no SSM. Os repos OS-SERVICE, BILLING e EXECUTION fazem o mesmo com o parâmetro de cada um.

| Item | Valor | Onde é usado |
|---|---|---|
| Identifier do RDS | `techchallenge-oficina-postgres` | Variable `RDS_INSTANCE_IDENTIFIER`: o K8s Apply busca o endpoint e o usuário master com `aws rds describe-db-instances`, para o Job. O repo LAMBDA faz a mesma busca |
| Database inicial e usuário master | `oficina` e `sa` (variáveis `rds_db_name` e `rds_username`) | O banco da Management. O master é usado só pelo Job e pela Lambda buscar-cliente |
| Porta | `5432` | Connection strings |
| Senha do master | Secret `RDS_PASSWORD` | Um só secret no monorepo, usado pelo Terraform do DB e pelo Job (K8s Apply). O repo LAMBDA precisa do **mesmo valor** |
| Banco, usuário e senha de cada serviço | Parâmetros SSM `/techchallenge-oficina/rds/<serviço>/database`, `/username` e `/password` | Só o Job deste monorepo |
| Connection string de cada serviço | Parâmetro SSM `/techchallenge-oficina/rds/<serviço>/connection-string` (SecureString) | O K8s Apply de cada repo lê só a sua: este monorepo, a do `management`, e os repos OS-SERVICE, BILLING e EXECUTION, as deles |
| SG do RDS | `techchallenge-oficina-rds-sg` | O repo LAMBDA adiciona neste SG a própria regra de entrada na porta `5432` |
| Tabela DynamoDB | `techchallenge-oficina-management-estoque-historico` | `DynamoDbSettings__TabelaHistoricoEstoque` no ConfigMap da API ([kubernetes/k8s/README.md](../kubernetes/k8s/README.md)) e o ARN da política `dynamodb-historico-estoque`, no `SQS/infra` |

As regras do SG do RDS são recursos separados (`aws_vpc_security_group_ingress_rule` / `aws_vpc_security_group_egress_rule`), não blocos inline. Assim, a regra criada pelo repo LAMBDA não é removida no próximo apply do DB.

Outputs do Terraform: `rds_identifier`, `rds_endpoint`, `rds_port`, `rds_database`, `rds_security_group_id`, `bancos_dos_servicos` (banco, usuário e nome do parâmetro da connection string de cada serviço, sem segredos), `dynamodb_historico_estoque_nome` e `dynamodb_historico_estoque_arn`.

## 4. Pré-requisitos (manuais, uma vez)

1. **Ambiente da fase 3 destruído** (mesmos nomes de recursos, como `techchallenge-oficina-postgres` e `techchallenge-oficina-rds-sg`): rode o Destroy dos repos da fase 3 e desative os workflows deles antes do primeiro Bootstrap.
2. **Bucket S3 `terraform-state-soat16`** em `us-east-1`, com versionamento, criptografia e bloqueio de acesso público. É o mesmo bucket dos outros states do projeto, cada um com uma key própria. O DB usa `techchallenge-oficina/fase-4/database.tfstate`, com lock nativo (`use_lockfile`).
3. **Usuário IAM `terraform`**, cujas access keys vão para os secrets do GitHub. Permissões necessárias para o DB:
   - EC2:
     - `ec2:Describe*`. Os data sources usam, entre outras, `DescribeVpcs`, `DescribeVpcAttribute`, `DescribeSubnets` e `DescribeSecurityGroups`, e o destroy do SG usa `DescribeNetworkInterfaces`. Ações Describe não aceitam restrição por recurso.
     - `ec2:CreateSecurityGroup`, `ec2:DeleteSecurityGroup`
     - `ec2:AuthorizeSecurityGroupIngress`, `ec2:AuthorizeSecurityGroupEgress`, `ec2:RevokeSecurityGroupIngress`, `ec2:RevokeSecurityGroupEgress`
     - `ec2:ModifySecurityGroupRules`, `ec2:CreateTags`, `ec2:DeleteTags`
   - EKS: `eks:DescribeCluster`, para achar a VPC pelo cluster (`data "aws_eks_cluster"`).
   - RDS: `rds:*DBInstance*`, `rds:*DBSubnetGroup*`, `rds:AddTagsToResource`, `rds:RemoveTagsFromResource`, `rds:ListTagsForResource`. Se for o primeiro RDS da conta, também `iam:CreateServiceLinkedRole`.
   - DynamoDB: criar, descrever, alterar (TTL e tags) e apagar a tabela `techchallenge-oficina-management-estoque-historico` (hoje o usuário `terraform` é administrador). A política da tabela, no `SQS/infra`, usa as permissões de IAM do [SQS/README.md](../SQS/README.md).
   - SSM: `ssm:PutParameter`, `ssm:DeleteParameter`, `ssm:GetParameter`, `ssm:GetParameters`, `ssm:AddTagsToResource` e `ssm:ListTagsForResource` em `arn:aws:ssm:us-east-1:<conta>:parameter/techchallenge-oficina/rds/*`, mais `ssm:DescribeParameters`, que não aceita restrição por recurso. O K8s Apply lê esses parâmetros com `ssm:GetParameter` (com `--with-decryption`), e os guards do Destroy usam `dynamodb:ListTables`.
   - S3: `s3:GetObject`, `s3:PutObject` e `s3:DeleteObject` em `arn:aws:s3:::terraform-state-soat16/techchallenge-oficina/fase-4/*` (states e locks de todas as pastas do Terraform do monorepo), mais `s3:ListBucket` no bucket.
4. **Secrets e Variables do GitHub**: veja a seção 5.
5. **Environment `destroy`** (Settings → Environments). Crie **antes** do primeiro Destroy, com você como *Required reviewer* e *Deployment branches* restrito a `main`. Se ele não existir, o GitHub cria na hora, sem proteção. Não dispare o Destroy com um Deploy ou Bootstrap em andamento (veja a seção 9).
6. **Proteção da branch `main`** (Settings → Branches): exija Pull Request e os status checks obrigatórios do monorepo. O do DB é o `validate-db / terraform` (lista completa no [README das pipelines](../.github/workflows/README.md)). Cada check só aparece na lista depois que o primeiro PR rodar a pipeline.

## 5. Secrets e Variables

Ficam no monorepo, e a lista completa está no [README das pipelines](../.github/workflows/README.md). O DB usa:
- os secrets `AWS_ACCESS_KEY_ID` e `AWS_SECRET_ACCESS_KEY` (usuário IAM `terraform`) e a variable `AWS_REGION` (`us-east-1`);
- o secret `RDS_PASSWORD`, senha master do RDS, passada ao Terraform como `TF_VAR_rds_password`. O K8s Apply usa o mesmo secret, só no Job dos bancos: a API conecta com o usuário `management`;
- a variable `RDS_INSTANCE_IDENTIFIER`, usada pelo K8s Apply (seção 3). As variables `RDS_DATABASE` e `RDS_USERNAME` não são mais usadas e podem ser apagadas: o banco e o usuário de cada serviço vêm do SSM, e o usuário master, da própria instância.

**Regras para `RDS_PASSWORD`:**
- Use de 8 a 128 caracteres ASCII imprimíveis, **sem** `/`, `'`, `"`, `@`, espaço e `;`.
  - O RDS rejeita os cinco primeiros.
  - O `;` quebra a connection string da Lambda buscar-cliente, no repo LAMBDA.
- Não reaproveite a senha de desenvolvimento local.
- O secret `RDS_PASSWORD` do repo LAMBDA precisa ter o mesmo valor.

**Senhas dos usuários dos serviços:** o Terraform gera as quatro (`random_password`, 32 letras e números, sem `;` nem `'`) e as guarda no state e no SSM. Ninguém digita essas senhas nem as guarda no GitHub.

**Rotação da senha:**
1. Atualize o secret `RDS_PASSWORD` no monorepo e no repo LAMBDA.
2. Rode o workflow **Bootstrap**: ele aplica a senha nova no RDS, e o K8s Apply do fim já usa a senha nova no Job. As APIs não usam o master e não são afetadas. Trocar um secret não dispara o Deploy, e o Deploy só aplica o DB com push em `DB/infra/**` ou no `_terraform.yml`.
3. Rode o **Deploy** do repo LAMBDA, para a Lambda buscar-cliente receber a senha nova.

**Rotação da senha de um serviço:**
1. A partir de `DB/infra/` (seção 7), rode `terraform apply -replace` com o endereço `random_password.banco["<serviço>"]`. O Terraform gera a senha nova e atualiza os parâmetros SSM do serviço.
2. Rode o workflow **K8s Apply** deste monorepo: o Job aplica a senha nova no PostgreSQL. Para a Management, este passo basta.
3. Rode o **K8s Apply** do repo do serviço, para a API receber a connection string nova.

## 6. Pipelines (GitHub Actions)

O DB não tem workflows próprios: roda nas pipelines do monorepo, pelo workflow reutilizável `_terraform.yml` com `working-directory: DB/infra`. Os detalhes estão no [README das pipelines](../.github/workflows/README.md).

| Workflow | O que faz com o DB |
|---|---|
| **Bootstrap** (manual) | `terraform apply` depois da foundation e dos addons, antes da imagem e do K8s Apply, que roda o Job dos bancos antes dos manifests |
| **Deploy**, em Pull Request | `validate-db` (sem AWS, check obrigatório) e `plan-db` (informativo; exige o cluster de pé e não roda em PR de fork, que não recebe secrets). O `validate-k8s` monta o `DB/init` offline, com os templates |
| **Deploy**, em push na `main` com mudança em `DB/infra/**` ou no `_terraform.yml` | `apply-db` e, em seguida, o K8s Apply com restart: o Job confere os bancos e os usuários, e o Secret recebe a connection string do SSM |
| **Deploy**, em push na `main` com mudança em `DB/init/**` | Só o K8s Apply com restart (Job e manifests) |
| **Destroy** (manual, `confirm = destroy` + aprovação) | `terraform destroy` do DB antes dos addons e da foundation. Apaga a instância, com os quatro bancos, e os parâmetros SSM |

Apply e destroy só rodam a partir da `main` e esperam até 15 min por um lock do state (`-lock-timeout=15m`). A tabela DynamoDB, as senhas e os parâmetros SSM seguem os mesmos jobs do RDS, sem job novo.

Enquanto o cluster EKS não existir (antes do primeiro Bootstrap ou depois do Destroy), o `plan-db` dos PRs e o `apply-db` do push falham, porque o DB acha a VPC pelo cluster. O `validate-db` continua verde, então os PRs podem ser mergeados. Quando o ambiente voltar, rode o **Bootstrap** para aplicar o estado da `main`. **Não use "Re-run" em um Deploy antigo que falhou**: o re-run aplica o commit daquele run, que pode estar desatualizado, e desfaria mudanças mergeadas depois. O Bootstrap sempre aplica a HEAD da `main`.

## 7. Uso local

Com a AWS CLI configurada com o usuário `terraform`, a partir de `DB/infra/`:

```powershell
Copy-Item terraform.tfvars.example terraform.tfvars   # e informe rds_password
terraform init
terraform fmt -check -recursive
terraform validate
terraform plan -var-file="terraform.tfvars"
terraform apply -var-file="terraform.tfvars"
```

Em `rds_password`, use **o mesmo valor** do secret `RDS_PASSWORD`. O state é o mesmo do CI, e um valor diferente troca na hora a senha master do RDS (`apply_immediately = true`): a Lambda buscar-cliente deixa de conectar, e o Job do próximo K8s Apply falha até o secret ter o mesmo valor. O `terraform.tfvars` é ignorado pelo Git e não deve ser versionado. O `.terraform.lock.hcl` **é** versionado e fixa as versões dos providers AWS e random. Para atualizá-lo, rode `terraform init -upgrade` e depois `terraform providers lock -platform=linux_amd64 -platform=windows_amd64`.

Para validar sem acessar a AWS: `terraform init -backend=false` e `terraform validate`.

O Job de [init/](init) só roda no cluster. Localmente, o docker-compose de cada repo continua com um PostgreSQL próprio, sem o Job.

## 8. Destruição e custos

A instância RDS, uma só para os quatro serviços, gera custo enquanto existe. A tabela DynamoDB é sob demanda: é cobrada por requisição e por armazenamento, o que, com poucos itens e a expiração em 180 dias, fica perto de zero. Para remover, rode o workflow **Destroy** do monorepo com `confirm = destroy` e aprove no environment. Ele destrói o ambiente inteiro (SQS, DB, addons e foundation), inclusive os bancos dos quatro serviços, a tabela DynamoDB e o histórico: não há um destroy só do banco. Antes, rode o Destroy do repo LAMBDA e os dos repos OS-SERVICE, BILLING e EXECUTION (seção 3). Os desses três não apagam os bancos deles, que só saem com o Destroy deste monorepo. O bucket S3 do state não é removido.

## 9. Troubleshooting

- **Cluster EKS não encontrado / `no matching EC2 Security Group found` / precondition das subnets (2 AZs):** o cluster ou a rede da foundation não existe ou mudou de nome. Confira o contrato da seção 3.
- **`Error acquiring the state lock`:** outro apply/destroy está rodando (no CI, o apply e o destroy esperam até 15 min pelo lock). Se o lock ficou preso depois de um run cancelado, rode em `DB/infra/` `terraform force-unlock <LOCK_ID>`, ou apague o objeto `techchallenge-oficina/fase-4/database.tfstate.tflock` do bucket.
- **Destroy aparece como "cancelled":** no comportamento padrão do GitHub (`queue: single`), um run mais novo no mesmo grupo de concorrência substitui o que estava pendente. Rode o Destroy de novo, sem nenhum Deploy ou Bootstrap em andamento.
- **Job `oficina-db-init` falhou:** o passo "Criar os bancos e os usuários dos serviços (Job no cluster)" mostra o `describe` e o log do Job.
  - `password authentication failed for user "sa"`: o secret `RDS_PASSWORD` não é a senha atual do master. Rode o Bootstrap, que aplica o secret no RDS (seção 5).
  - Timeout de conexão: confira a regra do SG do RDS a partir do SG dos nodes (seção 3).
  - `ParameterNotFound`, antes do Job: os parâmetros `/techchallenge-oficina/rds/*` ainda não existem. Rode o Bootstrap, para o `DB/infra` criá-los.
- **API de um serviço com `password authentication failed` ou `permission denied for database`:** a connection string no Secret do serviço está desatualizada, por exemplo depois de uma senha recriada (seção 3). Rode o K8s Apply deste monorepo e, depois, o do repo do serviço.
