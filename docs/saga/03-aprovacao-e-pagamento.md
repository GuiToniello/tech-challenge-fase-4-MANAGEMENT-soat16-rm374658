# Saga 3: aprovação e pagamento

Com a OS `AguardandoAprovacao`, o cliente decide. Se aprova, o Billing cria a cobrança no Mercado Pago, e a OS só entra em execução quando o pagamento é aprovado: o `PagamentoAprovado` leva a OS para `EmExecucao` no OS Service e faz a Management debitar o estoque. Se o cliente recusa, o `OrcamentoRecusado` leva a OS para `Finalizada`, sem execução.

Visão geral e as outras sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Passos

| Passo | Serviço | Transação local | Evento publicado |
|---|---|---|---|
| T1 | Billing | `aprovar`: cria a cobrança no Mercado Pago (link do Checkout Pro), grava o pagamento como `Pendente` e o orçamento como `AguardandoPagamento` | — |
| T2 | Billing | Confere o pagamento (webhook do Mercado Pago ou `verificar`) e, aprovado, grava o pagamento e o orçamento como `Aprovado` | `PagamentoAprovado` |
| T3 | OS Service | Leva a OS de `AguardandoAprovacao` para `EmExecucao` (4) | `OrdemServicoStatusAlterado` (de 3 para 4) |
| T4 | Management | Debita o estoque dos insumos dos serviços da OS, uma vez por OS, numa transação, e registra cada movimentação no DynamoDB | — |
| T5 | Execução e Produção | Ao receber o status `EmExecucao`, coloca a OS na fila de execução | — |
| Alternativo | Billing → OS Service | `recusar`: grava o orçamento como `Recusado`; o OS Service leva a OS para `Finalizada` (5) | `OrcamentoRecusado` e, no OS Service, `OrdemServicoStatusAlterado` (de 3 para 5) |

## 2. Aprovação e pagamento aprovado

O webhook do Mercado Pago passa pelo API Gateway, mas sem o Lambda authorizer (o Mercado Pago não envia o JWT).

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant BIL as Billing
  participant MP as Mercado Pago
  participant FilaOS as Fila do OS Service
  participant OS as OS Service
  participant FilaM as Fila da Management
  participant API as Management
  participant FilaE as Fila do Execucao e Producao
  participant EXE as Execucao e Producao

  Usuario->>BIL: POST /billing/api/orcamentos/{id}/aprovar
  BIL->>MP: Cria a cobranca (Checkout Pro)
  MP-->>BIL: Link de pagamento
  BIL->>BIL: T1 - pagamento Pendente, orcamento AguardandoPagamento
  BIL-->>Usuario: 200 com o orcamento e o link de pagamento
  Usuario->>MP: Paga pelo link
  alt Webhook
    MP->>BIL: POST /billing/api/pagamentos/notificacoes
  else Consulta
    Usuario->>BIL: POST /billing/api/pagamentos/{id}/verificar
  end
  BIL->>MP: Consulta o pagamento
  MP-->>BIL: Aprovado
  BIL->>BIL: T2 - pagamento e orcamento Aprovado
  BIL->>FilaOS: Publica PagamentoAprovado
  BIL->>FilaM: Publica PagamentoAprovado
  FilaOS->>OS: Entrega PagamentoAprovado
  OS->>OS: T3 - OS de AguardandoAprovacao para EmExecucao
  OS->>FilaE: Publica OrdemServicoStatusAlterado de 3 para 4
  FilaE->>EXE: Entrega OrdemServicoStatusAlterado
  EXE->>EXE: T5 - a OS entra na fila de execucao
  FilaM->>API: Entrega PagamentoAprovado
  API->>API: T4 - debita o estoque uma vez por OS<br/>e registra as movimentacoes no DynamoDB
  OS->>FilaM: Publica OrdemServicoStatusAlterado de 3 para 4
  FilaM->>API: Entrega OrdemServicoStatusAlterado
  API->>API: Atualiza o status da referencia e, se ligado, envia o e-mail
  Note over BIL,EXE: O OrdemServicoStatusAlterado tambem vai para o Billing, que atualiza a referencia da OS
```

### 2.1. No Billing

- **`aprovar`:** exige o orçamento `Gerado` ou `AguardandoPagamento`, com valor maior que zero, e a cópia do status da OS em `Recebida`, `EmDiagnostico` ou `AguardandoAprovacao`. Se já existe uma cobrança `Pendente`, devolve a mesma (sem criar outra). Uma falha no Mercado Pago responde 500 antes de gravar qualquer coisa, então basta repetir.
- **Modo simulado:** sem o *access token* do Mercado Pago, o Billing simula a cobrança (link `https://simulado.mercadopago.local/...`), e o `verificar` aprova o pagamento na primeira chamada ([ADR-022](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-022-Pagamentos-com-Mercado-Pago.md)).
- **Como o Billing fica sabendo do pagamento:**
  - **Webhook** (`POST /billing/api/pagamentos/notificacoes`): é público e sempre responde 200. O Billing não confia no conteúdo da notificação: consulta o pagamento no Mercado Pago pelo id.
  - **`verificar`** (`POST /billing/api/pagamentos/{id}/verificar`): consulta o último pagamento da OS no Mercado Pago (pela `external_reference`, que é o id da OS).
- **Resultado da consulta:** `approved` ou `authorized` → `Aprovado`; `rejected`, `cancelled`, `refunded` ou `charged_back` → `Recusado`; o resto → `Pendente`.
- **`PagamentoAprovado` sai uma vez só:** só quando o orçamento estava `AguardandoPagamento`. Depois disso, o `verificar` e o webhook veem o pagamento já `Aprovado` e não publicam de novo.

### 2.2. No OS Service

O `PagamentoAprovado` só é aceito com a OS `AguardandoAprovacao`: ela vai para `EmExecucao` (4), e o OS Service publica `OrdemServicoStatusAlterado`. Em outro status, o evento é ignorado (por exemplo, um `PagamentoAprovado` repetido com a OS já `EmExecucao`).

### 2.3. Na Management: débito do estoque

- **Uma vez por OS:** se a Management não conhece a OS ou já debitou o estoque dela (marca `estoque_debitado` na referência), o evento é ignorado.
- **Numa transação:** a Management confere todos os insumos antes do primeiro débito, debita cada um e marca a referência como debitada, tudo numa transação do PostgreSQL. Ou debita tudo, ou nada.
- **Sem estoque:** se faltar estoque ou um insumo não existir mais, nada é debitado, sai o log `os.falha` (etapa `estoque_debito`), e o evento é ignorado. Não há nova tentativa nem compensação, porque o pagamento já foi aprovado: o caso fica para tratamento manual ([ADR-012](../adr/ADR-012-Controle-de-Estoque-de-Insumos.md)).
- **Histórico:** depois do commit, cada insumo debitado ganha um item `DebitoOrdemServico` no histórico de movimentações de estoque, no DynamoDB ([ADR-027](../adr/ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md)).
- A Management não publica nada em resposta ao `PagamentoAprovado`.

### 2.4. No Execução e Produção

O Execução e Produção não consome o `PagamentoAprovado`: ele só fica sabendo do pagamento pelo `OrdemServicoStatusAlterado` com `EmExecucao` (4). Na primeira vez que a cópia do status vira `EmExecucao`, ele grava a data de entrada na fila de execução e registra o `EntrouNaFila` na linha do tempo da produção. A OS aparece na fila como `AguardandoExecucao` (saga 4).

## 3. Recusa do orçamento

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant BIL as Billing
  participant FilaOS as Fila do OS Service
  participant OS as OS Service
  participant FilaE as Fila do Execucao e Producao
  participant EXE as Execucao e Producao

  Usuario->>BIL: POST /billing/api/orcamentos/{id}/recusar
  BIL->>BIL: Orcamento Recusado
  BIL->>FilaOS: Publica OrcamentoRecusado
  Note over BIL,FilaOS: O mesmo evento vai para a fila da Management, que o ignora
  BIL-->>Usuario: 200 com o orcamento
  FilaOS->>OS: Entrega OrcamentoRecusado
  OS->>OS: OS de AguardandoAprovacao para Finalizada, sem execucao
  OS->>FilaE: Publica OrdemServicoStatusAlterado de 3 para 5
  FilaE->>EXE: Entrega OrdemServicoStatusAlterado
  EXE->>EXE: A OS sai da producao
  Note over Usuario,EXE: O veiculo e devolvido pela entrega (POST /os/api/ordens-servico/{id}/entregar), como na saga 4
```

- **Regras do `recusar`:** o orçamento precisa estar `Gerado` ou `AguardandoPagamento` (400 "Somente orcamento gerado ou aguardando pagamento pode ser recusado.") e a cópia do status da OS em `Recebida`, `EmDiagnostico` ou `AguardandoAprovacao`.
- **No OS Service:** o `OrcamentoRecusado` só é aceito com a OS `AguardandoAprovacao`, que vai para `Finalizada` (5). A OS não passa por `EmExecucao` e fica fora da média do tempo de execução nos indicadores.
- **Não é compensação:** a recusa é um resultado de negócio previsto, e a OS segue o fechamento normal (entrega).
- **Cobrança pendente:** recusar não cancela a cobrança no Mercado Pago. Se o cliente pagar depois da recusa, o Billing grava o pagamento como `Aprovado`, mas **não publica** `PagamentoAprovado` (sai um aviso no log). Não há estorno automático: o caso fica para tratamento manual.

## 4. Estados do orçamento e do pagamento (Billing)

Esses estados são internos do Billing. O status da OS continua sendo só do OS Service.

```mermaid
stateDiagram-v2
  [*] --> Gerado: gerar
  note right of Gerado : gerar de novo troca os itens e o valor
  Gerado --> AguardandoPagamento: aprovar
  AguardandoPagamento --> Aprovado: pagamento aprovado
  Gerado --> Recusado: recusar
  AguardandoPagamento --> Recusado: recusar
  Aprovado --> [*]
  Recusado --> [*]
```

```mermaid
stateDiagram-v2
  [*] --> Pendente: aprovar o orcamento
  Pendente --> Aprovado: Mercado Pago aprovou
  Pendente --> Recusado: Mercado Pago recusou
  Recusado --> Aprovado: nova tentativa aprovada
  Aprovado --> [*]
```

- **Pagamento recusado no Mercado Pago:** o pagamento fica `Recusado`, e o orçamento continua `AguardandoPagamento`. O cliente pode tentar de novo no mesmo link, ou o `aprovar` cria uma nova cobrança. Nenhum evento é publicado.
- **Concorrência:** o status do orçamento e o do pagamento são *tokens* de concorrência no banco do Billing. Duas aprovações ao mesmo tempo não publicam o `PagamentoAprovado` duas vezes.

## 5. Eventos desta saga

| Evento | De → para | Dados |
|---|---|---|
| `PagamentoAprovado` | Billing → OS Service e Management | `ordemServicoId`, `pagamentoId`, `valor` |
| `OrcamentoRecusado` | Billing → OS Service (a Management recebe e ignora) | `ordemServicoId` |
| `OrdemServicoStatusAlterado` | OS Service → Management, Billing e Execução e Produção | `ordemServicoId`, `clienteId`, `statusAnterior`, `statusNovo` |

## 6. Pontos importantes

- **O pagamento não pode ser pulado:** a OS só vai para `EmExecucao` pelo `PagamentoAprovado`, e o Execução e Produção só deixa iniciar a execução com a OS `EmExecucao`.
- **O estoque é conferido duas vezes e debitado uma:** na validação, só para informar (saga 1), e no débito do `PagamentoAprovado`, que é o que vale. Entre as duas, o `gerar` usa o resultado da validação (`estoqueSuficiente`), e o `aprovar` não confere o estoque de novo.
- **Publicação perdida:** se o SQS falhar depois de o Billing gravar o pagamento como `Aprovado`, o `PagamentoAprovado` não é publicado de novo (o `verificar` e o webhook veem o pagamento já aprovado). O caso fica para tratamento manual. Veja [06-compensacoes-e-falhas.md](./06-compensacoes-e-falhas.md).

## 7. Como conferir

- **Pagamento:** `GET /billing/api/pagamentos/{id}` (último pagamento) e `GET /billing/api/pagamentos/{id}/historico` (histórico de pagamentos no DynamoDB: cobrança criada, notificações e resultados).
- **Status:** `GET /os/api/ordens-servico/{id}/acompanhamento` mostra `EmExecucao` e o histórico 1, 2, 3, 4.
- **Estoque:** `GET /management/api/insumos/{id}/movimentacoes` mostra o `DebitoOrdemServico` com o id da OS.
- **Collection do Postman do repo OS-SERVICE, pasta Saga:** passos 06 (aprovar), 07 (verificar o pagamento), 08 (`EmExecucao`), 09 (OS na fila de execução) e 20 (débito do estoque na Management).
