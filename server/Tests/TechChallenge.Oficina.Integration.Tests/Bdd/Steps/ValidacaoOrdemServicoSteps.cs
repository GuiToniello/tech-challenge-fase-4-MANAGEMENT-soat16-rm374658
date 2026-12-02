using Microsoft.EntityFrameworkCore;
using Moq;
using Reqnroll;
using TechChallenge.Oficina.Entities.Features.OrdensServico.Enums;
using TechChallenge.Oficina.Integration.Tests.Infrastructure;
using TechChallenge.Oficina.UseCases.Features.Eventos;
using TechChallenge.Oficina.UseCases.Features.Eventos.Contratos;
using Xunit;

namespace TechChallenge.Oficina.Integration.Tests.Bdd.Steps;

// Passos do ValidacaoOrdemServico.feature. O Reqnroll cria um IntegrationTestFixture por cenario (injecao de contexto) e o descarta no fim.
// Os cadastros vao pelos controllers, a OrdemServicoAberta chega pela EventosController (JSON do envelope SQS)
// e o que iria para a fila e conferido no mock do publicador.
[Binding]
public sealed class ValidacaoOrdemServicoSteps
{
    private readonly IntegrationTestFixture _fixture;
    private readonly Guid _ordemServicoId = Guid.NewGuid();
    private Guid _clienteId;
    private Guid _veiculoId;
    private Guid _outroClienteId;
    private Guid _insumoId;
    private Guid _servicoId;

    public ValidacaoOrdemServicoSteps(IntegrationTestFixture fixture) => _fixture = fixture;

    [Given(@"^um cliente com o e-mail ""([^""]*)"" e um veículo cadastrado para ele$")]
    public async Task DadoUmClienteComVeiculo(string email)
    {
        _clienteId = await CenarioOrdemServico.CriarClienteAsync(_fixture, "529.982.247-25", email);
        _veiculoId = await CenarioOrdemServico.CriarVeiculoAsync(_fixture, _clienteId, "ABC1D23", "12345678901");
    }

    // O insumo de 15 reais e o servico Troca de Vela sao os do CenarioOrdemServico
    [Given(@"^o serviço Troca de Vela usando (\d+) unidades de um insumo de 15 reais com (\d+) em estoque$")]
    public async Task DadoOServicoComInsumo(int quantidadeNoServico, int quantidadeEmEstoque)
    {
        _insumoId = await CenarioOrdemServico.CriarInsumoAsync(_fixture, quantidadeEmEstoque);
        _servicoId = await CenarioOrdemServico.CriarServicoAsync(_fixture, _insumoId, quantidadeNoServico);
    }

    [Given(@"^outro cliente com o e-mail ""([^""]*)"", sem veículo$")]
    public async Task DadoOutroClienteSemVeiculo(string email)
        => _outroClienteId = await CenarioOrdemServico.CriarClienteAsync(_fixture, "123.456.789-09", email);

    [When(@"^o OS Service publicar a OrdemServicoAberta com esse cliente, esse veículo e esse serviço$")]
    public Task QuandoAOrdemForAberta() => AbrirOrdemServicoAsync(_clienteId);

    [When(@"^o OS Service publicar a OrdemServicoAberta com o outro cliente e o veículo do primeiro$")]
    public Task QuandoAOrdemForAbertaComOVeiculoDeOutroCliente() => AbrirOrdemServicoAsync(_outroClienteId);

    [Then(@"^a Management deve publicar a OrdemServicoValidada com o serviço ""([^""]*)"" por (\d+) reais para o e-mail ""([^""]*)""$")]
    public void EntaoAManagementDevePublicarAValidacao(string servico, decimal valor, string email)
    {
        var evento = ObterValidacaoPublicada();

        Assert.Equal(_clienteId, evento.ClienteId);
        Assert.Equal(_veiculoId, evento.VeiculoId);
        Assert.Equal(email, evento.ClienteEmail);
        Assert.Equal([new ServicoValidado(_servicoId, servico, valor)], evento.Servicos);
        Assert.Equal(valor, evento.ValorTotal);
    }

    [Then(@"^o evento deve indicar estoque (suficiente|insuficiente)$")]
    public void EntaoOEventoDeveIndicarOEstoque(string estoque)
        => Assert.Equal(estoque == "suficiente", ObterValidacaoPublicada().EstoqueSuficiente);

    [Then(@"^a OS deve ficar registrada na Management com o status (\w+)$")]
    public async Task EntaoAOsDeveFicarRegistrada(StatusOrdemServico status)
    {
        var referencia = await _fixture.ObterContexto().OrdensServicoReferencias.SingleAsync(ordem => ordem.Id == _ordemServicoId);
        Assert.Equal(status, referencia.Status);
    }

    [Then(@"^o estoque do insumo deve continuar com (\d+) unidades$")]
    public async Task EntaoOEstoqueDeveContinuarCom(int quantidade)
        => Assert.Equal(quantidade, (await _fixture.ObterContexto().Insumos.SingleAsync(insumo => insumo.Id == _insumoId)).QuantidadeDisponivel);

    [Then(@"^a Management deve publicar a OrdemServicoRejeitada com o motivo ""([^""]*)""$")]
    public void EntaoAManagementDevePublicarARejeicao(string motivo)
        => _fixture.EventosPublisherMock.Verify(p => p.PublicarAsync(
            new OrdemServicoRejeitada(_ordemServicoId, motivo),
            _ordemServicoId,
            It.IsAny<CancellationToken>()), Times.Once);

    [Then(@"^nenhuma OrdemServicoValidada deve ser publicada$")]
    public void EntaoNenhumaValidacaoDeveSerPublicada()
        => _fixture.EventosPublisherMock.Verify(p => p.PublicarAsync(
            It.IsAny<OrdemServicoValidada>(), It.IsAny<Guid>(), It.IsAny<CancellationToken>()), Times.Never);

    [Then(@"^nenhuma OS deve ficar registrada na Management$")]
    public async Task EntaoNenhumaOsDeveFicarRegistrada()
        => Assert.Empty(await _fixture.ObterContexto().OrdensServicoReferencias.ToListAsync());

    private async Task AbrirOrdemServicoAsync(Guid clienteId)
        => Assert.Equal(
            ResultadoProcessamentoEvento.Processado,
            await CenarioOrdemServico.AbrirOrdemServicoAsync(_fixture, _ordemServicoId, clienteId, _veiculoId, _servicoId));

    // A OrdemServicoValidada desta OS que foi para o publicador (uma so)
    private OrdemServicoValidada ObterValidacaoPublicada()
        => Assert.Single(_fixture.EventosPublisherMock.Invocations
            .Where(invocacao => invocacao.Method.Name == "PublicarAsync" && Equals(invocacao.Arguments[1], _ordemServicoId))
            .Select(invocacao => invocacao.Arguments[0])
            .OfType<OrdemServicoValidada>());
}
