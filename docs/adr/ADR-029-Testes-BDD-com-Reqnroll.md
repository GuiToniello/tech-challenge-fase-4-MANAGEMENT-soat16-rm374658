# ADR-029: Testes BDD com Reqnroll

**Status**: Aceita (fase 4). Vale para os quatro serviços: a Management, neste monorepo, e o OS Service, o Billing e o Execução e Produção, nos repositórios OS-SERVICE, BILLING e EXECUTION.

**Resumo**:
Cada serviço tem um fluxo descrito em Gherkin, em português, e executado como teste automatizado pelo **Reqnroll** (`Reqnroll.xUnit`), dentro do projeto de testes de integração que já existia. Os cenários usam o mesmo fixture dos testes de integração (DI real, banco em memória e mocks só nas fronteiras) e rodam no `dotnet test` e no `build-test` do CI, sem mudar a pipeline.

> As ADRs e RFCs são numeradas em sequência única entre este monorepo e os repositórios [OS-SERVICE](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658), [BILLING](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658), [EXECUTION](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658) e [LAMBDA](https://github.com/GuiToniello/tech-challenge-fase-4-LAMBDA-soat16-rm374658). O índice das decisões está no [docs/arquitetura.md](../arquitetura.md#5-decisões-de-arquitetura-rfcs-e-adrs).

**Contexto**:
- A fase 4 pede pelo menos um fluxo completo testado com BDD (*Behavior-Driven Development*): o comportamento descrito em linguagem de negócio, no formato Dado/Quando/Então, e executado como teste.
- Os quatro serviços já tinham testes de unidade e de integração com xUnit 2.9, Moq e EF Core InMemory.
  - Os de integração montam a DI real (use cases, gateways, controllers e adapters) num `IntegrationTestFixture` e simulam só as fronteiras:
    - a fila SQS: o controller de eventos recebe o JSON do envelope, e o publicador é um mock;
    - o DynamoDB: um histórico em memória;
    - no Billing, o Mercado Pago: o gateway simulado.
- Nenhum repositório tinha ferramenta de BDD. Com o xUnit puro, dá para nomear os testes no estilo Dado/Quando/Então, mas não há uma especificação legível por quem não é dev.

**Decisão**:

1. **Reqnroll**: o pacote `Reqnroll.xUnit` 3.3.4, o adaptador do xUnit v2, na mesma versão nos quatro serviços.
   - É uma linha no `.csproj` do projeto de integração.
   - O pacote traz o runtime e o gerador do código dos `.feature`.
2. **Um fluxo por serviço**, com três cenários: o fluxo completo e dois alternativos.

   | Serviço | Feature | Cenários |
   |---|---|---|
   | Management | [ValidacaoOrdemServico.feature](../../server/Tests/TechChallenge.Oficina.Integration.Tests/Bdd/Features/ValidacaoOrdemServico.feature) | OS válida, validada com os serviços precificados; OS sem estoque, validada sem bloquear a saga; veículo de outro cliente, OS rejeitada |
   | OS Service | [CicloDeVidaOrdemServico.feature](https://github.com/GuiToniello/tech-challenge-fase-4-OS-SERVICE-soat16-rm374658/blob/main/server/Tests/TechChallenge.Oficina.OsService.Integration.Tests/Bdd/Features/CicloDeVidaOrdemServico.feature) | ciclo completo até `Entregue`; rejeição pela Management, que cancela a OS (compensação); evento repetido, ignorado sem nova publicação |
   | Billing | [OrcamentoPagamento.feature](https://github.com/GuiToniello/tech-challenge-fase-4-BILLING-soat16-rm374658/blob/main/server/Tests/TechChallenge.Oficina.Billing.Integration.Tests/Bdd/Features/OrcamentoPagamento.feature) | orçamento aprovado e pago; orçamento recusado; sem estoque, o orçamento não é gerado |
   | Execução e Produção | [FluxoProducao.feature](https://github.com/GuiToniello/tech-challenge-fase-4-EXECUTION-AND-PRODUCTION-soat16-rm374658/blob/main/server/Tests/TechChallenge.Oficina.Execution.Integration.Tests/Bdd/Features/FluxoProducao.feature) | da validação à finalização, passando pela fila; finalizar sem iniciar, ação recusada; finalização repetida antes da confirmação do OS Service |

3. **Onde e como**:
   - **Pastas:** o `.feature` fica em `Bdd/Features/` e os passos, em C#, em `Bdd/Steps/`, no projeto `*.Integration.Tests`. Não há projeto novo.
   - **Idioma:** Gherkin em português, com `# language: pt-BR` (Funcionalidade, Contexto, Cenário, Dado, Quando, Então e E).
   - **Fixture:** a classe dos passos recebe o `IntegrationTestFixture` no construtor, pela injeção de contexto do Reqnroll. Cada cenário ganha um fixture novo, descartado no fim.
   - **Entradas e saídas:** as mesmas dos testes de integração:
     - os endpoints, no papel das chamadas HTTP;
     - o controller de eventos, no papel da mensagem do SQS;
     - o mock do publicador, para conferir os eventos publicados.
   - **Tag:** a tag `@bdd` em cada cenário vira o *trait* `Category=bdd`, então `dotnet test --filter "Category=bdd"` roda só os cenários.
4. **Sem mudança na pipeline**:
   - o `dotnet test` da solução, no `build-test`, já roda os cenários;
   - o SonarQube Cloud já exclui os projetos de teste da análise.

**Motivos**:
1. **Gherkin em português e executável**: o cenário é a especificação, e um comportamento que muda no código faz o cenário falhar no build.
2. **Poucas alterações**: um pacote por serviço, sem projeto novo nem infraestrutura. Os passos reaproveitam o fixture e os helpers dos testes de integração.
3. **Roda sobre o xUnit que já existe**: os cenários viram testes xUnit comuns, no mesmo `dotnet test`, no mesmo relatório e na mesma pipeline.
4. **Open source e mantido**: o Reqnroll é o sucessor do SpecFlow, com a mesma sintaxe.

**Consequências**:
- ✅ O fluxo principal de cada serviço fica descrito em linguagem de negócio e é verificado em cada PR.
- ✅ Nenhuma infraestrutura nova: os cenários não usam banco, fila nem serviço externo.
- ✅ O padrão é o mesmo nos quatro serviços.
- ⚠ **Não é teste ponta a ponta**: cada serviço é testado sozinho, com as fronteiras simuladas. O fluxo com os quatro serviços juntos continua na pasta Saga da collection do Postman do repo OS-SERVICE.
- ⚠ **Código gerado no build**: o Reqnroll gera um `.feature.cs` ao lado de cada `.feature`, que fica fora do Git (`*.feature.cs` no `.gitignore`).
- ⚠ **Passo sem binding não falha**: o Reqnroll marca o cenário como ignorado. Ao mudar um `.feature`, é preciso conferir que o resultado tem 0 ignorados.
- ⚠ **Cultura pt-BR**: o Reqnroll lê os argumentos dos passos em pt-BR, então os decimais levam vírgula, como `389,90`.
- ⚠ **O Reqnroll registra o próprio *test framework* do xUnit** no assembly de integração. Os testes que já existiam nesse projeto continuam rodando sob ele.

**Quando revisitar**:
- na migração para o xUnit v3, quando o pacote passa a ser o `Reqnroll.xunit.v3`;
- se os cenários precisarem de infraestrutura real, por exemplo PostgreSQL e SQS em contêineres, com Testcontainers.

**Alternativas Rejeitadas**:
- SpecFlow:
  - rejeitada porque foi descontinuado; o Reqnroll é o sucessor, com a mesma sintaxe.
- LightBDD ou BDDfy:
  - rejeitadas porque o cenário fica em C#, sem Gherkin, e não há uma especificação legível fora do código.
- xUnit puro, com os nomes dos testes no estilo Dado/Quando/Então:
  - rejeitada porque é só uma convenção de nomes, sem uma especificação executável.
- Um projeto de testes BDD separado em cada serviço:
  - rejeitada porque duplicaria o fixture e os helpers e somaria mais um projeto em cada solução.
- A collection do Postman como BDD:
  - rejeitada porque precisa dos quatro serviços e do *broker* no ar e não roda no `build-test`.

**Relacionados**: [ADR-001](ADR-001-Clean-Architecture.md) (as camadas que os passos atravessam), [ADR-020](ADR-020-Eventos-com-SQS-e-Saga-Coreografada.md) (os eventos que os cenários simulam), [ADR-028](ADR-028-Saga-Coreografada-em-vez-de-Orquestrada.md) e a documentação da saga em [docs/saga](../saga/visao-geral-saga.md), da qual cada feature cobre um trecho.
