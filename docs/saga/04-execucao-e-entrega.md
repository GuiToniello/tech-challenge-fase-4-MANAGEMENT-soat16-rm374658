# Saga 4: execução, finalização e entrega

Com o pagamento aprovado, a OS está `EmExecucao` e entra na fila de produção do Execução e Produção. O mecânico inicia e finaliza a execução. A finalização avisa o OS Service, que leva a OS para `Finalizada`. Por fim, a entrega do veículo é feita no OS Service, que leva a OS para `Entregue` e recalcula os indicadores.

Visão geral e as outras sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Passos

| Passo | Serviço | Transação local | Evento publicado |
|---|---|---|---|
| T1 | Execução e Produção | Ao receber o status `EmExecucao`, grava a entrada na fila de execução (a primeira vez) | — |
| T2 | Execução e Produção | `iniciar`: grava o início da execução. É controle interno da oficina | — (não há evento de início) |
| T3 | Execução e Produção | `finalizar`: grava o fim da execução | `ExecucaoFinalizada` |
| T4 | OS Service | Leva a OS de `EmExecucao` para `Finalizada` (5) | `OrdemServicoStatusAlterado` (de 4 para 5) |
| T5 | OS Service | `entregar`: leva a OS para `Entregue` (6) e recalcula os indicadores | `OrdemServicoStatusAlterado` (de 5 para 6) |
| — | Management, Billing e Execução e Produção | Atualizam a própria cópia do status. A Management avisa o cliente por e-mail em `Finalizada` e `Entregue`, se o e-mail de status estiver ligado | — |

## 2. Diagrama de sequência

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant EXE as Execucao e Producao
  participant FilaOS as Fila do OS Service
  participant OS as OS Service
  participant FilaE as Fila do Execucao e Producao
  participant FilaM as Fila da Management
  participant API as Management

  Note over OS: Depois do PagamentoAprovado (saga 3), a OS esta em EmExecucao
  OS->>FilaE: Publica OrdemServicoStatusAlterado de 3 para 4
  FilaE->>EXE: Entrega OrdemServicoStatusAlterado
  EXE->>EXE: T1 - a OS entra na fila de execucao
  Usuario->>EXE: GET /execution/api/execucoes/fila
  EXE-->>Usuario: 200 com a fila de producao
  Usuario->>EXE: POST /execution/api/execucoes/{id}/iniciar
  EXE->>EXE: T2 - grava o inicio da execucao (sem evento)
  EXE-->>Usuario: 200, etapa EmExecucao
  Usuario->>EXE: POST /execution/api/execucoes/{id}/finalizar
  EXE->>EXE: T3 - grava a finalizacao
  EXE->>FilaOS: Publica ExecucaoFinalizada
  EXE-->>Usuario: 200, etapa Finalizada
  FilaOS->>OS: Entrega ExecucaoFinalizada
  OS->>OS: T4 - OS de EmExecucao para Finalizada
  OS->>FilaM: Publica OrdemServicoStatusAlterado de 4 para 5
  FilaM->>API: Entrega OrdemServicoStatusAlterado
  API->>API: Atualiza a referencia e, se ligado, envia o e-mail
  Usuario->>OS: POST /os/api/ordens-servico/{id}/entregar
  OS->>OS: T5 - OS em Entregue e indicadores recalculados
  OS->>FilaM: Publica OrdemServicoStatusAlterado de 5 para 6
  OS-->>Usuario: 200
  Note over EXE,API: Cada OrdemServicoStatusAlterado vai tambem para o Billing e para o Execucao e Producao
```

## 3. Fila de produção (Execução e Produção)

A etapa de cada OS na produção não é gravada: o Execução e Produção a calcula a partir da cópia do status e das datas que ele grava.

```mermaid
stateDiagram-v2
  [*] --> AguardandoDiagnostico: OrdemServicoValidada
  AguardandoDiagnostico --> EmDiagnostico: iniciar-diagnostico
  AguardandoDiagnostico --> AguardandoAprovacao: status 3
  EmDiagnostico --> AguardandoAprovacao: status 3
  AguardandoAprovacao --> AguardandoExecucao: status 4
  AguardandoExecucao --> EmExecucao: iniciar
  EmExecucao --> Finalizada: finalizar
  AguardandoAprovacao --> ForaDaProducao: status 5, orcamento recusado
  AguardandoDiagnostico --> ForaDaProducao: status 8 ou exclusao
  Finalizada --> [*]
  ForaDaProducao --> [*]
```

| Etapa | Número | Quando |
|---|---|---|
| `AguardandoDiagnostico` | 1 | A OS é conhecida (validada) e está `Recebida` |
| `EmDiagnostico` | 2 | O diagnóstico foi iniciado, ou o status é `EmDiagnostico` |
| `AguardandoAprovacao` | 3 | O status é `AguardandoAprovacao` (fora da fila) |
| `AguardandoExecucao` | 4 | O status é `EmExecucao` (pagamento aprovado), e a execução ainda não começou |
| `EmExecucao` | 5 | A execução foi iniciada |
| `Finalizada` | 6 | A execução foi finalizada |
| `ForaDaProducao` | 7 | A OS foi excluída, ou o status é `Finalizada`, `Entregue` ou `Cancelada` sem passar pela execução aqui |

- **A fila** (`GET /execution/api/execucoes/fila`) mostra as OS não excluídas e não finalizadas com status `Recebida`, `EmDiagnostico` ou `EmExecucao`. A ordem é: `EmExecucao`, `AguardandoExecucao`, `EmDiagnostico` e `AguardandoDiagnostico`, e, dentro de cada etapa, as mais antigas primeiro.
- **Regras do `iniciar`:** a cópia do status precisa ser `EmExecucao` (400 "Somente ordem de servico em execucao (pagamento aprovado) pode ter a execucao iniciada."), e a execução não pode ter começado (400 "A execucao da ordem de servico ja foi iniciada."). O log `execucao.iniciada` traz o tempo que a OS esperou na fila.
- **Regras do `finalizar`:** a cópia do status precisa ser `EmExecucao` (400 "Somente ordem de servico em execucao pode ser finalizada."), e a execução precisa ter começado (400 "A execucao da ordem de servico precisa ser iniciada antes de ser finalizada."). O log `execucao.finalizada` traz o tempo de execução.
- **Repetir o `finalizar`:** enquanto o OS Service não confirma (a cópia do status continua `EmExecucao`), chamar de novo mantém a data da primeira vez e **publica o `ExecucaoFinalizada` de novo**. É assim que uma publicação perdida é recuperada. Depois que o status vira `Finalizada`, repetir responde 400.

## 4. Finalização e entrega (OS Service)

- **`ExecucaoFinalizada`:** só é aceito com a OS `EmExecucao`, que vai para `Finalizada` (5). Em outro status, o evento é ignorado.
- **Entrega** (`POST /os/api/ordens-servico/{id}/entregar`): é a única mudança de status feita pela rota do OS Service. Exige a OS `Finalizada` (400 "Somente ordem de servico finalizada pode ser alterada para entregue."), grava `Entregue` (6), registra os logs `os.status_alterado` e `os.encerrada` e publica `OrdemServicoStatusAlterado`.
- **Indicadores** (`GET /os/api/indicadores`): são recalculados só na entrega, com todas as OS entregues:
  - **tempo médio de execução:** do início ao fim de `EmExecucao`, só das OS que passaram por execução (as de orçamento recusado ficam de fora);
  - **tempo médio de entrega:** da abertura (`Recebida`) à entrega.
- **Orçamento recusado:** a OS chega a `Finalizada` pelo `OrcamentoRecusado` (saga 3) e é entregue da mesma forma, para devolver o veículo.

## 5. Eventos desta saga

| Evento | De → para | Dados |
|---|---|---|
| `ExecucaoFinalizada` | Execução e Produção → OS Service | `ordemServicoId` |
| `OrdemServicoStatusAlterado` | OS Service → Management, Billing e Execução e Produção | `ordemServicoId`, `clienteId`, `statusAnterior`, `statusNovo` |

## 6. Pontos importantes

- **Não há evento de início da execução:** iniciar é controle interno da oficina (data e log). O status da OS continua `EmExecucao` do pagamento até a finalização.
- **Quem finaliza é o Execução e Produção; quem entrega é o OS Service:** a finalização chega ao OS Service por evento, e a entrega é uma rota dele.
- **Consistência eventual:** o `200` do `finalizar` sai antes de o OS Service mudar o status. O acompanhamento mostra `Finalizada` alguns segundos depois.

## 7. Como conferir

- **Fila e etapa:** `GET /execution/api/execucoes/fila` e `GET /execution/api/execucoes/{id}`.
- **Linha do tempo da produção:** `GET /execution/api/execucoes/{id}/historico` (`DiagnosticoIniciado`, `EntrouNaFila`, `ExecucaoIniciada` e `ExecucaoFinalizada`, com os tempos).
- **Status e indicadores:** `GET /os/api/ordens-servico/{id}/acompanhamento` e `GET /os/api/indicadores`.
- **Collection do Postman do repo OS-SERVICE, pasta Saga:** passos 09 a 12 (fila, iniciar, finalizar e `Finalizada`), 13 (linha do tempo da produção), 14 (entrega), 15 (indicadores) e 18 (histórico da saga da OS).
