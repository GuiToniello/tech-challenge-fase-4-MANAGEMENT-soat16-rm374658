# Saga 1: abertura e validação da OS

A OS é aberta no OS Service, que guarda só os ids do cliente, do veículo e dos serviços. Quem sabe se esses cadastros existem é a Management, dona dos cadastros e do estoque. Por isso, a abertura é uma saga: o OS Service grava a OS e avisa a Management, que valida e avisa os outros. Se a validação falhar, a Management publica um evento de compensação, e o OS Service cancela a OS.

Visão geral e as outras sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Passos

| Passo | Serviço | Transação local | Evento publicado |
|---|---|---|---|
| T1 | OS Service | Confere os dados (cliente, veículo e ao menos um serviço, com ids válidos), grava a OS como `Recebida` e a primeira linha do histórico de status | `OrdemServicoAberta` |
| T2 | Management | Valida os cadastros e, se tudo existe, grava a referência da OS, calcula os preços dos serviços e confere o estoque | `OrdemServicoValidada` (OS válida) ou `OrdemServicoRejeitada` (OS inválida) |
| T3 | Billing | Guarda os dados da OS que vai usar no orçamento: serviços, preços, `estoqueSuficiente` e e-mail do cliente | — |
| T3 | Execução e Produção | Guarda a OS e os nomes dos serviços: a OS aparece na fila de produção como `AguardandoDiagnostico` | — |
| C1 | OS Service | **Compensação** de T1: cancela a OS (`Cancelada`, 8) e guarda o motivo | `OrdemServicoStatusAlterado` (de 1 para 8) |

## 2. Diagrama de sequência

O usuário já tem o JWT. A requisição passa pelo API Gateway e pelo Lambda authorizer, omitidos no diagrama.

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant OS as OS Service
  participant FilaM as Fila da Management
  participant API as Management
  participant FilaOS as Fila do OS Service
  participant FilaB as Fila do Billing
  participant BIL as Billing
  participant FilaE as Fila do Execucao e Producao
  participant EXE as Execucao e Producao

  Usuario->>OS: POST /os/api/ordens-servico<br/>clienteId, veiculoId e servicoIds
  OS->>OS: T1 - confere os dados e grava a OS em Recebida
  OS->>FilaM: Publica OrdemServicoAberta
  Note over OS,FilaM: O mesmo evento vai para as filas do Billing e do Execucao e Producao, que o ignoram
  OS-->>Usuario: 201 com o id da OS, sem esperar a validacao
  FilaM->>API: Entrega OrdemServicoAberta
  API->>API: T2 - cliente, veiculo do cliente e servicos existem?
  alt Dados validos
    API->>API: Grava a referencia da OS, calcula os precos<br/>e confere o estoque, sem reservar
    API->>FilaB: Publica OrdemServicoValidada
    API->>FilaE: Publica OrdemServicoValidada
    Note over API,FilaOS: Vai tambem para a fila do OS Service, que o ignora
    FilaB->>BIL: Entrega OrdemServicoValidada
    BIL->>BIL: T3 - guarda servicos, precos e estoqueSuficiente
    FilaE->>EXE: Entrega OrdemServicoValidada
    EXE->>EXE: T3 - guarda a OS, etapa AguardandoDiagnostico
  else Algum cadastro nao existe ou a regra falha
    API->>FilaOS: Publica OrdemServicoRejeitada com o motivo
    Note over API,FilaE: Vai tambem para as filas do Billing e do Execucao e Producao
    FilaOS->>OS: Entrega OrdemServicoRejeitada
    OS->>OS: C1 - cancela a OS e guarda o motivo (compensacao)
    OS->>FilaE: Publica OrdemServicoStatusAlterado de 1 para 8
    FilaE->>EXE: Entrega OrdemServicoStatusAlterado
    EXE->>EXE: Marca a OS como fora da producao
    FilaB->>BIL: Entrega OrdemServicoRejeitada
    BIL->>BIL: Apaga a referencia da OS, se tiver
  end
```

Como ler: setas cheias são chamadas ou mensagens; a tracejada é a resposta HTTP. As filas aparecem como participantes, e o diagrama mostra só a fila de quem usa o evento.

## 3. Regras de validação na Management

A Management confere, nesta ordem (`OrdemServicoReferenciaUseCases.ValidarDadosAsync`):

| # | Regra | Motivo publicado no `OrdemServicoRejeitada` |
|---|---|---|
| 1 | O cliente existe | "Cliente com ID '{id}' nao encontrado." |
| 2 | O veículo existe | "Veiculo com ID '{id}' nao encontrado." |
| 3 | O veículo é do cliente da OS | "O veiculo informado deve estar vinculado ao cliente da ordem de servico." |
| 4 | Há ao menos um serviço | "A ordem de servico deve possuir ao menos um servico." |
| 5 | Os ids dos serviços são válidos | "Todos os servicos informados devem possuir identificador valido." |
| 6 | Todos os serviços existem | "Servico com ID '{id}' nao encontrado." |

- **Preço:** o valor de cada serviço é a soma de quantidade × valor unitário dos insumos dele, arredondada em 2 casas. O `valorTotal` é a soma dos serviços.
- **Estoque:** a Management confere se há estoque de todos os insumos (somados entre os serviços), mas **não reserva** nada e não rejeita a OS sem estoque. O resultado vai no campo `estoqueSuficiente`, e o Billing não gera orçamento quando ele é `false` ([ADR-012](../adr/ADR-012-Controle-de-Estoque-de-Insumos.md)).
- **Referência da OS:** com a OS válida, a Management grava a `OrdemServicoReferencia` (ids da OS, do cliente, do veículo e dos serviços, status e a marca `estoque_debitado`). É ela que permite, depois, enviar o e-mail de status e debitar o estoque.
- **Rejeição:** a Management registra o log `os.falha` (etapa `abertura`) e publica `OrdemServicoRejeitada`. A mensagem sai da fila normalmente: a rejeição é um resultado esperado, não um erro.

## 4. Eventos desta saga

| Evento | De → para | Dados |
|---|---|---|
| `OrdemServicoAberta` | OS Service → Management (o Billing e o Execução e Produção recebem e ignoram) | `ordemServicoId`, `clienteId`, `veiculoId`, `servicoIds` |
| `OrdemServicoValidada` | Management → Billing e Execução e Produção (o OS Service recebe e ignora) | `ordemServicoId`, `clienteId`, `veiculoId`, `clienteEmail`, `estoqueSuficiente`, `servicos` (`servicoId`, `nome`, `valor`) e `valorTotal` |
| `OrdemServicoRejeitada` | Management → OS Service e Billing (o Execução e Produção recebe e ignora) | `ordemServicoId`, `motivo` |
| `OrdemServicoStatusAlterado` | OS Service → Management, Billing e Execução e Produção | `ordemServicoId`, `clienteId`, `statusAnterior`, `statusNovo` |

O envelope, as filas e o catálogo completo estão em [07-eventos-e-filas.md](./07-eventos-e-filas.md).

## 5. A compensação

- **No OS Service:** o `OrdemServicoRejeitada` cancela a OS (`Cancelada`, 8) e guarda o motivo em `motivoCancelamento`, mostrado no acompanhamento. O cancelamento só é aceito com a OS em `Recebida`, `EmDiagnostico`, `AguardandoAprovacao` ou `EmExecucao`; depois de `Finalizada`, o evento é ignorado. O OS Service publica `OrdemServicoStatusAlterado` (normalmente de 1 para 8, porque a validação acontece logo depois da abertura).
- **No Billing:** o `OrdemServicoRejeitada` apaga a referência da OS, se ela existir.
- **No Execução e Produção:** o `OrdemServicoRejeitada` é ignorado. É o `OrdemServicoStatusAlterado` para `Cancelada` que tira a OS da produção (etapa `ForaDaProducao`).
- **Na Management:** o `OrdemServicoStatusAlterado` da OS cancelada é ignorado, porque ela não guarda referência de OS rejeitada.

## 6. Pontos importantes

- **O `201` não garante uma OS válida:** a resposta sai antes da validação. Se algum cadastro não existir, a OS passa para `Cancelada` alguns segundos depois.
- **O OS Service não guarda que a OS foi validada:** ele ignora o `OrdemServicoValidada` e só fica sabendo da rejeição. A OS validada continua `Recebida`, e quem guarda os dados validados é o Billing e o Execução e Produção.
- **Consistência eventual:** logo depois da abertura, o Billing pode ainda não ter recebido o `OrdemServicoValidada`. Gerar o orçamento responde 404, ou 400 com "A ordem de servico ainda nao foi validada pela Management", até o evento chegar.
- **Erros na abertura:** sem token, 401; token inválido ou sem `cpf`, 403; dados inválidos no OS Service (sem serviços, por exemplo), 400, e nada é publicado.

## 7. Como conferir

- **Acompanhamento:** `GET /os/api/ordens-servico/{id}/acompanhamento` mostra o status, o histórico de status e o `motivoCancelamento`.
- **Histórico da saga no OS Service:** `GET /os/api/ordens-servico/{id}/historico-saga` mostra o `OrdemServicoRejeitada` como `Processado`, de 1 para 8.
- **Collection do Postman do repo OS-SERVICE, pasta Saga:** passos 01 (abrir a OS), 16 e 17 (OS com cliente inexistente, cancelada pela Management) e 19 (histórico da saga da OS cancelada). Veja [08-rastreabilidade.md](./08-rastreabilidade.md).
