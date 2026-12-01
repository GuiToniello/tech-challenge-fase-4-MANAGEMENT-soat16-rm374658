# Saga 2: diagnóstico e orçamento

Depois da validação, a oficina diagnostica o veículo (opcional) e gera o orçamento. O diagnóstico começa no Execução e Produção, e o orçamento no Billing. Nenhum dos dois muda o status da OS: eles publicam o que fizeram, e o OS Service, dono do status, reage. No fim desta saga, a OS fica `AguardandoAprovacao` (3), com o valor do orçamento.

Visão geral e as outras sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Passos

| Passo | Serviço | Transação local | Evento publicado |
|---|---|---|---|
| T1 (opcional) | Execução e Produção | `iniciar-diagnostico`: grava a data de início do diagnóstico | `DiagnosticoIniciado` |
| T2 | OS Service | Leva a OS de `Recebida` para `EmDiagnostico` (2) | `OrdemServicoStatusAlterado` (de 1 para 2) |
| T3 | Billing | `gerar`: cria o orçamento com os serviços e os preços recebidos da Management | `OrcamentoGerado` |
| T4 | OS Service | Leva a OS para `AguardandoAprovacao` (3) e guarda o valor do orçamento | `OrdemServicoStatusAlterado` (de 2 ou 1 para 3) |
| — | Management, Billing e Execução e Produção | Atualizam a própria cópia do status ao receber cada `OrdemServicoStatusAlterado`. A Management avisa o cliente por e-mail no `EmDiagnostico`, se o e-mail de status estiver ligado | — |
| T5 (opcional) | Billing | `enviar`: manda o orçamento por e-mail ao cliente | — |

## 2. Diagnóstico

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant EXE as Execucao e Producao
  participant FilaOS as Fila do OS Service
  participant OS as OS Service
  participant FilaM as Fila da Management
  participant API as Management
  participant FilaE as Fila do Execucao e Producao

  Usuario->>EXE: POST /execution/api/execucoes/{id}/iniciar-diagnostico
  EXE->>EXE: T1 - grava o inicio do diagnostico (so com a OS Recebida)
  EXE->>FilaOS: Publica DiagnosticoIniciado
  EXE-->>Usuario: 200, etapa EmDiagnostico
  FilaOS->>OS: Entrega DiagnosticoIniciado
  OS->>OS: T2 - OS de Recebida para EmDiagnostico
  OS->>FilaM: Publica OrdemServicoStatusAlterado de 1 para 2
  OS->>FilaE: Publica OrdemServicoStatusAlterado de 1 para 2
  Note over OS,FilaE: O mesmo evento vai para a fila do Billing, que atualiza a referencia da OS
  FilaM->>API: Entrega OrdemServicoStatusAlterado
  API->>API: Atualiza o status da referencia e, se ligado, envia o e-mail
  FilaE->>EXE: Entrega OrdemServicoStatusAlterado
  EXE->>EXE: Atualiza a copia do status
```

Regras do `iniciar-diagnostico`, no Execução e Produção:
- **404** se o serviço não conhece a OS ("Execucao da ordem de servico nao encontrada."), por exemplo, antes de chegar o `OrdemServicoValidada`.
- **400** se a OS foi excluída, se a execução já foi finalizada ou se a cópia do status não é `Recebida` ("Somente ordem de servico recebida pode ter o diagnostico iniciado.").
- **Repetição:** enquanto o OS Service não confirma a mudança (a cópia do status continua `Recebida`), chamar de novo mantém a data da primeira vez e **publica o `DiagnosticoIniciado` de novo**. É assim que uma publicação perdida é recuperada ([ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md)).
- O log `execucao.diagnostico_iniciado` e a linha do tempo da produção, no DynamoDB, registram cada chamada, com a marca de repetição.

## 3. Orçamento

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant BIL as Billing
  participant FilaOS as Fila do OS Service
  participant OS as OS Service
  participant FilaM as Fila da Management
  participant API as Management
  participant Resend

  Usuario->>BIL: POST /billing/api/orcamentos/{id}/gerar
  BIL->>BIL: T3 - confere a validacao e o estoque informados pela Management<br/>e grava o orcamento, status Gerado
  BIL->>FilaOS: Publica OrcamentoGerado com o valor total
  Note over BIL,FilaM: O mesmo evento vai para a fila da Management, que o ignora
  BIL-->>Usuario: 200 com o orcamento
  FilaOS->>OS: Entrega OrcamentoGerado
  OS->>OS: T4 - OS em AguardandoAprovacao, com o valor
  OS->>FilaM: Publica OrdemServicoStatusAlterado para 3
  FilaM->>API: Entrega OrdemServicoStatusAlterado
  API->>API: Atualiza o status da referencia (sem e-mail no status 3)
  opt Enviar o orcamento ao cliente
    Usuario->>BIL: POST /billing/api/orcamentos/{id}/enviar
    BIL->>Resend: Envia o e-mail com o orcamento
    BIL-->>Usuario: 204
  end
```

Regras do `gerar`, no Billing, conferidas nesta ordem:

| # | Regra | Resposta quando falha |
|---|---|---|
| 1 | O Billing conhece a OS (recebeu algum evento dela) | 404 "Ordem de servico nao encontrada." |
| 2 | A cópia do status é `Recebida`, `EmDiagnostico` ou `AguardandoAprovacao` | 400 "Somente ordem de servico recebida, em diagnostico ou aguardando aprovacao pode ter orcamento gerado." |
| 3 | O `OrdemServicoValidada` já chegou | 400 "A ordem de servico ainda nao foi validada pela Management. Tente novamente em instantes." |
| 4 | `estoqueSuficiente` é `true` | 400 "Estoque insuficiente para gerar orcamento." |
| 5 | Se já existe orçamento, ele ainda está `Gerado` | 400 "Somente orcamento gerado pode ser gerado novamente." |

- **Itens e valor:** os itens vêm dos serviços e preços do `OrdemServicoValidada`, e o valor total é a soma deles.
- **Gerar de novo:** enquanto o orçamento está `Gerado`, `gerar` substitui os itens e o valor e publica um novo `OrcamentoGerado`. No OS Service, com a OS já `AguardandoAprovacao`, isso só troca o valor: não há mudança de status nem `OrdemServicoStatusAlterado`.
- **No OS Service:** o `OrcamentoGerado` é aceito com a OS em `Recebida`, `EmDiagnostico` ou `AguardandoAprovacao`, e o valor não pode ser negativo. Em outro status, o evento é ignorado.
- **Envio por e-mail (opcional):** `enviar` exige o e-mail do cliente (400 "O cliente da ordem de servico nao possui email cadastrado.") e o Resend configurado (400 "Servico de email nao esta configurado..."). O e-mail leva o link de pagamento se já houver uma cobrança pendente. Não publica evento.

## 4. Eventos desta saga

| Evento | De → para | Dados |
|---|---|---|
| `DiagnosticoIniciado` | Execução e Produção → OS Service | `ordemServicoId` |
| `OrcamentoGerado` | Billing → OS Service (a Management recebe e ignora) | `ordemServicoId`, `valorTotal` |
| `OrdemServicoStatusAlterado` | OS Service → Management, Billing e Execução e Produção | `ordemServicoId`, `clienteId`, `statusAnterior`, `statusNovo` |

## 5. Pontos importantes

- **O diagnóstico é opcional:** o Billing aceita gerar o orçamento com a OS ainda `Recebida`, e a OS vai direto de 1 para 3. Depois disso, o `iniciar-diagnostico` responde 400 (a cópia do status já não é `Recebida`), e um `DiagnosticoIniciado` atrasado é ignorado pelo OS Service.
- **O estoque não é reservado:** o `estoqueSuficiente` é de quando a OS foi validada. O estoque pode ser consumido por outras OS antes do pagamento, e o débito só acontece no `PagamentoAprovado` (saga 3).
- **Consistência eventual:** o `200` do `iniciar-diagnostico` e do `gerar` sai antes de o OS Service mudar o status. O acompanhamento mostra o novo status alguns segundos depois.
- **E-mail de status:** a Management avisa o cliente nos status `EmDiagnostico`, `EmExecucao`, `Finalizada` e `Entregue`, se o e-mail estiver ligado (vem desligado). No `AguardandoAprovacao`, quem manda o orçamento é o Billing, pelo `enviar`.

## 6. Como conferir

- **Status:** `GET /os/api/ordens-servico/{id}/acompanhamento` (status e `valorOrcamento`).
- **Orçamento:** `GET /billing/api/orcamentos/{id}`.
- **Linha do tempo da produção:** `GET /execution/api/execucoes/{id}/historico` mostra o `DiagnosticoIniciado`.
- **Collection do Postman do repo OS-SERVICE, pasta Saga:** passos 02 e 03 (diagnóstico) e 04 e 05 (orçamento e `AguardandoAprovacao`).
