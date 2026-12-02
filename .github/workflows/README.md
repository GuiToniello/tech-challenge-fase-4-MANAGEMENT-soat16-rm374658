# Pipelines (GitHub Actions)

As pipelines deste monorepo cuidam de tudo que ficava em três repositórios na fase 3, mais as filas da fase 4:

- **Aplicação** (`server/`): build e testes, além da imagem da Management API no ECR, que é criado manualmente.
- **Cluster e borda** (`kubernetes/`): VPC, EKS, API Gateway (com as rotas `/management`, `/os`, `/billing` e `/execution` e o webhook do Mercado Pago), NLB, addons e manifests.
- **Banco** (`DB/`): o RDS PostgreSQL, uma instância com o banco e o usuário de cada um dos quatro serviços (senhas no SSM e Job `DB/init`, [ADR-030](../../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md)), e a tabela DynamoDB do histórico de movimentações de estoque ([ADR-027](../../docs/adr/ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md)).
- **Filas** (`SQS/`): as filas Amazon SQS FIFO entre a Management, o OS Service, o Billing e o Execução e Produção, os usuários IAM e as chaves no SSM Parameter Store, além da política IAM do usuário da Management na tabela DynamoDB do histórico de estoque (no mesmo state do usuário).

A ordem entre as partes, que antes era manual entre repositórios, agora é feita com `needs` entre jobs.

```
.github/workflows/
  _build-test.yml   (workflow_call)      - restore, build e testes (com cobertura) da solution .slnx e análise no SonarQube Cloud
  _build-push.yml   (workflow_call)      - docker compose build + push da imagem da Management API no ECR
  _terraform.yml    (workflow_call)      - validate/plan/apply/destroy de uma pasta do Terraform
  _k8s-apply.yml    (workflow_call)      - kustomize offline (validate) ou Job dos bancos e kubectl apply -k no EKS (apply)
  bootstrap.yml     (workflow_dispatch)  - sobe o ambiente inteiro, na ordem
  deploy.yml        (pull_request, push) - PR: valida tudo; push na main: aplica só o que mudou, na ordem
  destroy.yml       (workflow_dispatch)  - derruba o ambiente inteiro, na ordem inversa
  k8s-apply.yml     (workflow_dispatch)  - roda o Job dos bancos, reaplica os manifests e reinicia a API
```

> Convenção: workflows que começam com `_` são internos e são chamados com `uses: ./.github/workflows/_x.yml`.

**Ordem com os repositórios OS-SERVICE, BILLING, EXECUTION e LAMBDA**, que são separados:
- **Para subir:** Bootstrap deste repo → Bootstrap do [OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658) → Bootstrap do [EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658) (o OS Service precisa consumir os eventos novos, `DiagnosticoIniciado` e `ExecucaoFinalizada`, antes de o Execução e Produção publicá-los); o do [BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658) roda a qualquer momento depois deste → Deploy do [LAMBDA](https://github.com/GuiToniello/tech-challenge-fase-4-LAMBDA-soat16-rm374658). O OS-SERVICE, o BILLING e o EXECUTION usam a VPC, o EKS, as rotas `/os`, `/billing` e `/execution`, as filas e o banco de cada um na instância RDS criados aqui; as Lambdas usam a VPC e o RDS.
- **Para derrubar:** Destroy do LAMBDA, do OS-SERVICE, do BILLING e do EXECUTION, em qualquer ordem → Destroy deste repo.

## 1. Workflows reutilizáveis

### `_build-test.yml`
- `actions/checkout@v7` e `actions/setup-dotnet@v6` (10.0.x).
- `dotnet restore`, `dotnet build -c Release` e `dotnet test -c Release` em `server/TechChallenge.Oficina.API.slnx`.
- Os testes usam banco em memória e mocks (SQS e DynamoDB). Não precisam de AWS, banco nem Docker, então rodam também em PR de fork.
- **Cobertura e SonarQube Cloud:** o `dotnet test` sempre coleta a cobertura (coverlet, formato OpenCover) em `TestResults/`. Com o secret `SONAR_TOKEN`, o build e os testes rodam entre o `begin` e o `end` do SonarScanner for .NET, e a análise e a cobertura vão para o projeto [`GuiToniello_tech-challenge-fase-4-MANAGEMENT-soat16-rm374658`](https://sonarcloud.io/project/overview?id=GuiToniello_tech-challenge-fase-4-MANAGEMENT-soat16-rm374658) (organização `guitoniello`), sem os projetos de teste e as `Migrations`. O `GlobalExceptionHandlerMiddleware` fica fora só da cobertura (`sonar.coverage.exclusions`), não da análise: ele apenas transforma as exceções não tratadas em resposta de erro. Sem o secret (ou em PR de fork), os passos do Sonar são pulados. O job não espera o quality gate, e os passos do Sonar têm `continue-on-error`: uma falha no Sonar não reprova o `build-test`. A *Automatic Analysis* do projeto no SonarQube Cloud precisa estar desligada.

### `_build-push.yml`
- Recebe o input `image-tag`. O Bootstrap e o Deploy passam sempre `latest`, a tag fixa dos manifests em `kubernetes/k8s/`.
- Passos:
  1. Bloqueio fora da `main`: falha com erro em vez de publicar código não revisado.
  2. Confere se a variable `ECR_REGISTRY` existe.
  3. Configura as credenciais AWS e faz login no ECR.
  4. Roda `docker compose build` e `docker compose push` do serviço `management-api`, com `REGISTRY_PREFIX=<ECR_REGISTRY>/` e `IMAGE_TAG=<image-tag>`.
- Concorrência: na `main` usa o grupo fixo `ecr-push`, que serializa os pushes.

### `_terraform.yml`
- Inputs:
  - `working-directory`: `kubernetes/infra/foundation`, `kubernetes/infra/addons`, `DB/infra` ou `SQS/infra`.
  - `command`: `validate`, `plan`, `apply` ou `destroy`.
- Passos:
  1. Bloqueio de apply/destroy fora da `main`.
  2. Só no addons: confere os secrets e variables do Datadog. Pule essa conferência com `DD_ENABLED=false`.
  3. Configura as credenciais AWS (exceto no validate).
  4. Terraform 1.15.8.
  5. `init`, com `-backend=false` no validate.
  6. `fmt -check -recursive` e `validate`.
  7. `plan -lock=false`, ou então `apply`/`destroy -auto-approve -lock-timeout=15m`.
- **Variáveis:** todas as pastas recebem os mesmos `TF_VAR_*`:
  - `TF_VAR_rds_password`, do secret `RDS_PASSWORD`;
  - os `TF_VAR_datadog_*`, dos secrets e variables `DD_*`.

  O Terraform ignora `TF_VAR_` de variável que a pasta não declara. O `SQS/infra` não usa nenhum deles.
- **Concorrência:** um grupo por pasta. Validate e plan cancelam o run anterior; apply e destroy esperam na fila.
- **Histórico de estoque no DynamoDB:** a tabela `techchallenge-oficina-management-estoque-historico` fica no `DB/infra` (`dynamodb.tf`, no state do RDS), mas a política inline `dynamodb-historico-estoque` dela fica no `SQS/infra` (`iam.tf`), no mesmo state do usuário IAM `techchallenge-oficina-management-sqs`. Por isso nenhuma ordem entre jobs mudou: o `DB/infra` e o `SQS/infra` continuam em paralelo no Bootstrap, no Deploy e no Destroy, a política monta o ARN da tabela pelo nome (o IAM o aceita antes de a tabela existir) e, se o usuário for recriado, ela volta no mesmo apply.

| Pasta | State (bucket `terraform-state-soat16`) |
|---|---|
| `kubernetes/infra/foundation` | `techchallenge-oficina/fase-4/k8s-foundation.tfstate` |
| `kubernetes/infra/addons` | `techchallenge-oficina/fase-4/k8s-addons.tfstate` |
| `DB/infra` | `techchallenge-oficina/fase-4/database.tfstate` |
| `SQS/infra` | `techchallenge-oficina/fase-4/sqs.tfstate` |

### `_k8s-apply.yml`
- Inputs: `command` (`validate` ou `apply`) e `restart-pods` (boolean).
- **validate:** copia os templates `kubernetes/k8s/.env.example`, `DB/init/.env.example` e `DB/init/servicos.txt.example` e roda `kubectl kustomize` em `kubernetes/k8s` e em `DB/init`, offline (passo "Kustomize build (offline)").
- **apply:**
  1. Bloqueio fora da `main`.
  2. Checkout da **ponta da `main`**, para um run antigo não sobrescrever manifests mais novos.
  3. Confere os secrets e variables (`EKS_CLUSTER_NAME`, `RDS_INSTANCE_IDENTIFIER`, `RDS_PASSWORD` e `RESEND_API_KEY`).
  4. Roda `aws eks update-kubeconfig`.
  5. Descobre o endpoint e o usuário master do RDS pelo `RDS_INSTANCE_IDENTIFIER`.
  6. Gera `kubernetes/k8s/.env`, com a chave do Resend e a connection string da Management, lida do SSM (`/techchallenge-oficina/rds/management/connection-string`, criada pelo `DB/infra`, com o usuário `management`) e mascarada no log. Se o parâmetro não existir, falha pedindo o Bootstrap.
  7. Lê do SSM a chave do usuário IAM da Management (`/techchallenge-oficina/sqs/management/access-key-id` e `/secret-access-key`, criados pelo `SQS/infra`), mascara os valores no log e os acrescenta ao `.env` como `AWS_ACCESS_KEY_ID` e `AWS_SECRET_ACCESS_KEY`. A mesma chave serve às filas SQS e à tabela DynamoDB do histórico de estoque (no log, é o passo "Adicionar a chave do usuário IAM da Management (SQS e DynamoDB) ao kubernetes/k8s/.env"). Se os parâmetros não existirem, falha pedindo o Bootstrap.
  8. Roda o Job `oficina-db-init` ([DB/init](../../DB/init/job.yml)), com o usuário master e o `RDS_PASSWORD` (passo "Criar os bancos e os usuários dos serviços (Job no cluster)"). Antes, lê do SSM o banco, o usuário e a senha de cada um dos quatro serviços (`/techchallenge-oficina/rds/<servico>/*`, com as senhas mascaradas). O Job é idempotente: cria ou confere cada banco e usuário. O passo espera o Job por até 180 s e, se ele falhar, mostra o `describe` e o log.
  9. Apaga o Job, o Secret e o ConfigMap dele, mesmo se o passo anterior falhar (passo "Apagar o Job e o Secret dos bancos").
  10. `kubectl apply -k kubernetes/k8s`.
  11. Se `restart-pods`, `kubectl rollout restart`.
- O Secret `oficina-api-secrets` não tem hash no nome. Por isso, trocar a senha, a chave do Resend ou a chave do usuário IAM só chega aos pods com restart.

## 2. `bootstrap.yml`

- **Gatilho:** `workflow_dispatch`, a partir da `main`.
- **Jobs, nesta ordem:**
  1. `build-test`, para falhar antes de criar recursos pagos;
  2. `terraform-foundation` e, em paralelo, `terraform-sqs` (filas, usuários IAM, chaves no SSM e a política DynamoDB da Management, que não dependem da VPC nem do EKS);
  3. `terraform-addons`, depois da foundation;
  4. `terraform-db` (RDS, com as senhas e os parâmetros SSM dos bancos dos quatro serviços, e tabela DynamoDB do histórico de estoque);
  5. `build-push`;
  6. `k8s-apply` (Job dos bancos e manifests, com restart), depois do `build-push` e do `terraform-sqs`.

A tabela DynamoDB do histórico de estoque não mudou a ordem dos jobs: ela é criada no `terraform-db`, e a política dela, no `terraform-sqs`, no mesmo state do usuário IAM da Management (veja `_terraform.yml`).

Use na primeira criação, para recriar o ambiente depois de um Destroy ou para reaplicar a HEAD da `main`. É também o jeito de aplicar uma troca das variables `DD_ENABLED` ou `DD_SYNTHETICS_STATUS`. Depois dele, rode os Bootstraps dos repos OS-SERVICE e EXECUTION, nesta ordem, e o do BILLING (a qualquer momento), e por fim o Deploy do repo LAMBDA.

## 3. `deploy.yml`

| Evento | Jobs | Observação |
|---|---|---|
| `pull_request` → `main` (sem filtro de paths) | `build-test`, `validate-foundation`, `validate-addons`, `validate-db`, `validate-sqs`, `validate-k8s` | **Checks obrigatórios.** Não usam AWS |
| | `plan-foundation`, `plan-addons`, `plan-db`, `plan-sqs` | Informativos. O addons e o DB precisam do ambiente de pé (leem o cluster); o SQS, não. Pulados em PR de fork |
| `push` na `main` | `build-test` e `changes` (`dorny/paths-filter`) | Os filtros são `app` (`server/**`, `docker-compose.yml`), `infra` (`kubernetes/infra/**`), `db` (`DB/infra/**`), `sqs` (`SQS/infra/**`) e `k8s` (`kubernetes/k8s/**` e `DB/init/**`). Cada filtro inclui também o workflow reutilizável correspondente |
| | `apply-foundation` → `apply-addons` | Se `infra` mudou |
| | `apply-db` | Se `db` mudou. Espera a infra |
| | `apply-sqs` | Se `sqs` mudou. Roda em paralelo, sem esperar a infra |
| | `build-push` | Se `app` mudou. Espera os testes e o DB |
| | `apply-k8s` (com restart) | Se qualquer parte mudou: imagem nova, manifests, Job dos bancos, RDS recriado, senha nova de um banco, cluster recriado ou chave nova do SQS. Roda o Job dos bancos antes dos manifests. Espera o `build-push` e o `apply-sqs` |

- Os jobs encadeados usam `!failure() && !cancelled()`: um job pulado não trava os seguintes, mas uma falha trava.
- **Concorrência:** os pushes na `main` rodam um de cada vez, na ordem (`deploy-main`). Em PR, um push novo cancela a verificação anterior.
- **O PR não usa filtro de paths de propósito.** Com filtro, os checks obrigatórios ficariam *pending* em PRs que só mexem em documentação.
- **Custo:**
  - **o primeiro push na `main`** marca todos os arquivos como alterados e aplica tudo. Se os secrets da AWS já estiverem configurados, ele cria o ambiente inteiro; sem eles, os jobs de apply falham na credencial e não criam nada;
  - um push em `kubernetes/infra/**` com o ambiente desligado recria o cluster do zero;
  - um push em `server/**` com o ambiente desligado publica a imagem, mas o `apply-k8s` falha porque não há cluster;
  - um push em `SQS/infra/**` com o ambiente desligado recria as filas, os usuários, as chaves e a política DynamoDB da Management (sem custo relevante), e o `apply-k8s` falha porque não há cluster.
- **Chave do SQS recriada:** o `apply-k8s` daqui atualiza só o Secret da Management. Rode o K8s Apply dos repos OS-SERVICE, BILLING e EXECUTION para os três serviços receberem a chave nova. Se o apply recriar os usuários IAM, a política DynamoDB da Management volta no mesmo apply; as dos outros três serviços, não (ficam no `DB/infra` de cada repo): rode os Bootstraps deles.
- **Senha de banco recriada:** se o `DB/infra` gerar uma senha nova para o usuário de um banco, o `apply-k8s` daqui aplica a senha no Postgres, pelo Job, e atualiza só o Secret da Management. Rode o K8s Apply do serviço afetado (repo OS-SERVICE, BILLING ou EXECUTION) para ele receber a connection string nova; até lá, as conexões novas dele são recusadas.
- **Ambiente (ou RDS) recriado por um push:** os repos OS-SERVICE, BILLING e EXECUTION usam o cluster, o API Gateway, as filas e o banco de cada um na instância RDS daqui. Depois, rode os Bootstraps deles, na ordem do começo deste README, e o Deploy do repo LAMBDA.
- **Não use "Re-run" em um Deploy antigo:** ele reaplicaria a infra e publicaria `latest` de um commit antigo. Para reaplicar a HEAD, use o Bootstrap.
- **Mudanças só no `deploy.yml`** não aplicam nada. Se precisar, rode o Bootstrap ou o K8s Apply.

## 4. `destroy.yml`

- **Gatilho:** `workflow_dispatch` com o input obrigatório `confirm`. O GitHub não diferencia maiúsculas nessa comparação.

| Job | Quando roda | O que faz |
|---|---|---|
| `reject` | `confirm` ≠ `destroy` ou branch ≠ `main` | **Falha** com erro, em vez de terminar verde sem ter destruído nada |
| `lambda-check` | `confirm` = `destroy` na `main` | **Falha** se o SG `techchallenge-oficina-lambda-sg` (Lambda do repo LAMBDA na VPC) ainda existir. Rode antes o Destroy do LAMBDA |
| `os-service-check` | `confirm` = `destroy` na `main` | **Falha** se a tabela DynamoDB `techchallenge-oficina-os-saga-historico` (repo OS-SERVICE) ainda existir (`dynamodb:ListTables`): enquanto ela existir, o serviço está de pé, usa o banco `oficina_os` da instância RDS daqui e tem a política IAM da tabela no usuário IAM que o `SQS/infra` daqui destrói. Rode antes o Destroy do OS-SERVICE |
| `billing-check` | `confirm` = `destroy` na `main` | **Falha** se a tabela DynamoDB `techchallenge-oficina-billing-pagamentos-historico` (repo BILLING) ainda existir, pelo mesmo motivo (banco `oficina_billing`). Rode antes o Destroy do BILLING |
| `execution-check` | `confirm` = `destroy` na `main` | **Falha** se a tabela DynamoDB `techchallenge-oficina-execution-producao-historico` (repo EXECUTION) ainda existir, pelo mesmo motivo (banco `oficina_execution`). Rode antes o Destroy do EXECUTION |
| `gate` | depois dos quatro checks (`lambda-check`, `os-service-check`, `billing-check` e `execution-check`) | `environment: destroy`: aprovação manual. É um job à parte porque um job com `uses:` não aceita `environment` |
| `terraform-destroy-sqs` | depois do `gate` | Destroy do `SQS/infra`: filas, DLQs, usuários IAM (com as políticas `sqs` e, na Management, `dynamodb-historico-estoque`) e parâmetros do SSM. Roda em paralelo com o do DB |
| `terraform-destroy-db` | depois do `gate` | Destroy do `DB/infra`: RDS (com os bancos dos quatro serviços), parâmetros SSM com as senhas deles e tabela DynamoDB. **Os dados dos quatro bancos e o histórico de movimentações de estoque são perdidos** |
| `terraform-destroy-addons` | depois do DB | Destroy do `kubernetes/infra/addons`: Metrics Server, Datadog Agent e recursos do Datadog |
| `terraform-destroy-foundation` | depois do DB e dos addons | Destroy do `kubernetes/infra/foundation`: EKS, API Gateway, VPC Link, NLB e VPC |

- **A foundation roda mesmo se os addons falharem**, por exemplo com chaves do Datadog revogadas, para o EKS nunca ficar ligado gerando custo. O run continua vermelho.
- **A foundation não roda** se o destroy do DB falhar (a VPC não sairia com o RDS dentro) ou se o dos addons for cancelado. Nesses casos, rode o Destroy de novo.
- Configure o environment `destroy` **antes** do primeiro uso, com *Required reviewers* e *Deployment branches* restrito a `main`. Se ele não existir, o GitHub o cria sem proteção.
- **Não dispare o Destroy com Deploy, Bootstrap ou K8s Apply em andamento.** Os jobs dividem os grupos de concorrência.

## 5. `k8s-apply.yml`

- **Gatilho:** `workflow_dispatch`, com o input `restart-pods` (padrão `true`).
- **Quando usar:**
  - depois de trocar `RESEND_API_KEY`;
  - para reiniciar a API sem passar pelo Deploy.
- Roda o Job dos bancos antes dos manifests, como o Bootstrap e o Deploy. Só atualiza a Management API: os repos OS-SERVICE, BILLING e EXECUTION têm o próprio K8s Apply (por exemplo, para receberem a chave nova do usuário IAM ou a connection string nova do banco de cada um).
- **Para trocar `RDS_PASSWORD`, use o Bootstrap, não o K8s Apply.** A senha master nova precisa ser aplicada no RDS (`DB/infra`) antes de o Job dos bancos usá-la. Depois rode o Deploy do repo LAMBDA.
- **Usuário IAM da Management recriado:** não é preciso rodar nada a mais pela política do DynamoDB. Ao contrário dos repos OS-SERVICE, BILLING e EXECUTION (que pedem o Bootstrap deles), ela fica no `SQS/infra`, com o usuário, e volta no mesmo apply; o Bootstrap e o Deploy já reaplicam os manifests depois do `SQS/infra`, com a chave nova.
- Mudanças no spec do Deployment (imagem, recursos, probes) já fazem rollout sozinhas.

---

## Secrets e Variables

Configure em **Settings → Secrets and variables → Actions**:

| Nome | Tipo | Uso |
|---|---|---|
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | Secret | Todos os jobs que acessam a AWS (usuário IAM `terraform`) |
| `RDS_PASSWORD` | Secret | `_terraform.yml` (`TF_VAR_rds_password` do `DB/infra`, senha master do RDS) e `_k8s-apply.yml` (Job dos bancos, com o usuário master). O repo LAMBDA usa o mesmo valor |
| `RESEND_API_KEY` | Secret | `_k8s-apply.yml` |
| `DD_API_KEY` / `DD_APP_KEY` | Secret | `_terraform.yml`: conferência e `TF_VAR_datadog_*` do addons |
| `DD_ALERT_RECIPIENTS` | Secret (opcional) | Destinatários dos monitores (ex.: `@seu-email@dominio.com`). É secret porque o repositório é público e o plan imprime as mensagens |
| `SONAR_TOKEN` | Secret (opcional) | `_build-test.yml`: análise no SonarQube Cloud (organização `guitoniello`). Vazio, o build e os testes rodam sem a análise |
| `AWS_REGION` | Variable | Todos (`us-east-1`) |
| `ECR_REGISTRY` | Variable | `_build-push.yml` (`903936907231.dkr.ecr.us-east-1.amazonaws.com`) |
| `EKS_CLUSTER_NAME` | Variable | `_k8s-apply.yml` (`techchallenge-oficina-eks`) |
| `RDS_INSTANCE_IDENTIFIER` | Variable | `_k8s-apply.yml` (`techchallenge-oficina-postgres`) |
| `RDS_DATABASE` / `RDS_USERNAME` | Variable | Não são mais usadas (ADR-030): a connection string da Management vem do SSM, e o usuário master, do próprio RDS. Podem ser apagadas |
| `DD_SITE` | Variable | `_terraform.yml` (`datadoghq.com`) |
| `DD_ENABLED` | Variable (opcional) | Padrão `true`; `false` desliga o Datadog |
| `DD_SYNTHETICS_STATUS` | Variable (opcional) | Padrão `live`; `paused` pausa os synthetics |

Em relação à fase 3, saem o secret `K8S_REPO_TOKEN` e a variable `K8S_REPO`. O disparo entre repositórios deixou de existir. Não há secret nem variable para o SQS nem para o DynamoDB: as chaves dos usuários IAM ficam no SSM e são lidas pelo `_k8s-apply.yml` (a da Management serve às filas e à tabela do histórico de estoque), e o nome da tabela fica no ConfigMap. Também não há secret para os bancos dos serviços: as senhas e as connection strings ficam no SSM, em `/techchallenge-oficina/rds/<servico>/*`, criadas pelo `DB/infra` e lidas pelo `_k8s-apply.yml`.

**Permissões IAM do usuário `terraform`**: as mesmas da fase 3, com cinco mudanças:
- O acesso ao state no S3 agora é em `arn:aws:s3:::terraform-state-soat16/techchallenge-oficina/fase-4/*`, com `s3:GetObject`, `s3:PutObject` e `s3:DeleteObject`, mais `s3:ListBucket` no bucket. Os detalhes estão em [kubernetes/README.md](../../kubernetes/README.md) e [DB/README.md](../../DB/README.md).
- O `SQS/infra` cria filas SQS, usuários IAM com policy inline e access key, e parâmetros SecureString no SSM; o `_k8s-apply.yml` lê esses parâmetros (`ssm:GetParameter`). Detalhes em [SQS/README.md](../../SQS/README.md).
- O `DB/infra` também cria e apaga a tabela DynamoDB do histórico de estoque, e o `SQS/infra`, a política inline `dynamodb-historico-estoque` do usuário da Management: precisa de permissões no DynamoDB e de `iam:PutUserPolicy` (com `iam:GetUserPolicy` e `iam:DeleteUserPolicy`); hoje o usuário é administrador.
- O `DB/infra` também grava as senhas dos bancos dos serviços no SSM ([ADR-030](../../docs/adr/ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md)): `ssm:PutParameter`, `ssm:DeleteParameter`, `ssm:GetParameter`, `ssm:GetParameters`, `ssm:AddTagsToResource` e `ssm:ListTagsForResource` em `/techchallenge-oficina/rds/*`, mais `ssm:DescribeParameters`, que não aceita restrição por recurso. O `_k8s-apply.yml` lê esses parâmetros (`ssm:GetParameter`), e os checks do Destroy listam as tabelas DynamoDB (`dynamodb:ListTables`). Como o usuário é administrador, nada muda hoje.
- A foundation cria o log group do access log do API Gateway no CloudWatch Logs e liga o log no stage. As permissões `logs:*` estão no [kubernetes/README.md](../../kubernetes/README.md) (seção 3). Como o usuário é administrador, nada muda hoje.

Para o push no ECR:
- `ecr:GetAuthorizationToken`, em `*`.
- Em `arn:aws:ecr:us-east-1:903936907231:repository/techchallenge-oficina-*`:
  - `ecr:BatchCheckLayerAvailability`, `ecr:InitiateLayerUpload`, `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`
  - `ecr:PutImage`, `ecr:BatchGetImage`

**Proteção da `main`** (Settings → Branches): exija Pull Request e os checks abaixo. Eles aparecem na lista depois que o primeiro PR roda.
- `build-test / build-test`
- `validate-foundation / terraform`
- `validate-addons / terraform`
- `validate-db / terraform`
- `validate-sqs / terraform`
- `validate-k8s / kubectl`

Todos os callers passam os secrets com `secrets: inherit`, e todos os workflows declaram `permissions: contents: read`.

**Actions de terceiros fixadas pelo SHA:** `aws-actions/*`, `azure/setup-kubectl`, `hashicorp/setup-terraform` e `dorny/paths-filter` são referenciadas pelo SHA completo do commit, com a versão num comentário (`@<sha> # v6.3.2`), como pede a regra `githubactions:S7637` do SonarQube Cloud. Uma tag como `v6` pode ser movida para outro código, que rodaria com as credenciais da AWS. As `actions/*`, da própria GitHub, ficam pela tag. Para atualizar, troque o SHA e o comentário pelos da versão nova: `git ls-remote --tags https://github.com/<dono>/<action>` mostra o commit de cada tag (numa tag anotada, a linha terminada em `^{}`).
