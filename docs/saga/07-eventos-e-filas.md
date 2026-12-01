# Eventos e filas da saga

Os quatro serviços conversam só por eventos em filas Amazon SQS FIFO, uma fila de entrada por serviço. Este documento reúne o envelope, as filas, quem publica em cada uma e o catálogo dos eventos da saga. As decisões por trás disso (filas, *fan-out*, DLQ, credenciais) estão na [ADR-020](../adr/ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md), e a infraestrutura das filas, no [SQS/README.md](../../SQS/README.md).

Visão geral e as sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Envelope

Todo evento vai num envelope JSON (camelCase), igual nos quatro serviços:

```json
{
  "id": "3f2b1c9e-8d7a-4e6f-9b5c-1a2b3c4d5e6f",
  "tipo": "PagamentoAprovado",
  "versao": 1,
  "ocorridoEm": "2026-12-01T12:00:00Z",
  "origem": "billing",
  "dados": {
    "ordemServicoId": "6c1d2e3f-4a5b-6c7d-8e9f-0a1b2c3d4e5f",
    "pagamentoId": "9a8b7c6d-5e4f-3a2b-1c0d-9e8f7a6b5c4d",
    "valor": 250.00
  }
}
```

| Campo | Conteúdo |
|---|---|
| `id` | Id do envelope, novo a cada publicação. É o `MessageDeduplicationId` do SQS |
| `tipo` | Nome do evento. Também vai como atributo da mensagem (`tipo`). O consumidor escolhe o tratamento por ele |
| `versao` | Versão do contrato (hoje, sempre 1) |
| `ocorridoEm` | Data e hora UTC da publicação |
| `origem` | Quem publicou: `management`, `os-service`, `billing` ou `execution` |
| `dados` | O conteúdo do evento (seção 4) |

Os contratos são *records* em `Features/Eventos/Contratos`, com uma cópia em cada repositório (não há biblioteca compartilhada).

## 2. Filas

| Fila | Consumida por | Recebe eventos de | DLQ |
|---|---|---|---|
| `techchallenge-oficina-management.fifo` | Management | OS Service e Billing | `techchallenge-oficina-management-dlq.fifo` |
| `techchallenge-oficina-os-service.fifo` | OS Service | Management, Billing e Execução e Produção | `techchallenge-oficina-os-service-dlq.fifo` |
| `techchallenge-oficina-billing.fifo` | Billing | Management e OS Service | `techchallenge-oficina-billing-dlq.fifo` |
| `techchallenge-oficina-execution.fifo` | Execução e Produção | Management e OS Service | `techchallenge-oficina-execution-dlq.fifo` |

Configuração (Terraform em [SQS/infra](../../SQS/README.md), neste monorepo):
- **FIFO**, com `MessageGroupId` = id da OS (ordem por OS) e `MessageDeduplicationId` = id do envelope.
- ***Visibility timeout*** de 60 s; depois de **5 recebimentos** sem sucesso, a mensagem vai para a DLQ, que a guarda por 14 dias.
- **Consumo:** *long polling* de 20 s, lotes de até 10 mensagens, processadas em sequência. Processada ou ignorada, a mensagem é apagada; com exceção, ela fica na fila, e o resto do lote espera a próxima leitura.
- **Credenciais:** um usuário IAM por serviço, que só consome a própria fila e só publica nas filas de destino dele. A chave fica no SSM Parameter Store e chega aos pods pelo Secret do Kubernetes.
- **Ambiente local:** o ElasticMQ faz o papel do SQS. Para rodar a saga local, os quatro serviços usam o ElasticMQ da Management.

## 3. Publicação (*fan-out*)

Quem publica envia o mesmo evento (com o mesmo id) para a fila de cada serviço que consome algum evento dele (`SqsSettings:FilasPublicacao`). Quem recebe um evento de que não precisa o ignora.

```mermaid
flowchart LR
  subgraph Publicadores
    OSp[OS Service]
    Mp[Management]
    Bp[Billing]
    Ep[Execucao e Producao]
  end
  subgraph Filas["Filas SQS FIFO, uma de entrada por servico"]
    FM[["management.fifo"]]
    FOS[["os-service.fifo"]]
    FB[["billing.fifo"]]
    FE[["execution.fifo"]]
  end
  subgraph Consumidores
    Mc[Management]
    OSc[OS Service]
    Bc[Billing]
    Ec[Execucao e Producao]
  end
  OSp --> FM
  OSp --> FB
  OSp --> FE
  Mp --> FOS
  Mp --> FB
  Mp --> FE
  Bp --> FOS
  Bp --> FM
  Ep --> FOS
  FM --> Mc
  FOS --> OSc
  FB --> Bc
  FE --> Ec
```

| Serviço | Publica nas filas de |
|---|---|
| OS Service | Management, Billing e Execução e Produção |
| Management | OS Service, Billing e Execução e Produção |
| Billing | OS Service e Management |
| Execução e Produção | OS Service |

O publicador envia para uma fila de cada vez. Se uma falhar, ele para: as filas anteriores já receberam o evento, e as seguintes não ([06-compensacoes-e-falhas.md](./06-compensacoes-e-falhas.md), seção 4).

## 4. Catálogo de eventos

| Evento | Publicado por | Quando | Dados | Quem trata e o que faz | Recebe e ignora |
|---|---|---|---|---|---|
| `OrdemServicoAberta` | OS Service | Abertura da OS (`POST`), depois de gravar | `ordemServicoId`, `clienteId`, `veiculoId`, `servicoIds` | **Management:** valida e publica `OrdemServicoValidada` ou `OrdemServicoRejeitada` | Billing e Execução e Produção |
| `OrdemServicoAtualizada` | OS Service | Atualização da OS (`PUT`, só `Recebida`) | Os mesmos da abertura | **Management:** valida de novo | Billing e Execução e Produção |
| `OrdemServicoValidada` | Management | OS válida, na abertura ou na atualização | `ordemServicoId`, `clienteId`, `veiculoId`, `clienteEmail`, `estoqueSuficiente`, `servicos` (`servicoId`, `nome`, `valor`), `valorTotal` | **Billing:** guarda os dados para o orçamento. **Execução e Produção:** guarda a OS e os nomes dos serviços | OS Service |
| `OrdemServicoRejeitada` | Management | Cadastro inexistente ou regra violada | `ordemServicoId`, `motivo` | **OS Service:** cancela a OS (compensação). **Billing:** apaga a referência | Execução e Produção (usa o `OrdemServicoStatusAlterado` para 8) |
| `OrdemServicoStatusAlterado` | OS Service | Toda mudança de status | `ordemServicoId`, `clienteId`, `statusAnterior`, `statusNovo` | **Management:** atualiza a referência e envia o e-mail de status (2, 4, 5 e 6, se ligado). **Billing:** atualiza a referência. **Execução e Produção:** atualiza a cópia do status; com `EmExecucao`, a OS entra na fila de execução | — |
| `OrdemServicoExcluida` | OS Service | Exclusão da OS (`DELETE`) | `ordemServicoId` | **Management:** apaga a referência. **Billing:** apaga o orçamento e a referência (os pagamentos ficam). **Execução e Produção:** marca a OS como removida | — |
| `DiagnosticoIniciado` | Execução e Produção | `iniciar-diagnostico` (e a repetição antes da confirmação) | `ordemServicoId` | **OS Service:** `Recebida` → `EmDiagnostico` | — |
| `OrcamentoGerado` | Billing | `gerar` (e cada nova geração) | `ordemServicoId`, `valorTotal` | **OS Service:** `AguardandoAprovacao`, com o valor (ou só troca o valor) | Management |
| `OrcamentoRecusado` | Billing | `recusar` | `ordemServicoId` | **OS Service:** `AguardandoAprovacao` → `Finalizada`, sem execução | Management |
| `PagamentoAprovado` | Billing | Pagamento aprovado no `verificar` ou no webhook, uma vez | `ordemServicoId`, `pagamentoId`, `valor` | **OS Service:** `AguardandoAprovacao` → `EmExecucao`. **Management:** debita o estoque, uma vez por OS | — |
| `ExecucaoFinalizada` | Execução e Produção | `finalizar` (e a repetição antes da confirmação) | `ordemServicoId` | **OS Service:** `EmExecucao` → `Finalizada` | — |

Não há evento para o início da execução (é controle interno do Execução e Produção), nem para a aprovação do orçamento (a OS só avança com o pagamento aprovado).

## 5. Números do status

O `OrdemServicoStatusAlterado` leva o status como número. Os números são os mesmos nos quatro serviços e não podem mudar:

| Número | Status |
|---|---|
| 1 | `Recebida` |
| 2 | `EmDiagnostico` |
| 3 | `AguardandoAprovacao` |
| 4 | `EmExecucao` |
| 5 | `Finalizada` |
| 6 | `Entregue` |
| 7 | `Encerrada` (sem uso) |
| 8 | `Cancelada` |
