# Compensações e falhas da saga

Numa saga, não há *rollback* entre os bancos: cada serviço já gravou a sua parte quando o próximo passo falha. Este documento reúne o que acontece em cada tipo de falha: quando há compensação automática, quando há um caminho alternativo de negócio e quando o caso fica para tratamento manual. Também explica a idempotência, as novas tentativas, a DLQ e o que acontece quando uma publicação se perde.

Visão geral e as sagas: [visao-geral-saga.md](./visao-geral-saga.md). O contrato das filas e da DLQ está na [ADR-020](../adr/ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md).

## 1. Quando um passo não pode seguir

```mermaid
flowchart TD
  A["Um passo da saga nao pode seguir"] --> B{"Onde?"}
  B -->|validacao na Management| C["OrdemServicoRejeitada<br/>OS Cancelada (compensacao)"]
  B -->|cliente recusa o orcamento| D["OrcamentoRecusado<br/>OS Finalizada (caminho alternativo)"]
  B -->|Mercado Pago recusa o pagamento| E["Pagamento Recusado<br/>o cliente pode pagar de novo"]
  B -->|falta estoque no debito| F["os.falha estoque_debito<br/>tratamento manual"]
  B -->|erro ao consumir um evento| G["Nova tentativa<br/>DLQ depois de 5 recebimentos"]
```

| Situação | O que acontece | Tipo |
|---|---|---|
| Cadastro inexistente ou regra violada na validação (abertura ou atualização) | A Management publica `OrdemServicoRejeitada`; o OS Service cancela a OS (`Cancelada`, 8) e guarda o motivo; o Billing apaga a referência | **Compensação automática** (a única da saga) |
| Cliente recusa o orçamento | O Billing publica `OrcamentoRecusado`; o OS Service leva a OS para `Finalizada` (5), e o veículo é entregue normalmente | **Caminho alternativo** de negócio |
| Mercado Pago recusa o pagamento | O pagamento fica `Recusado`, o orçamento continua `AguardandoPagamento`, e o cliente pode tentar de novo (ou o `aprovar` cria uma nova cobrança) | Sem evento: a saga espera |
| Falta estoque (ou um insumo não existe mais) no débito do `PagamentoAprovado` | Nada é debitado (a transação é desfeita), sai o log `os.falha` com a etapa `estoque_debito`, e o evento é ignorado | **Tratamento manual**: o pagamento já foi aprovado, e não há estorno automático |
| Pagamento aprovado depois de o orçamento ser recusado ou a OS excluída | O Billing grava o pagamento como `Aprovado`, mas não publica `PagamentoAprovado` (sai um aviso no log) | **Tratamento manual** (estorno fora do sistema) |
| OS excluída depois do pagamento ou do débito do estoque | Os outros serviços apagam as cópias; o estoque não volta, e o pagamento não é estornado | **Tratamento manual** |
| Erro ao consumir um evento (exceção, banco fora do ar) | A mensagem volta para a fila e é tentada de novo; depois de 5 recebimentos, vai para a DLQ | **Nova tentativa automática** e, na DLQ, manual |

## 2. Idempotência

A fila entrega cada mensagem **pelo menos uma vez**, e uma nova tentativa pode repetir um evento. Não há tabela de eventos já processados: cada serviço decide pelo estado que já tem. Um evento repetido, fora de ordem ou de uma OS desconhecida é **ignorado**, e a mensagem sai da fila (log `evento.ignorado`).

| Serviço | Como trata um evento repetido |
|---|---|
| OS Service | A regra de transição recusa (por exemplo, `PagamentoAprovado` com a OS já `EmExecucao`), e o evento é ignorado. O histórico da saga registra o evento como `Ignorado`, com o motivo ([ADR-026](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-026-Historico-da-Saga-no-DynamoDB.md)) |
| Management | `PagamentoAprovado` de OS já debitada (marca `estoque_debitado`) ou desconhecida: ignorado. `OrdemServicoStatusAlterado` com o mesmo status: ignorado. `OrdemServicoAberta` ou `OrdemServicoAtualizada` repetido: valida de novo e publica de novo, e os outros tratam a repetição |
| Billing | `OrdemServicoValidada` repetido: sobrescreve os dados (mesmo resultado). `OrdemServicoStatusAlterado` com o mesmo status: ignorado. O `PagamentoAprovado` é publicado uma vez só por cobrança aprovada |
| Execução e Produção | `OrdemServicoValidada` repetido: atualiza os dados sem mudar a etapa. `OrdemServicoStatusAlterado` com o mesmo status: ignorado. OS já removida: ignorada |

## 3. Falha ao consumir um evento

- **Nova tentativa:** se o tratamento lança uma exceção (banco fora do ar, dados inválidos no evento), a mensagem não é apagada e volta para a fila depois do *visibility timeout* (60 s na AWS; 30 s no ElasticMQ local).
- **O lote para:** o consumidor processa as mensagens em sequência e, na primeira falha, deixa o resto do lote para a próxima leitura. Assim, um evento de uma OS não passa na frente de outro anterior da mesma OS.
- **DLQ:** depois de 5 recebimentos sem sucesso, a mensagem vai para a DLQ da fila (`-dlq.fifo`), que a guarda por 14 dias. Não há reprocessamento automático da DLQ: o caso é analisado e reenviado manualmente.
- **Mensagem que sempre falha** (por exemplo, um envelope malformado): segura os eventos daquela OS na fila por cerca de 5 minutos (5 × 60 s), até ir para a DLQ.

## 4. Falha ao publicar depois de gravar

Cada serviço grava no próprio banco e só depois publica o evento. Não há *transactional outbox*: se o SQS falhar entre as duas coisas, a mudança fica gravada, e o evento pode não sair. O publicador envia o evento para uma fila de destino de cada vez e para na primeira falha: as filas anteriores já receberam o evento, e as seguintes não. O log é o `integracao.falha` (`sqs`, `publicacao`), com a fila que falhou.

| Evento | Onde é publicado | Se a publicação falhar | Como se recupera |
|---|---|---|---|
| `OrdemServicoValidada` ou `OrdemServicoRejeitada` | Management, ao consumir a abertura ou a atualização | A mensagem volta para a fila | **Automático:** a nova tentativa valida de novo e publica de novo |
| `DiagnosticoIniciado` ou `ExecucaoFinalizada` | Execução e Produção, nas ações do mecânico | A rota responde 500, e a data fica gravada | **Repetir a ação:** enquanto o OS Service não confirma, a repetição publica de novo |
| `OrcamentoGerado` | Billing, no `gerar` | A rota responde 500, e o orçamento fica `Gerado` | **Repetir o `gerar`:** ele gera de novo e publica de novo |
| `OrdemServicoAtualizada` | OS Service, no `PUT` | A rota responde 500, e os dados ficam gravados | **Repetir o `PUT`:** com a OS ainda `Recebida`, ele publica de novo |
| `OrcamentoRecusado` | Billing, no `recusar` | A rota responde 500, e o orçamento fica `Recusado` | **Manual:** repetir responde 400 |
| `PagamentoAprovado` | Billing, no `verificar` ou no webhook | O pagamento fica `Aprovado`; o `verificar` responde 500, e o webhook, 200 | **Manual:** o `verificar` e o webhook veem o pagamento já aprovado e não publicam de novo |
| `OrdemServicoStatusAlterado` | OS Service, ao consumir um evento | A mensagem volta para a fila, mas a mudança de status já foi gravada | **Manual:** na nova entrega, a transição já aplicada é ignorada, e o `OrdemServicoStatusAlterado` não sai de novo |
| `OrdemServicoAberta`, `OrdemServicoExcluida` e o `OrdemServicoStatusAlterado` da entrega | OS Service, nas rotas | A rota responde 500, e a mudança fica gravada | **Manual:** repetir cria outra OS (abertura), responde 404 (exclusão) ou 400 (entrega) |

- **Republicação:** quando um evento é publicado de novo, ele ganha um novo id de envelope, e as filas que já o tinham recebido o recebem de novo. A idempotência (seção 2) trata a repetição.
- **Risco aceito:** a [ADR-020](../adr/ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md) aceita esse risco para manter a solução simples. A evolução prevista é o *transactional outbox*: gravar o evento numa tabela, na mesma transação da mudança, e publicá-lo depois, com novas tentativas.

## 5. Falhas nas integrações externas

| Integração | Onde | Se falhar |
|---|---|---|
| DynamoDB (históricos) | Os quatro serviços | A gravação é *best-effort*: sai o `integracao.falha` (Warning, `dynamodb`), e a saga segue. Só a consulta do histórico responde 500 |
| Resend (e-mail de status) | Management, ao consumir o `OrdemServicoStatusAlterado` | Sai o `integracao.falha` (Warning, `resend`), e o evento é processado do mesmo jeito |
| Resend (e-mail do orçamento) | Billing, no `enviar` | A rota responde 500; o orçamento não muda |
| Mercado Pago | Billing, no `aprovar`, no `verificar` e no webhook | `aprovar` responde 500 antes de gravar (basta repetir); `verificar` responde 500 (basta repetir); o webhook responde 200 e registra o erro no log |

## 6. Ordem dos eventos

- **Dentro de uma fila, por OS:** o `MessageGroupId` é o id da OS, então a fila FIFO entrega os eventos de uma OS na ordem em que foram publicados.
- **Entre publicadores, não há ordem:** um `OrdemServicoStatusAlterado` (do OS Service) pode chegar ao Billing antes do `OrdemServicoValidada` (da Management). Por isso o Billing e o Execução e Produção criam uma referência parcial, só com o status, e a completam quando o outro evento chega.
- **Evento atrasado:** um evento que chega depois de a OS ter avançado é ignorado pela regra de transição (por exemplo, um `DiagnosticoIniciado` depois do `OrcamentoGerado`).
- **Datas:** o histórico de status do OS Service usa a hora em que o evento foi processado, não a hora em que foi publicado (`ocorridoEm` do envelope).

## 7. Riscos aceitos e evoluções

| Risco | Situação hoje | Evolução |
|---|---|---|
| Evento perdido entre a gravação e a publicação | Recuperado em alguns casos (seção 4); nos outros, tratamento manual | *Transactional outbox* |
| Evento repetido | Tratado pelo estado de cada serviço | Tabela de eventos já processados (por id do envelope) |
| Mensagem na DLQ | Analisada e reenviada manualmente | Reprocessamento da DLQ (*redrive*) com alerta |
| Pagamento sem estoque ou depois da recusa | Log (`os.falha` ou aviso) e tratamento manual | Estorno automático, como uma nova compensação |
| Sem um lugar único com o estado da saga | Logs e históricos por serviço ([08-rastreabilidade.md](./08-rastreabilidade.md)) | Rastreamento distribuído (*tracing*) entre os serviços |
