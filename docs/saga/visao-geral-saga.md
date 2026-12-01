# Visão geral da saga da ordem de serviço

A ordem de serviço (OS) passa por quatro microsserviços, cada um com o próprio banco: o **OS Service**, a **Management**, o **Billing** e o **Execução e Produção**. Não existe uma transação que abranja os quatro bancos. Por isso, o fluxo da OS é uma **saga**: uma sequência de transações locais, em que cada serviço grava a sua parte no próprio banco e avisa os outros por um evento numa fila do Amazon SQS. Quando um passo não pode seguir, um evento de **compensação** desfaz o efeito do passo anterior.

A saga é **coreografada**: nenhum serviço comanda os outros. Cada um reage aos eventos que lhe interessam e publica o que fez. O porquê dessa escolha está na [ADR-028](../adr/ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md). O contrato dos eventos (filas, envelope, idempotência, DLQ e credenciais) está na [ADR-020](../adr/ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md), e as opções avaliadas, na [RFC-004](../rfc/RFC-004-Comunicacao-entre-Microsservicos.md).

Neste documento:
1. O padrão coreografado e como ele funciona aqui
2. Os participantes
3. As sagas da OS
4. O fluxo completo
5. A máquina de estados da OS
6. Regras que valem para todas as sagas
7. Os documentos desta pasta

## 1. Padrão coreografado

Existem dois jeitos de coordenar uma saga:
- **Orquestrado:** um coordenador central (o orquestrador) conhece todos os passos, manda cada serviço executar o seu (comandos), espera a resposta e guarda o estado da saga.
- **Coreografado:** não há coordenador. Cada serviço publica um evento quando termina a sua parte ("algo aconteceu") e reage aos eventos dos outros. O estado da saga é a soma dos estados locais de cada serviço.

Nesta solução, a saga é coreografada:
- **Os eventos são fatos, não comandos:** `OrdemServicoAberta`, `OrcamentoGerado`, `PagamentoAprovado`, `ExecucaoFinalizada`... Nenhum evento diz a outro serviço o que fazer.
- **Cada serviço decide sozinho:** cada um tem uma fila de entrada (SQS FIFO) e trata ou ignora cada evento que chega.
- **Quem publica conhece só os destinos:** o mesmo evento vai para a fila de cada serviço que consome algum evento de quem publica (*fan-out* no publicador). Quem recebe um evento de que não precisa o ignora.
- **O OS Service é o dono do status, mas não orquesta:** ele só muda o status da OS quando consome um evento dos outros (ou na entrega, pela rota dele) e avisa todos com o `OrdemServicoStatusAlterado`. Ele não manda ninguém fazer nada.

```mermaid
flowchart LR
  subgraph Coreografia["Coreografia (usada aqui)"]
    direction LR
    OS1[OS Service] -->|OrdemServicoAberta| M1[Management]
    M1 -->|OrdemServicoValidada| B1[Billing]
    M1 -->|OrdemServicoValidada| E1[Execucao e Producao]
    B1 -->|PagamentoAprovado| OS1
    E1 -->|ExecucaoFinalizada| OS1
  end
  subgraph Orquestracao["Orquestracao (rejeitada)"]
    direction LR
    O2{{Orquestrador central}} -->|valide a OS| M2[Management]
    O2 -->|gere o orcamento| B2[Billing]
    O2 -->|execute a OS| E2[Execucao e Producao]
    M2 -.->|resposta| O2
    B2 -.->|resposta| O2
    E2 -.->|resposta| O2
  end
```

Como ler: na coreografia, cada seta é um evento que um serviço publica quando termina a sua parte (o diagrama mostra só alguns). Na orquestração, um coordenador central mandaria cada serviço executar um passo (seta cheia) e esperaria a resposta (seta tracejada): todo passo de toda OS passaria por ele.

**Por que coreografada:** sem um ponto central coordenando todas as OS, não há um componente que possa virar gargalo ou ponto único de falha. Se um serviço cai, os eventos dele esperam na fila, e os outros seguem trabalhando. Os demais motivos, os custos e as alternativas estão na [ADR-028](../adr/ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md).

## 2. Participantes

| Serviço | Papel na saga | Banco | Fila de entrada | Publica | Trata |
|---|---|---|---|---|---|
| **OS Service** (repo OS-SERVICE) | Dono da OS e do status: abre, atualiza, exclui e entrega a OS, e muda o status ao consumir os eventos dos outros | PostgreSQL `oficina_os` (e o histórico da saga no DynamoDB) | `techchallenge-oficina-os-service.fifo` | `OrdemServicoAberta`, `OrdemServicoAtualizada`, `OrdemServicoStatusAlterado` e `OrdemServicoExcluida` | `OrdemServicoRejeitada`, `OrcamentoGerado`, `PagamentoAprovado`, `OrcamentoRecusado`, `DiagnosticoIniciado` e `ExecucaoFinalizada` |
| **Management** (este monorepo) | Valida a OS (cadastros e estoque), avisa o cliente por e-mail a cada status e debita o estoque no pagamento aprovado | PostgreSQL `oficina` (e as movimentações de estoque no DynamoDB) | `techchallenge-oficina-management.fifo` | `OrdemServicoValidada` e `OrdemServicoRejeitada` | `OrdemServicoAberta`, `OrdemServicoAtualizada`, `OrdemServicoStatusAlterado`, `OrdemServicoExcluida` e `PagamentoAprovado` |
| **Billing** (repo BILLING) | Orçamento (gerar, enviar, aprovar e recusar) e pagamento pelo Mercado Pago | PostgreSQL `oficina_billing` (e o histórico de pagamentos no DynamoDB) | `techchallenge-oficina-billing.fifo` | `OrcamentoGerado`, `OrcamentoRecusado` e `PagamentoAprovado` | `OrdemServicoValidada`, `OrdemServicoStatusAlterado`, `OrdemServicoExcluida` e `OrdemServicoRejeitada` |
| **Execução e Produção** (repo EXECUTION) | Fila de produção da oficina: diagnóstico, início e fim da execução | PostgreSQL `oficina_execution` (e a linha do tempo da produção no DynamoDB) | `techchallenge-oficina-execution.fifo` | `DiagnosticoIniciado` e `ExecucaoFinalizada` | `OrdemServicoValidada`, `OrdemServicoStatusAlterado` e `OrdemServicoExcluida` |

Nenhum serviço lê o banco de outro, e nenhuma API chama outra por HTTP: tudo o que um serviço precisa saber dos outros chega por evento. O catálogo completo dos eventos e das filas está em [07-eventos-e-filas.md](./07-eventos-e-filas.md).

## 3. As sagas da OS

O ciclo de vida da OS é dividido em cinco sagas. Cada uma começa com uma ação do usuário (uma rota HTTP) e termina quando todos os serviços envolvidos reagiram aos eventos dela.

| # | Saga | Começa com | Participantes | Termina com | Compensação ou caminho alternativo | Documento |
|---|---|---|---|---|---|---|
| 1 | Abertura e validação da OS | `POST /os/api/ordens-servico` | OS Service, Management, Billing e Execução e Produção | OS `Recebida` e validada: o Billing e o Execução e Produção têm os dados dela | **Compensação:** cadastro inexistente → `OrdemServicoRejeitada` → OS `Cancelada` (8) | [01-abertura-e-validacao.md](./01-abertura-e-validacao.md) |
| 2 | Diagnóstico e orçamento | `iniciar-diagnostico` (opcional) e `gerar` o orçamento | Execução e Produção, OS Service, Billing e Management | OS `AguardandoAprovacao` (3), com o valor do orçamento | O orçamento não é gerado sem a validação ou sem estoque (400) | [02-diagnostico-e-orcamento.md](./02-diagnostico-e-orcamento.md) |
| 3 | Aprovação e pagamento | `aprovar` o orçamento e pagar no Mercado Pago | Billing, Mercado Pago, OS Service, Management e Execução e Produção | OS `EmExecucao` (4), estoque debitado e OS na fila de execução | **Alternativo:** `recusar` → `OrcamentoRecusado` → OS `Finalizada` (5), sem execução | [03-aprovacao-e-pagamento.md](./03-aprovacao-e-pagamento.md) |
| 4 | Execução, finalização e entrega | `iniciar` e `finalizar` a execução e `entregar` a OS | Execução e Produção, OS Service, Management e Billing | OS `Entregue` (6) e indicadores recalculados | Repetir `finalizar` publica o evento de novo, se ele se perdeu | [04-execucao-e-entrega.md](./04-execucao-e-entrega.md) |
| 5 | Atualização e exclusão da OS | `PUT` ou `DELETE` da OS | OS Service, Management, Billing e Execução e Produção | Dados validados de novo, ou referências removidas nos outros serviços | **Compensação:** atualização com cadastro inexistente → OS `Cancelada` (8) | [05-atualizacao-e-exclusao.md](./05-atualizacao-e-exclusao.md) |

O que acontece quando algo falha no meio do caminho (compensação, idempotência, DLQ e publicações perdidas) está em [06-compensacoes-e-falhas.md](./06-compensacoes-e-falhas.md).

## 4. Fluxo completo

```mermaid
flowchart TD
  A(["Abrir a OS<br/>OS Service: Recebida"]) --> B{"Management valida<br/>cadastros e estoque"}
  B -->|OrdemServicoRejeitada| X(["OS Cancelada<br/>compensacao"])
  B -->|OrdemServicoValidada| C["Billing e Execucao e Producao<br/>guardam os dados da OS"]
  C -->|opcional| D["Execucao e Producao<br/>inicia o diagnostico"]
  D -->|DiagnosticoIniciado| D2["OS em EmDiagnostico"]
  D2 --> E["Billing gera o orcamento"]
  C --> E
  E -->|OrcamentoGerado| F["OS em AguardandoAprovacao"]
  F --> G{"Cliente decide"}
  G -->|recusar, OrcamentoRecusado| H["OS Finalizada<br/>sem execucao"]
  G -->|aprovar| I["Billing cria a cobranca<br/>no Mercado Pago"]
  I -->|pagamento aprovado, PagamentoAprovado| J["OS em EmExecucao<br/>Management debita o estoque"]
  J -->|OrdemServicoStatusAlterado| K["OS entra na fila de producao<br/>iniciar e finalizar"]
  K -->|ExecucaoFinalizada| L["OS Finalizada"]
  L --> M(["Entregar a OS<br/>OS Service: Entregue"])
  H --> M
```

Como ler: os retângulos são passos locais de um serviço; os rótulos das setas são os eventos que ligam um passo ao seguinte. A cada mudança de status, o OS Service publica `OrdemServicoStatusAlterado` para os outros três (fora do diagrama). O diagnóstico é opcional: o Billing aceita gerar o orçamento com a OS ainda `Recebida`.

## 5. Máquina de estados da OS

Só o OS Service muda o status da OS. Os números fazem parte do contrato dos eventos (`statusAnterior` e `statusNovo` do `OrdemServicoStatusAlterado`) e não mudam.

```mermaid
stateDiagram-v2
  [*] --> Recebida: POST da OS
  Recebida --> EmDiagnostico: DiagnosticoIniciado
  Recebida --> AguardandoAprovacao: OrcamentoGerado
  EmDiagnostico --> AguardandoAprovacao: OrcamentoGerado
  AguardandoAprovacao --> EmExecucao: PagamentoAprovado
  AguardandoAprovacao --> Finalizada: OrcamentoRecusado
  EmExecucao --> Finalizada: ExecucaoFinalizada
  Finalizada --> Entregue: POST entregar
  Recebida --> Cancelada: OrdemServicoRejeitada
  EmDiagnostico --> Cancelada: OrdemServicoRejeitada
  AguardandoAprovacao --> Cancelada: OrdemServicoRejeitada
  EmExecucao --> Cancelada: OrdemServicoRejeitada
  Entregue --> [*]
  Cancelada --> [*]
  note right of AguardandoAprovacao
    Um novo OrcamentoGerado
    so troca o valor
  end note
```

| Status | Número | Chega por | Vindo de | Quem dispara |
|---|---|---|---|---|
| `Recebida` | 1 | `POST /os/api/ordens-servico` | — | Usuário, na rota do OS Service |
| `EmDiagnostico` | 2 | `DiagnosticoIniciado` | `Recebida` | Execução e Produção |
| `AguardandoAprovacao` | 3 | `OrcamentoGerado` | `Recebida` ou `EmDiagnostico` (em `AguardandoAprovacao`, um orçamento gerado de novo só troca o valor) | Billing |
| `EmExecucao` | 4 | `PagamentoAprovado` | `AguardandoAprovacao` | Billing |
| `Finalizada` | 5 | `ExecucaoFinalizada` ou `OrcamentoRecusado` | `EmExecucao` (execução terminada) ou `AguardandoAprovacao` (orçamento recusado) | Execução e Produção ou Billing |
| `Entregue` | 6 | `POST /os/api/ordens-servico/{id}/entregar` | `Finalizada` | Usuário, na rota do OS Service |
| `Encerrada` | 7 | — | — | Sem uso |
| `Cancelada` | 8 | `OrdemServicoRejeitada` (compensação) | `Recebida`, `EmDiagnostico`, `AguardandoAprovacao` ou `EmExecucao` | Management |

- **Transição fora da regra:** um evento repetido ou fora de ordem (por exemplo, um segundo `PagamentoAprovado` com a OS já `EmExecucao`) é ignorado. A OS fica como está, e o OS Service registra o evento como `Ignorado`, com o motivo, no histórico da saga ([ADR-026](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-026-Historico-da-Saga-no-DynamoDB.md)).
- **A OS só entra em execução pelo pagamento:** não há rota para pular o `PagamentoAprovado`.
- **Cancelamento só por compensação:** não há rota para cancelar a OS. Ela é cancelada só quando a Management a rejeita, e nunca depois de `Finalizada`.
- **Orçamento recusado não é compensação:** é um resultado de negócio. A OS fica `Finalizada` sem passar por `EmExecucao`, e o veículo é devolvido pela entrega normal.

## 6. Regras que valem para todas as sagas

- **Grava e depois publica:** cada serviço grava a sua parte no próprio banco e só depois publica o evento. Se a publicação falhar, a mudança fica gravada, e a falha é tratada como está em [06-compensacoes-e-falhas.md](./06-compensacoes-e-falhas.md).
- **A resposta não espera os outros serviços:** o `201` da abertura sai antes da validação, e o `200` do `iniciar-diagnostico` sai antes de o status mudar. Quem chama acompanha o resultado pelas consultas (por exemplo, `GET /os/api/ordens-servico/{id}/acompanhamento`).
- **Consistência eventual:** cada serviço guarda uma cópia do que precisa (a referência da OS na Management e no Billing, o espelho do status no Execução e Produção), atualizada pelos eventos alguns segundos depois.
- **Idempotência pelo estado:** a fila entrega cada mensagem pelo menos uma vez. Um evento repetido ou que a situação atual não permite é ignorado, e a mensagem sai da fila. Não há tabela de eventos já processados.
- **Ordem por OS:** a fila FIFO entrega na ordem os eventos de uma mesma OS (o `MessageGroupId` é o id da OS), mas não há ordem entre publicadores diferentes. Por isso o Billing e o Execução e Produção aceitam um `OrdemServicoStatusAlterado` que chega antes do `OrdemServicoValidada`.
- **Falha no consumo:** um evento que dá erro volta para a fila e, depois de 5 recebimentos, vai para a DLQ.
- **Sem um lugar único com o estado da saga:** o caminho de uma OS é reconstruído pelo `OrdemServicoId`, nos logs e nos históricos de cada serviço. Veja [08-rastreabilidade.md](./08-rastreabilidade.md).

## 7. Documentos desta pasta

| Documento | Conteúdo |
|---|---|
| [visao-geral-saga.md](./visao-geral-saga.md) | Este documento: o padrão coreografado, os participantes, as sagas, o fluxo completo e a máquina de estados |
| [01-abertura-e-validacao.md](./01-abertura-e-validacao.md) | Saga 1: abertura da OS, validação na Management e a compensação (`Cancelada`) |
| [02-diagnostico-e-orcamento.md](./02-diagnostico-e-orcamento.md) | Saga 2: diagnóstico (opcional), geração e envio do orçamento |
| [03-aprovacao-e-pagamento.md](./03-aprovacao-e-pagamento.md) | Saga 3: aprovação, cobrança no Mercado Pago, pagamento aprovado, débito do estoque e recusa do orçamento |
| [04-execucao-e-entrega.md](./04-execucao-e-entrega.md) | Saga 4: fila de produção, início e fim da execução, entrega e indicadores |
| [05-atualizacao-e-exclusao.md](./05-atualizacao-e-exclusao.md) | Saga 5: atualização e exclusão da OS e o que cada serviço faz |
| [06-compensacoes-e-falhas.md](./06-compensacoes-e-falhas.md) | Compensações, idempotência, DLQ, publicações perdidas e riscos aceitos |
| [07-eventos-e-filas.md](./07-eventos-e-filas.md) | Envelope, filas, *fan-out* e o catálogo de eventos |
| [08-rastreabilidade.md](./08-rastreabilidade.md) | Como acompanhar uma OS: logs, históricos no DynamoDB e a collection do Postman |

Documentos relacionados:
- [ADR-028](../adr/ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md): por que a saga é coreografada e não orquestrada.
- [ADR-020](../adr/ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md): filas, envelope, eventos, idempotência, DLQ e credenciais.
- [RFC-004](../rfc/RFC-004-Comunicacao-entre-Microsservicos.md): as opções de comunicação comparadas.
- [docs/arquitetura.md, seção 4](../arquitetura.md#4-diagrama-de-sequência-abertura-de-ordem-de-serviço): os diagramas de sequência resumidos da saga, junto com o diagrama de componentes.
- Decisões de cada serviço: [ADR-019](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-019-OS-Service-Microsservico-com-Banco-Proprio.md) (OS Service), [ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md) e [ADR-022](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-022-Pagamentos-com-Mercado-Pago.md) (Billing), [ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md) (Execução e Produção) e [ADR-012](../adr/ADR-012-Controle-de-Estoque-de-Insumos.md) (estoque, na Management).
