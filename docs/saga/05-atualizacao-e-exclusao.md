# Saga 5: atualização e exclusão da OS

O OS Service é o dono da OS, mas os outros serviços guardam cópias dela: a referência na Management e no Billing, e o item da produção no Execução e Produção. Quando a OS muda ou é excluída, o OS Service publica um evento, e cada serviço atualiza ou remove a própria cópia. A atualização passa de novo pela validação da Management e pode terminar em compensação.

Visão geral e as outras sagas: [visao-geral-saga.md](./visao-geral-saga.md).

## 1. Atualização

O `PUT` só é aceito com a OS `Recebida`, ou seja, antes de o orçamento ser registrado no OS Service.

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

  Usuario->>OS: PUT /os/api/ordens-servico<br/>id, clienteId, veiculoId e servicoIds
  OS->>OS: So com a OS Recebida - grava cliente, veiculo e servicos
  OS->>FilaM: Publica OrdemServicoAtualizada
  Note over OS,FilaM: O mesmo evento vai para as filas do Billing e do Execucao e Producao, que o ignoram
  OS-->>Usuario: 200 com a OS
  FilaM->>API: Entrega OrdemServicoAtualizada
  API->>API: Valida de novo, com as mesmas regras da abertura
  alt Dados validos
    API->>API: Atualiza a referencia, mantendo o status e a marca de estoque
    API->>FilaB: Publica OrdemServicoValidada
    API->>FilaE: Publica OrdemServicoValidada
    FilaB->>BIL: Entrega OrdemServicoValidada
    BIL->>BIL: Substitui os servicos, os precos e o estoqueSuficiente
    FilaE->>EXE: Entrega OrdemServicoValidada
    EXE->>EXE: Atualiza os dados, sem mudar a etapa
  else Algum cadastro nao existe ou a regra falha
    API->>API: Apaga a referencia da OS
    API->>FilaOS: Publica OrdemServicoRejeitada com o motivo
    FilaOS->>OS: Entrega OrdemServicoRejeitada
    OS->>OS: Cancela a OS e guarda o motivo (compensacao)
    Note over OS,EXE: O Billing apaga a referencia (OrdemServicoRejeitada), e o Execucao e Producao<br/>tira a OS da producao (OrdemServicoStatusAlterado para 8)
  end
```

- **No OS Service:** a OS precisa existir (404) e estar `Recebida` (400 "Somente ordem de servico recebida pode ser atualizada."). O status não muda e não há linha nova no histórico de status.
- **Na Management:** o `OrdemServicoAtualizada` segue o mesmo caminho do `OrdemServicoAberta` ([saga 1](./01-abertura-e-validacao.md)). Com a OS válida, a referência é atualizada e um novo `OrdemServicoValidada` vai para o Billing e o Execução e Produção. Com a OS inválida, a referência é apagada, e o `OrdemServicoRejeitada` cancela a OS no OS Service. O log `os.falha` sai com a etapa `atualizacao`.
- **No Billing e no Execução e Produção:** o `OrdemServicoAtualizada` é ignorado. Eles esperam o `OrdemServicoValidada`, que traz os dados conferidos pela Management, e mantêm o status que já tinham.

## 2. Exclusão

A exclusão é aceita em qualquer status.

```mermaid
sequenceDiagram
  autonumber
  actor Usuario
  participant OS as OS Service
  participant FilaM as Fila da Management
  participant API as Management
  participant FilaB as Fila do Billing
  participant BIL as Billing
  participant FilaE as Fila do Execucao e Producao
  participant EXE as Execucao e Producao

  Usuario->>OS: DELETE /os/api/ordens-servico/{id}
  OS->>OS: Remove a OS e o historico de status
  OS->>FilaM: Publica OrdemServicoExcluida
  OS->>FilaB: Publica OrdemServicoExcluida
  OS->>FilaE: Publica OrdemServicoExcluida
  OS-->>Usuario: 204
  FilaM->>API: Entrega OrdemServicoExcluida
  API->>API: Apaga a referencia da OS
  FilaB->>BIL: Entrega OrdemServicoExcluida
  BIL->>BIL: Apaga o orcamento e a referencia (os pagamentos ficam)
  FilaE->>EXE: Entrega OrdemServicoExcluida
  EXE->>EXE: Marca a OS como removida, fora da producao
```

| Serviço | O que faz com o `OrdemServicoExcluida` |
|---|---|
| Management | Apaga a referência da OS. O estoque já debitado não volta |
| Billing | Apaga o orçamento e a referência. Os pagamentos ficam gravados |
| Execução e Produção | Marca o item como removido (*tombstone*): a OS sai da fila e não volta, mesmo que um evento atrasado chegue depois |

- **Sem compensação automática:** excluir uma OS já paga não devolve o estoque nem estorna o pagamento. Esses casos ficam para tratamento manual.
- **Os históricos no DynamoDB ficam:** o histórico da saga (OS Service), o de pagamentos (Billing), a linha do tempo da produção (Execução e Produção) e as movimentações de estoque (Management) continuam até os itens expirarem (180 dias).
- **Indicadores:** a exclusão não recalcula os indicadores; eles só são recalculados na próxima entrega.
- **Pagamento depois da exclusão:** se o cliente pagar uma cobrança pendente de uma OS excluída, o Billing grava o pagamento como `Aprovado`, mas não publica o `PagamentoAprovado` (o orçamento foi apagado). Sai um aviso no log, e o caso fica para tratamento manual.

## 3. Eventos desta saga

| Evento | De → para | Dados |
|---|---|---|
| `OrdemServicoAtualizada` | OS Service → Management (o Billing e o Execução e Produção recebem e ignoram) | `ordemServicoId`, `clienteId`, `veiculoId`, `servicoIds` |
| `OrdemServicoValidada` | Management → Billing e Execução e Produção | `ordemServicoId`, `clienteId`, `veiculoId`, `clienteEmail`, `estoqueSuficiente`, `servicos` e `valorTotal` |
| `OrdemServicoRejeitada` | Management → OS Service e Billing | `ordemServicoId`, `motivo` |
| `OrdemServicoExcluida` | OS Service → Management, Billing e Execução e Produção | `ordemServicoId` |

## 4. Pontos importantes

- **Sem ordem entre publicadores:** o `OrdemServicoValidada` vem da Management e o `OrdemServicoExcluida` vem do OS Service. Se a OS for excluída logo depois de aberta, os dois podem chegar ao Billing em qualquer ordem. O Execução e Produção se protege com o *tombstone*; no Billing, um `OrdemServicoValidada` que chega depois da exclusão recria a referência da OS.
- **Consistência eventual:** o `200` do `PUT` e o `204` do `DELETE` saem antes de os outros serviços atualizarem as cópias.

## 5. Como conferir

- **Atualização:** `GET /os/api/ordens-servico/{id}` mostra os dados novos; se a Management rejeitar, o acompanhamento mostra `Cancelada` e o `motivoCancelamento`.
- **Exclusão:** `GET /os/api/ordens-servico/{id}` responde 404, e `GET /execution/api/execucoes/{id}` mostra a etapa `ForaDaProducao`.
- **Collection do Postman do repo OS-SERVICE, pasta OrdensServico:** passos 08 (atualizar a OS), 16 (atualizar depois da mudança de status, 400), 20 (excluir) e 21 (OS removida, 404).
