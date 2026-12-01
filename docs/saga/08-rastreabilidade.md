# Rastreabilidade da saga

Na saga coreografada, não existe um lugar único com o estado de uma OS: cada serviço guarda a sua parte. Para seguir uma OS de ponta a ponta, junte as peças pelo **`OrdemServicoId`**, que aparece nos logs e nos históricos dos quatro serviços, e pelo **`EventoId`** (o id do envelope), que liga a publicação de um evento ao consumo dele em cada fila.

Visão geral e as sagas: [visao-geral-saga.md](./visao-geral-saga.md). O contrato de observabilidade está em [observabilidade.md](../observabilidade.md).

## 1. Onde procurar

```mermaid
flowchart LR
  ID(["OrdemServicoId"]) --> LOGS["Logs no Datadog<br/>evento.*, os.*, pagamento.*, execucao.*"]
  ID --> ACOMP["OS Service<br/>acompanhamento e historico de status"]
  ID --> SAGA["OS Service<br/>historico da saga, DynamoDB"]
  ID --> PAG["Billing<br/>orcamento e historico de pagamentos, DynamoDB"]
  ID --> PROD["Execucao e Producao<br/>linha do tempo da producao, DynamoDB"]
  INS(["InsumoId"]) --> EST["Management<br/>movimentacoes de estoque, DynamoDB"]
  EST -.->|o debito traz o OrdemServicoId| ID
```

| Serviço | Rota | O que mostra |
|---|---|---|
| OS Service | `GET /os/api/ordens-servico/{id}/acompanhamento` | Status, histórico de status (cada mudança, com a data), valor do orçamento e motivo do cancelamento. É o estado que vale |
| OS Service | `GET /os/api/ordens-servico/{id}/historico-saga` | Cada evento consumido pelo OS Service e o que ele fez: `Processado` (status antes e depois) ou `Ignorado` (com o motivo) ([ADR-026](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-026-Historico-da-Saga-no-DynamoDB.md)) |
| Billing | `GET /billing/api/orcamentos/{id}` e `GET /billing/api/pagamentos/{id}` | Orçamento e último pagamento da OS |
| Billing | `GET /billing/api/pagamentos/{id}/historico` | Cobrança criada, notificações do Mercado Pago e o resultado de cada verificação ([ADR-024](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-024-Historico-de-Pagamentos-no-DynamoDB.md)) |
| Execução e Produção | `GET /execution/api/execucoes/{id}` | Etapa na produção e as datas de cada passo |
| Execução e Produção | `GET /execution/api/execucoes/{id}/historico` | Linha do tempo da produção: diagnóstico, entrada na fila, início e fim da execução, com os tempos ([ADR-025](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-025-Linha-do-Tempo-da-Producao-no-DynamoDB.md)) |
| Management | `GET /management/api/insumos/{insumoId}/movimentacoes` | Movimentações de estoque de um insumo; o débito do `PagamentoAprovado` traz o id da OS ([ADR-027](../adr/ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md)) |

Os históricos no DynamoDB são complementares e descartáveis: a gravação é *best-effort*, e os itens expiram em 180 dias. O estado que vale fica sempre no PostgreSQL de cada serviço.

## 2. Logs da saga

Todos os serviços escrevem logs JSON (Serilog) com o `OrdemServicoId`, enviados ao Datadog ([ADR-014](../adr/ADR-014-Observabilidade-com-Datadog.md)).

| Log (EventId) | Serviço | Quando |
|---|---|---|
| `evento.publicado` (4001) | Os quatro | Um por fila de destino, com `Tipo`, `EventoId`, `OrdemServicoId` e `Fila` |
| `evento.consumido` (4002) | Os quatro | O evento foi tratado, e a mensagem saiu da fila |
| `evento.ignorado` (4003) | Os quatro | O evento foi ignorado (repetido, fora de ordem, OS desconhecida ou tipo que o serviço não trata), e a mensagem saiu da fila |
| `integracao.falha` (3001) | Os quatro | Falha de integração: `sqs` (`publicacao` ou `consumo`), `dynamodb`, `resend` ou `mercadopago` |
| `os.falha` (2001) | Os quatro | Falha de negócio, com a etapa: a rejeição na validação (Management), o `estoque_debito` (Management) e as ações recusadas pelas rotas (400 e 404) |
| `os.criada` (1001) | OS Service | OS aberta |
| `os.status_alterado` (1002) | OS Service | Toda mudança de status, com a etapa, o status anterior e o novo e o tempo no status anterior |
| `os.encerrada` (1003) | OS Service | OS entregue |
| `os.orcamento_gerado` (1004) e `os.orcamento_enviado` (1005) | Billing | Orçamento gerado (ou gerado de novo) e enviado por e-mail |
| `pagamento.criado` (5001), `pagamento.aprovado` (5002), `pagamento.recusado` (5003) e `pagamento.simulado` (5004) | Billing | Cobrança criada, pagamento aprovado ou recusado e modo simulado |
| `execucao.diagnostico_iniciado` (6001), `execucao.iniciada` (6002) e `execucao.finalizada` (6003) | Execução e Produção | Ações do mecânico, com a marca de repetição e os tempos |

Consultas úteis no Datadog:

| Para ver | Consulta |
|---|---|
| Tudo de uma OS, nos quatro serviços | `@OrdemServicoId:<id-da-os>` |
| Só os eventos da saga | `@evento:(evento.publicado OR evento.consumido OR evento.ignorado)` |
| Um evento, da publicação ao consumo em cada fila | `@EventoId:<id-do-envelope>` |
| As OS rejeitadas pela Management | `@Tipo:OrdemServicoRejeitada` |
| Falhas nas filas | `@Integracao:sqs` |

Os nomes dos campos e os níveis de cada log estão em [observabilidade.md](../observabilidade.md) e nos contratos de observabilidade do [OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/observabilidade.md), do [BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/observabilidade.md) e do [EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/observabilidade.md).

## 3. Teste ponta a ponta (Postman)

A saga completa é testada pela pasta **Saga** da [collection do Postman do repo OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/e2e/TechChallenge.Oficina.OsService.API.postman_collection.json). Ela exige as quatro APIs usando o mesmo *broker*, e os passos com espera aguardam o consumo do evento pela outra API.

| Passo | O que faz | Saga |
|---|---|---|
| 01 | Abre a OS (201, `Recebida`) | 1 |
| 02 e 03 | Inicia o diagnóstico no Execução e Produção e confere `EmDiagnostico` no OS Service | 2 |
| 04 e 05 | Gera o orçamento no Billing e confere `AguardandoAprovacao`, com o valor | 2 |
| 06 e 07 | Aprova o orçamento (link de pagamento) e verifica o pagamento | 3 |
| 08 e 09 | Confere `EmExecucao` (histórico 1, 2, 3, 4) e a OS na fila de execução | 3 e 4 |
| 10 a 12 | Inicia e finaliza a execução e confere `Finalizada` (histórico 1 a 5) | 4 |
| 13 | Confere a linha do tempo da produção, em ordem | 4 |
| 14 e 15 | Entrega a OS (`Entregue`) e consulta os indicadores | 4 |
| 16 e 17 | Abre uma OS com cliente inexistente e confere o cancelamento pela Management | 1 (compensação) |
| 18 | Confere o histórico da saga da OS: `DiagnosticoIniciado`, `OrcamentoGerado`, `PagamentoAprovado` e `ExecucaoFinalizada`, todos `Processado` | 1 a 4 |
| 19 | Confere o histórico da saga da OS cancelada: `OrdemServicoRejeitada`, de 1 para 8 | 1 (compensação) |
| 20 | Confere o débito do estoque na Management (`DebitoOrdemServico` com o id da OS) | 3 |

No modo simulado do Billing (sem o *access token* do Mercado Pago), o passo 07 aprova o pagamento. Com o Mercado Pago real, pague pelo link do passo 06 antes do passo 07.
