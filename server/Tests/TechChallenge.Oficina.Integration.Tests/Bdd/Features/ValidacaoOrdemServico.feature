# language: pt-BR
Funcionalidade: Validação da ordem de serviço aberta
  Como Management, dona dos cadastros de clientes, veículos, serviços e insumos,
  quero validar cada ordem de serviço aberta no OS Service
  para que o Billing receba os serviços precificados ou a saga seja compensada.

  Contexto:
    Dado um cliente com o e-mail "cliente@email.com" e um veículo cadastrado para ele

  @bdd
  Cenário: OS com dados válidos é validada com os serviços precificados
    Dado o serviço Troca de Vela usando 4 unidades de um insumo de 15 reais com 20 em estoque
    Quando o OS Service publicar a OrdemServicoAberta com esse cliente, esse veículo e esse serviço
    Então a Management deve publicar a OrdemServicoValidada com o serviço "Troca de Vela" por 60 reais para o e-mail "cliente@email.com"
    E o evento deve indicar estoque suficiente
    E a OS deve ficar registrada na Management com o status Recebida
    E o estoque do insumo deve continuar com 20 unidades

  @bdd
  Cenário: OS sem estoque suficiente é validada sem bloquear a saga
    Dado o serviço Troca de Vela usando 4 unidades de um insumo de 15 reais com 2 em estoque
    Quando o OS Service publicar a OrdemServicoAberta com esse cliente, esse veículo e esse serviço
    Então a Management deve publicar a OrdemServicoValidada com o serviço "Troca de Vela" por 60 reais para o e-mail "cliente@email.com"
    E o evento deve indicar estoque insuficiente
    E o estoque do insumo deve continuar com 2 unidades

  @bdd
  Cenário: OS com veículo de outro cliente é rejeitada
    Dado o serviço Troca de Vela usando 4 unidades de um insumo de 15 reais com 20 em estoque
    E outro cliente com o e-mail "outro@email.com", sem veículo
    Quando o OS Service publicar a OrdemServicoAberta com o outro cliente e o veículo do primeiro
    Então a Management deve publicar a OrdemServicoRejeitada com o motivo "O veiculo informado deve estar vinculado ao cliente da ordem de servico."
    E nenhuma OrdemServicoValidada deve ser publicada
    E nenhuma OS deve ficar registrada na Management
