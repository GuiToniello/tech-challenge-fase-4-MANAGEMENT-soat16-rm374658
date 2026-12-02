# ADR-009: Migrações Automáticas no Startup

**Status**: Aceita

**Contexto**:
Necessidade de garantir schema do banco atualizado ao iniciar a aplicação, sem intervenção manual.

**Decisão**:
- Método de extensão `ApplyMigrations()` no projeto `TechChallenge.Oficina.DB` (arquivo `Extensions.cs`).
- Chamado no `Program.cs` antes de iniciar o pipeline da API:
  ```csharp
  var app = builder.Build();
  app.Services.ApplyMigrations(); // Executa migrations pendentes
  app.UseSwagger();
  // ...
  app.Run();
  ```
- Usa `dbContext.Database.Migrate()` do EF Core.
- **Comportamento**:
  - Se nenhuma migration foi aplicada, cria tabelas.
  - Se migrations pendentes existem, aplica.
  - Se banco já está atualizado, não faz nada.

**Consequências**:
- ✅ Zero-config deployment (sem scripts SQL manual).
- ✅ Cria banco automaticamente se não existir, quando o usuário da connection string pode criar bancos, como no ambiente local (`docker-compose` ou um Postgres instalado na máquina). Na AWS, o usuário de cada serviço não tem `CREATEDB`: o banco e o usuário são criados antes pelo Job `DB/init` ([ADR-030](ADR-030-Instancia-RDS-Unica-com-Banco-por-Servico.md)), e as migrations criam as tabelas no startup.
- ✅ Garante consistência em múltiplos ambientes.
- ⚠ Em produção, recomenda-se validação prévia (dry-run).
