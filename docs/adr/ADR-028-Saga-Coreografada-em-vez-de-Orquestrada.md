# ADR-028: Saga Coreografada em vez de Orquestrada

**Status**: Aceita (fase 4). Complementa a [ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md), que define o contrato da saga (filas, envelope, eventos, idempotência e DLQ), e a [RFC-004](../rfc/RFC-004-Comunicacao-entre-Microsservicos.md), que comparou as opções quando a saga tinha dois serviços. A saga está documentada em [docs/saga](../saga/visao-geral-saga.md).

**Resumo**:
A saga da ordem de serviço, que passa por quatro serviços (OS Service, Management, Billing e Execução e Produção), é **coreografada**: cada serviço grava a sua parte e publica um evento do que fez, e os outros reagem. Não há um orquestrador central mandando cada serviço executar um passo. O motivo principal é **evitar um ponto central por onde passariam todos os passos de todas as OS**, que pode se tornar gargalo e ponto único de falha. O custo (um fluxo espalhado pelos serviços, sem um lugar único com o estado da saga) é compensado pela documentação da saga em `docs/saga` e pelos rastros nos logs e nos históricos de cada serviço.

> As ADRs e RFCs são numeradas em sequência única entre este monorepo e os repositórios [OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658), [BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658), [EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658) e [LAMBDA](https://github.com/GuiToniello/tech-challenge-fase-4-LAMBDA-soat16-rm374658). O índice das decisões está no [docs/arquitetura.md](../arquitetura.md#5-decisões-de-arquitetura-rfcs-e-adrs).

**Contexto**:
- A OS atravessa quatro serviços, cada um com o próprio banco: é aberta no OS Service, validada na Management, orçada e paga no Billing e diagnosticada e executada no Execução e Produção. Sem uma transação que abranja os quatro bancos, o fluxo é uma saga: uma sequência de transações locais, com compensação quando um passo não pode seguir.
- Uma saga precisa de coordenação, e há dois estilos:
  - **Orquestração:** um coordenador (um serviço dedicado, um dos serviços ou o AWS Step Functions) conhece os passos, envia um comando a cada serviço, espera a resposta e guarda o estado de cada saga.
  - **Coreografia:** cada serviço publica eventos do que fez e reage aos eventos dos outros. Não há coordenador.
- A RFC-004 escolheu a coreografia quando a saga tinha dois serviços ("Com dois serviços, a coreografia é mais simples do que um orquestrador"). Com a entrada do Billing ([ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md)) e do Execução e Produção ([ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md)), a orquestração foi rejeitada de novo, caso a caso. Esta ADR registra a decisão para a saga inteira, com os quatro serviços.
- O ambiente é pequeno e de estudo: 2 nós t3.small (até 22 pods), HPA de 1 a 2 pods por API ([ADR-016](ADR-016-Escalabilidade-com-HPA.md)), custo perto de zero e o ambiente destruído depois da demonstração. As filas SQS FIFO, uma de entrada por serviço, já existem ([ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md)).

**Decisão**:

1. **A saga da OS é coreografada**: nenhum serviço comanda outro.
   - Cada passo é uma transação local no banco do próprio serviço, seguida da publicação de um evento.
   - Os eventos são **fatos consumados** ("algo aconteceu": `OrdemServicoAberta`, `OrcamentoGerado`, `PagamentoAprovado`, `ExecucaoFinalizada`), nunca comandos ("faça isto").
   - Cada serviço decide sozinho o que fazer com cada evento que recebe: tratar ou ignorar.

2. **O OS Service é o dono do status, não um orquestrador**: ele é o único que muda o status da OS, mas só reage. Muda o status ao consumir os eventos do Billing, do Execução e Produção e da Management (ou na entrega, pela rota dele) e avisa todos com o `OrdemServicoStatusAlterado`. Ele não sabe como o orçamento é gerado, como o pagamento é conferido nem como a execução acontece.

3. **Compensação por evento**: quando a Management rejeita a OS (cadastro inexistente), ela publica `OrdemServicoRejeitada`, e o OS Service cancela a OS. Não há coordenador desfazendo os passos.

4. **A visão do fluxo inteiro fica na documentação e nos rastros**:
   - a pasta [docs/saga](../saga/visao-geral-saga.md) descreve cada saga: passos, eventos, diagramas, compensações e falhas;
   - cada OS pode ser seguida pelo `OrdemServicoId` nos logs dos quatro serviços e nos históricos no DynamoDB ([ADR-024](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-024-Historico-de-Pagamentos-no-DynamoDB.md), [ADR-025](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-025-Linha-do-Tempo-da-Producao-no-DynamoDB.md), [ADR-026](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-026-Historico-da-Saga-no-DynamoDB.md) e [ADR-027](ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md)).

5. **Regras para a coreografia continuar simples**:
   - só o OS Service muda o status da OS;
   - cada serviço publica só eventos do próprio domínio;
   - um passo novo entra como um novo consumidor de eventos que já existem (ou como um evento novo de quem é dono daquele passo), sem mudar a lógica de quem publica. Só a lista de filas de destino de quem publica muda (*fan-out* no publicador, ADR-020).

**Motivos**:

1. **Sem ponto central e sem gargalo** (o motivo principal): num orquestrador, todo passo de toda OS passaria por um único componente. Ele receberia cada resposta, decidiria o próximo passo e enviaria o próximo comando. Com mais OS ao mesmo tempo, ele seria o primeiro a saturar, e escalá-lo exigiria manter o estado de cada saga consistente entre as réplicas. Na coreografia, o trabalho se divide entre os quatro serviços, e cada um consome a própria fila no próprio ritmo, com o próprio HPA.
2. **Sem ponto único de falha**: se o orquestrador cair, todas as sagas param. Na coreografia, se um serviço cai, só os passos dele esperam: os eventos ficam na fila dele até ele voltar, e os outros seguem trabalhando. Por exemplo, o Billing continua gerando orçamentos com o Execução e Produção fora do ar.
3. **Menos acoplamento**: um orquestrador precisaria conhecer os passos, as rotas (ou comandos) e as regras dos quatro serviços (RFC-004). Na coreografia, cada serviço conhece só os contratos dos eventos que publica e consome.
4. **Evolução por adição**: o Billing e o Execução e Produção entraram na saga consumindo eventos que já existiam (`OrdemServicoValidada` e `OrdemServicoStatusAlterado`) e publicando os seus, sem um coordenador central para reescrever.
5. **Infraestrutura mínima e custo**: a saga usa só as filas SQS que já existem. Um orquestrador seria mais um serviço com banco para guardar o estado das sagas (mais pods num cluster limitado) ou mais um serviço da AWS (Step Functions) para criar, pagar e integrar.

**Consequências**:
- ✅ Nenhum componente central por onde passam todas as OS: não há gargalo nem ponto único de falha na coordenação.
- ✅ Cada serviço escala e falha sozinho: uma fila parada só atrasa os passos daquele serviço.
- ✅ Baixo acoplamento: os serviços dependem dos contratos dos eventos, e não das rotas nem das regras dos outros.
- ✅ Custo e infraestrutura mínimos: só as filas que já existem.
- ✅ Novos participantes entram consumindo eventos que já existem, como aconteceu com o Billing e o Execução e Produção.
- ⚠ **Fluxo espalhado:** não há um lugar no código com a saga inteira. Para entender o fluxo, é preciso juntar o que cada serviço faz, e por isso existe a pasta [docs/saga](../saga/visao-geral-saga.md).
- ⚠ **Sem estado único da saga:** "em que passo está a OS" é respondido pelo status no OS Service e pelos rastros (logs pelo `OrdemServicoId` e históricos no DynamoDB), e não por uma tabela de sagas ([08-rastreabilidade.md](../saga/08-rastreabilidade.md)).
- ⚠ **Compensações e falhas distribuídas:** cada serviço trata a sua parte. Uma publicação perdida pode deixar a OS parada até um tratamento manual ([06-compensacoes-e-falhas.md](../saga/06-compensacoes-e-falhas.md)); a ADR-020 aceita esse risco, com o *transactional outbox* como evolução.
- ⚠ **Prazos são mais difíceis:** sem um coordenador com temporizador, não há como, por exemplo, cancelar sozinha uma OS sem pagamento depois de alguns dias. Isso exigiria uma peça nova que reagisse ao tempo.
- ⚠ **Teste ponta a ponta exige os quatro serviços:** a pasta Saga da collection do Postman do repo OS-SERVICE testa o fluxo inteiro, com as quatro APIs no mesmo *broker*.
- ⚠ **Risco de ciclos com mais passos:** eventos que disparam eventos podem formar ciclos ou cascatas. As regras do item 5 da decisão evitam isso hoje.
- ⚠ **Quem publica conhece as filas de destino:** com o *fan-out* no publicador, cada serviço lista as filas de quem consome os seus eventos, e um novo consumidor muda essa lista (ADR-020).

**Quando revisitar**:
- se a saga ganhar muitos passos com regras que dependam de vários serviços ao mesmo tempo;
- se for preciso controlar prazos entre os passos ou fazer compensações em sequência (por exemplo, estornar o pagamento, devolver o estoque e tirar a OS da produção, nessa ordem);
- se for preciso responder, num lugar só, o estado de todas as sagas em andamento.

Nesses casos, a orquestração pode entrar só na parte que precisar (por exemplo, com o AWS Step Functions), mantendo a coreografia no resto.

**Alternativas Rejeitadas**:
- Um serviço orquestrador dedicado, com banco próprio para o estado das sagas:
  - rejeitada porque seria justamente o ponto central que esta ADR quer evitar: gargalo e ponto único de falha da saga, acoplado às regras dos outros quatro serviços, e mais um serviço com banco, pods e pipeline no cluster limitado.
- O OS Service como orquestrador:
  - rejeitada porque juntaria no serviço mais usado a coordenação de todos: ele passaria a conhecer o orçamento, o pagamento, o estoque e a produção, e toda a saga dependeria dele. Hoje ele só reage aos eventos e cuida do status (ADR-020 e RFC-004).
- AWS Step Functions:
  - rejeitada porque seria mais um serviço da AWS para criar, pagar e integrar: cada passo chamaria a API de um serviço ou usaria *callbacks*, e o estado da saga ficaria fora dos serviços. Localmente, exigiria um emulador. Não traz ganho para um fluxo com estes passos (RFC-004).
- Híbrido, orquestrando só o orçamento e o pagamento:
  - rejeitada porque traria dois estilos de coordenação para manter, sem um problema atual que só a orquestração resolva.

**Relacionados**: [ADR-014](ADR-014-Observabilidade-com-Datadog.md), [ADR-016](ADR-016-Escalabilidade-com-HPA.md), [ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md), [ADR-027](ADR-027-Historico-de-Movimentacoes-de-Estoque-no-DynamoDB.md) e [RFC-004](../rfc/RFC-004-Comunicacao-entre-Microsservicos.md) (este repo), [ADR-019](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-019-OS-Service-Microsservico-com-Banco-Proprio.md) e [ADR-026](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/docs/adr/ADR-026-Historico-da-Saga-no-DynamoDB.md) (repo OS-SERVICE), [ADR-021](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-021-Billing-Service-Orcamento-e-Pagamentos-com-Banco-Proprio.md), [ADR-022](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-022-Pagamentos-com-Mercado-Pago.md) e [ADR-024](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/docs/adr/ADR-024-Historico-de-Pagamentos-no-DynamoDB.md) (repo BILLING), [ADR-023](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-023-Execucao-e-Producao-Fila-de-Execucao-e-Status-por-Eventos.md) e [ADR-025](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/docs/adr/ADR-025-Linha-do-Tempo-da-Producao-no-DynamoDB.md) (repo EXECUTION), e a documentação da saga em [docs/saga](../saga/visao-geral-saga.md).
