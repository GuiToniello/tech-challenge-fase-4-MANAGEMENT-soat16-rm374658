# ADR-030: Instância RDS Única com Banco por Serviço

**Status**: Aceita (fase 4). Vale para os quatro serviços: a Management, neste monorepo, e o OS Service, o Billing e o Execução e Produção, nos repositórios OS-SERVICE, BILLING e EXECUTION. Atualiza o "banco próprio" da [ADR-017](ADR-017-PostgreSQL-no-Amazon-RDS-e-Modelo-de-Dados.md), da [ADR-019](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-019-OS-Service-Microsservico-com-Banco-Proprio.md), da [ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md) e da [ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md): cada serviço continua com o próprio banco, agora numa instância RDS compartilhada.

**Resumo**:
O free plan da AWS recusou a terceira instância RDS do projeto. Por isso, os quatro serviços passam a usar uma só instância PostgreSQL, a `techchallenge-oficina-postgres` (`db.t3.micro`), criada pelo `DB/infra` deste monorepo.
- **Banco e usuário:** cada serviço tem o próprio banco e o próprio usuário Postgres, que é dono só desse banco. O Postgres recusa a conexão de qualquer outro usuário.
- **Senha:** gerada pelo Terraform e publicada só no caminho SSM do serviço.
- **Criação:** um Job no cluster cria os bancos e os usuários.

O isolamento entre os serviços não muda: nenhum serviço acessa o banco de outro, e eles só conversam por eventos SQS.

> As ADRs e RFCs são numeradas em sequência única entre este monorepo e os repositórios [OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658), [BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658), [EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658) e [LAMBDA](https://github.com/GuiToniello/tech-challenge-fase-4-LAMBDA-soat16-rm374658). O índice das decisões está no [docs/arquitetura.md](../arquitetura.md#5-decisões-de-arquitetura-rfcs-e-adrs).

**Contexto**:
- **Antes, cada serviço criava a própria instância RDS** no `DB/infra` do próprio repositório:

  | Serviço | Instância |
  |---|---|
  | Management | `techchallenge-oficina-postgres` |
  | OS Service | `techchallenge-oficina-os-postgres` |
  | Billing | `techchallenge-oficina-billing-postgres` |
  | Execução e Produção | `techchallenge-oficina-execution-postgres` |

- **A conta da AWS do projeto está no free plan.** Com as instâncias da Management e do OS Service de pé, o Bootstrap do EXECUTION falhou ao criar a terceira:

  > `InstanceQuotaExceeded: You reached the maximum number of instances available with free plan accounts. To remove all limitations, upgrade your account plan.`

- **O que a AWS documenta sobre esse limite:**
  - o free plan cobre o RDS só em instâncias `db.t3.micro` e `db.t4g.micro`, Single-AZ ([Amazon RDS Free Tier](https://aws.amazon.com/rds/free/)). O projeto já usa `db.t3.micro`, sem Multi-AZ;
  - a cota padrão de uma conta paga é de 40 instâncias por região ([Quotas do Amazon RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_Limits.html)). O `InstanceQuotaExceeded` é o erro que um `CreateDBInstance` devolve quando passaria da cota ([CreateDBInstance](https://docs.aws.amazon.com/AmazonRDS/latest/APIReference/API_CreateDBInstance.html));
  - a documentação não diz quantas instâncias o free plan permite. O fato concreto é o erro acima, na terceira instância.
- **Parar instâncias não resolve:** uma instância parada continua contando no limite, e a AWS a religa sozinha depois de 7 dias.
- **A regra do projeto continua valendo:** nenhum serviço acessa o banco de outro, e a comunicação entre eles é só por eventos SQS ([ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md) e [ADR-028](ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md)).

**Decisão**:

1. **Uma instância para os quatro serviços**: a `techchallenge-oficina-postgres`, do [DB/infra](../../DB/infra/rds.tf).
   - PostgreSQL 17, `db.t3.micro`, Single-AZ, em subnets privadas.
   - A versão fica fixada em 17, a mesma do `docker-compose` de cada repositório.
   - Os repositórios OS-SERVICE, BILLING e EXECUTION não criam mais RDS nem security group. O `DB/infra` de cada um cria só a tabela DynamoDB e a política IAM dela.
2. **Um banco e um usuário por serviço**:

   | Serviço | Banco | Usuário Postgres (dono do banco) | Parâmetros no SSM |
   |---|---|---|---|
   | Management | `oficina` | `management` | `/techchallenge-oficina/rds/management/*` |
   | OS Service | `oficina_os` | `os_service` | `/techchallenge-oficina/rds/os-service/*` |
   | Billing | `oficina_billing` | `billing` | `/techchallenge-oficina/rds/billing/*` |
   | Execução e Produção | `oficina_execution` | `execution` | `/techchallenge-oficina/rds/execution/*` |

   - Os nomes dos bancos não mudam. O da Management é o banco inicial da instância, o mesmo que a Lambda do repo LAMBDA lê.
   - O mapa fica no [locals.tf](../../DB/infra/locals.tf) (`local.bancos`), com as mesmas chaves do SQS/infra.
3. **Senhas no SSM**:
   - **Geração:** o Terraform gera a senha de cada usuário (`random_password`, 32 caracteres, só letras e números).
   - **Publicação:** no caminho de cada serviço, ficam `database`, `username`, `password` e `connection-string` ([bancos-dos-servicos.tf](../../DB/infra/bancos-dos-servicos.tf)).
   - **Leitura:** o `_k8s-apply.yml` de cada repositório lê só a `connection-string` do próprio serviço e a grava no Secret do namespace dele. A `password` é lida só pelo Job do item 4.
   - É o mesmo modelo das chaves do SQS ([SQS/infra/ssm.tf](../../SQS/infra/ssm.tf)).
4. **Job `oficina-db-init`** ([DB/init](../../DB/init/job.yml)):
   - **Por que no cluster:** o RDS fica em subnets privadas e o runner do GitHub não alcança o Postgres.
   - **Quando roda:** o `_k8s-apply.yml` deste monorepo aplica o Job antes dos manifests, em todo K8s Apply (Bootstrap, Deploy e manual).
   - **O que faz:** roda o `psql` com o usuário master e executa o [criar-banco.sql](../../DB/init/criar-banco.sql) uma vez por serviço. O script:
     - cria o usuário só com `LOGIN` (sem `SUPERUSER`, `CREATEDB` e `CREATEROLE`) e com `CONNECTION LIMIT 20`;
     - cria o banco com o usuário como dono e passa para ele o schema `public`;
     - revoga o acesso padrão de `PUBLIC` ao banco, para que só o dono conecte;
     - passa para o usuário as tabelas do banco que ainda são do master. Só há tabelas assim num ambiente de antes desta ADR, em que as migrations da Management rodavam com o master; com elas vão os índices e as sequences;
     - pode rodar de novo sem efeito colateral, reaplica a senha se o Terraform gerar outra e não imprime senhas.
   - **O master como membro:** no RDS o master não é superusuário e só cria banco com `OWNER` de um papel do qual é membro. Por isso ele precisa ser membro de cada usuário.
5. **Conexões**:
   - A `connection-string` publicada limita o pool a 5 conexões por pod (`Maximum Pool Size=5`).
   - Com até 3 pods por serviço (2 do HPA e 1 durante o rollout), o pior caso é de 60 conexões.
   - Fica abaixo do limite padrão da `db.t3.micro`, da ordem de 80 conexões, calculado pela memória da instância, e sobra espaço para a Lambda e o Job.
6. **Nada muda no código**:
   - As APIs continuam lendo `DatabaseSettings__ConnectionString` e aplicando as migrations no startup ([ADR-009](ADR-009-Migracoes-Automaticas-no-Startup.md)). Como o banco já existe e o usuário é o dono, o `Migrate()` só cria as tabelas.
   - O ambiente local também não muda: cada repositório tem o próprio Postgres no `docker-compose`.

**O limite do free plan e a saída**:

```mermaid
flowchart LR
    subgraph antes["Antes: uma instância RDS por serviço"]
        direction TB
        i1[("Management<br/>techchallenge-oficina-postgres")]
        i2[("OS Service<br/>techchallenge-oficina-os-postgres")]
        i3[("Execução e Produção<br/>recusada: InstanceQuotaExceeded")]
        i4[("Billing<br/>seria a 4ª instância")]
    end
    subgraph agora["Agora: uma instância db.t3.micro do free plan, um banco por serviço"]
        direction TB
        b1[("oficina")]
        b2[("oficina_os")]
        b3[("oficina_billing")]
        b4[("oficina_execution")]
    end
    antes ==>|"ADR-030"| agora
    classDef recusada stroke-dasharray: 5 5
    class i3,i4 recusada
```

**Quem acessa o quê**:

```mermaid
flowchart LR
    subgraph eks["EKS: um namespace por serviço"]
        direction TB
        M["Management API<br/>ns oficina"]
        O["OS Service API<br/>ns os-service"]
        B["Billing API<br/>ns billing"]
        X["Execução e Produção API<br/>ns execution"]
    end
    subgraph rds["techchallenge-oficina-postgres: PostgreSQL 17, db.t3.micro, Single-AZ"]
        direction TB
        DM[("oficina<br/>dono: management")]
        DO[("oficina_os<br/>dono: os_service")]
        DBI[("oficina_billing<br/>dono: billing")]
        DX[("oficina_execution<br/>dono: execution")]
    end
    SQS[["SQS FIFO: só eventos"]]
    L["Lambda de autenticação<br/>usuário master"]
    M -->|management| DM
    O -->|os_service| DO
    B -->|billing| DBI
    X -->|execution| DX
    O -.-x|"permission denied"| DBI
    L -->|"só lê clientes"| DM
    M <-.-> SQS
    O <-.-> SQS
    B <-.-> SQS
    X <-.-> SQS
```

Como ler o diagrama:
- cada seta sólida usa a credencial do caminho SSM do próprio serviço;
- a seta com X é um exemplo; o mesmo vale para qualquer par serviço × banco de outro serviço;
- entre os serviços, só passam eventos SQS.

**Por que o isolamento entre os serviços continua**:
1. **Cada banco tem um dono, e só ele conecta.**
   - O usuário de um serviço não tem permissão em nenhum outro banco: o Postgres recusa a conexão com `permission denied for database`. A regra é imposta pelo banco, não por convenção.
   - O usuário só tem `LOGIN`. Não cria bancos, não cria usuários e não é superusuário.
2. **Cada serviço só tem a própria credencial.**
   - A senha é publicada só no caminho SSM do serviço.
   - O pipeline de cada repositório lê só o próprio caminho, e cada pod recebe só a própria connection string, no Secret do próprio namespace.
3. **Não há consulta entre bancos.**
   - No PostgreSQL, uma conexão só enxerga o banco em que está. Consultar outro banco exigiria extensões como `dblink` ou `postgres_fdw`, que não são instaladas.
   - As tabelas, as migrations e o `__EFMigrationsHistory` de cada serviço ficam no banco dele.
4. **Um serviço não esgota a instância dos outros.** O `CONNECTION LIMIT 20` por usuário e o pool de 5 por pod limitam o que cada serviço pode abrir.
5. **A integração continua só por eventos.** Nenhum serviço consulta dados de outro: quem precisa de um dado recebe um evento SQS e guarda uma cópia no próprio banco ([ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md) e [ADR-028](ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md)).
6. **É o padrão Database per service.**
   - O padrão exige que os dados de cada serviço sejam privados dele, não que cada serviço tenha um servidor ([microservices.io: Database per service](https://microservices.io/patterns/data/database-per-service.html)).
   - O próprio padrão lista três formas de garantir isso: tabelas privadas, um schema por serviço e um servidor por serviço.
   - Aqui são bancos separados, com usuários distintos e o acesso negado pelo Postgres. É um isolamento mais forte que um schema por serviço num banco só.

**Verificado localmente**, num PostgreSQL 17 com um master sem superusuário, como o do RDS:
- o script roda duas vezes seguidas sem erro;
- cada usuário cria tabelas no próprio banco;
- as 12 combinações de usuário com o banco de outro serviço recebem `permission denied for database`;
- o master lê a tabela `clientes` criada pelo usuário `management`, que é o caso da Lambda;
- as migrations do OS Service rodam com o usuário `os_service`;
- num banco `oficina` de antes desta ADR, com as tabelas criadas pelo master, o Job passa tabelas, índices e sequences para o `management`. Depois disso, o `management` usa o `__EFMigrationsHistory`, insere com a identity e altera tabelas, e o master continua lendo `clientes`.

**Motivos**:
1. **Cabe no free plan**: uma instância micro em vez de quatro.
2. **Isolamento imposto pelo banco**: um usuário dono por banco, o acesso negado aos outros e uma credencial própria por serviço.
3. **Pouca mudança**:
   - nenhuma linha de código muda;
   - os serviços continuam lendo a connection string do Secret, que agora vem do SSM, como as chaves do SQS.
4. **Volta fácil**: com o plano pago, um serviço volta a ter instância própria mudando só o Terraform e o parâmetro SSM. O serviço não muda.

**Consequências**:
- ✅ O ambiente inteiro cabe no free plan, com uma instância RDS em vez de quatro. Fora do free plan, o custo também cai.
- ✅ Cada serviço continua com o próprio banco, o próprio usuário e a própria credencial. O contrato de dados entre os serviços não muda.
- ✅ A Lambda de autenticação (repo LAMBDA) não muda: a instância, o banco `oficina` e o usuário master continuam os mesmos.
- ⚠ **Ponto único de falha e recursos divididos**:
  - CPU, memória, disco (20 GB), conexões, disponibilidade e janela de manutenção são os mesmos para os quatro serviços;
  - se a instância cair, os quatro perdem o banco ao mesmo tempo, e o `/health/ready` de todos fica vermelho no Datadog.
- ⚠ **Destroy**:
  - o Destroy deste monorepo apaga a instância com os bancos dos quatro serviços. Por isso ele exige antes o Destroy dos outros repositórios;
  - o Destroy de um serviço não apaga mais o banco dele. Os dados ficam na instância até o Destroy deste monorepo.
- ⚠ **O usuário master é membro dos usuários dos serviços**, porque o RDS exige isso para criar os bancos com dono. O master fica só com o Job e com a Lambda, que é do contexto da Management e lê só a tabela `clientes`. Nenhum pod de serviço usa o master.
- ⚠ **O catálogo da instância é compartilhado**:
  - um usuário vê os nomes dos bancos, dos usuários e das sessões dos outros, mas não os dados;
  - ele também conecta no banco de manutenção `postgres`, que fica vazio e onde não consegue criar objetos.
- ⚠ **As senhas ficam no state do `DB/infra`** (bucket S3 criptografado), como as chaves do SQS e a senha master.
- ⚠ **Os bancos dependem do K8s Apply deste monorepo**:
  - o Job só roda nele;
  - se o Terraform gerar uma senha nova, o Job a aplica no próximo K8s Apply daqui, e o serviço afetado precisa rodar o próprio K8s Apply para receber a connection string nova.

**Quando revisitar**:
- com a conta no plano pago ou com carga real. Uma instância por serviço volta mudando só o Terraform e o parâmetro SSM `connection-string`, porque o serviço já lê a connection string de lá;
- se um serviço precisar de outra versão do PostgreSQL, de outro tamanho de instância ou de outra janela de manutenção.

**Alternativas Rejeitadas**:
- Uma instância por serviço, como antes:
  - rejeitada porque o free plan recusa a terceira instância (`InstanceQuotaExceeded`).
- Mudar a conta para o plano pago:
  - rejeitada pelo custo: o projeto é acadêmico e roda no free plan.
- Parar as instâncias que não estão em uso:
  - rejeitada porque uma instância parada continua contando no limite, e a AWS a religa depois de 7 dias.
- Subir um serviço por vez:
  - rejeitada porque a saga precisa dos quatro serviços de pé ([ADR-028](ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md)).
- O mesmo usuário master para todos os serviços:
  - rejeitada porque o isolamento ficaria só na connection string: qualquer serviço conseguiria abrir o banco de outro.
- Um schema por serviço num banco só:
  - rejeitada porque o isolamento é menor (o mesmo banco, com permissões por schema) e mudaria os nomes dos bancos e as migrations.
- Criar os bancos e os usuários com o provider `postgresql` do Terraform:
  - rejeitada porque o RDS fica em subnets privadas, e o runner do GitHub não alcança o Postgres.
- Guardar as senhas no AWS Secrets Manager:
  - rejeitada pelo custo, como na [ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md). O SSM Parameter Store, no tier Standard, não é cobrado.

**Relacionados**:
- [ADR-017](ADR-017-PostgreSQL-no-Amazon-RDS-e-Modelo-de-Dados.md): o PostgreSQL no RDS.
- [ADR-019](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-019-OS-Service-Microsservico-com-Banco-Proprio.md), [ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md) e [ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md): o banco próprio de cada serviço.
- [ADR-009](ADR-009-Migracoes-Automaticas-no-Startup.md): as migrations no startup.
- [ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md) e [ADR-028](ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md): a comunicação só por eventos.
- [RFC-001](../rfc/RFC-001-Escolha-da-Nuvem.md) e [RFC-002](../rfc/RFC-002-Escolha-do-Banco-de-Dados.md).
- O passo a passo do banco está no [DB/README.md](../../DB/README.md).
