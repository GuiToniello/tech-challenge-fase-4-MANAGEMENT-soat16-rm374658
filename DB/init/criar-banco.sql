-- Banco e usuario de um servico na instancia RDS unica (ADR-030). Roda com o usuario master, uma vez
-- por servico, pelo Job oficina-db-init (job.yml), com as variaveis do psql banco, usuario e senha.
-- Idempotente: roda a cada K8s Apply da MANAGEMENT. Nao imprime a senha (VERBOSITY terse, sem echo).
\set ON_ERROR_STOP on
\set VERBOSITY terse
-- Sem os NOTICEs das reexecucoes (por exemplo, "role ... has already been granted membership")
SET client_min_messages = warning;

-- 1. Usuario do servico, so com LOGIN. NOSUPERUSER, NOCREATEDB e NOCREATEROLE ja sao os padroes do
--    CREATE ROLE, e no RDS o master (que nao e superusuario) nem pode citar SUPERUSER num ALTER ROLE.
--    O CONNECTION LIMIT impede que um servico esgote as conexoes da instancia dos outros.
--    CREATE ROLE e CREATE DATABASE nao tem IF NOT EXISTS: o \gset guarda o resultado da consulta numa
--    variavel do psql, e o \if so roda o CREATE quando o usuario (ou, no passo 3, o banco) ainda nao existe.
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'usuario') AS criar_usuario \gset
\if :criar_usuario
CREATE ROLE :"usuario" LOGIN;
\endif
ALTER ROLE :"usuario" WITH LOGIN CONNECTION LIMIT 20 PASSWORD :'senha';

-- 2. O master vira membro do usuario: no RDS ele so cria banco com OWNER de um papel do qual e membro.
--    E tambem o que mantem a Lambda (repo LAMBDA, usuario master) lendo a tabela clientes.
GRANT :"usuario" TO CURRENT_USER;

-- 3. Banco do servico, com o usuario como dono. O ALTER cobre o banco oficina, que o RDS cria com o
--    master como dono.
SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname = :'banco') AS criar_banco \gset
\if :criar_banco
CREATE DATABASE :"banco" OWNER :"usuario";
\endif
ALTER DATABASE :"banco" OWNER TO :"usuario";

-- 4. So o dono conecta: os outros usuarios recebem "permission denied for database".
REVOKE ALL ON DATABASE :"banco" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"banco" TO :"usuario";

-- 5. O schema public do banco e do usuario: e nele que as migrations do servico criam as tabelas.
\connect :"banco"
ALTER SCHEMA public OWNER TO :"usuario";

-- 6. Tabelas que o master criou antes da ADR-030 passam para o usuario do servico: ate ela, a Management
--    API rodava as migrations com o master, e as tabelas do banco oficina ficaram dele. O ALTER TABLE leva
--    junto os indices e as sequences das colunas identity. Num banco novo nao ha nenhuma, e nada roda.
SELECT format('ALTER TABLE %s OWNER TO %I', c.oid::regclass, :'usuario')
  FROM pg_class c
 WHERE c.relnamespace = 'public'::regnamespace
   AND c.relkind IN ('r', 'p')
   AND c.relowner = (SELECT oid FROM pg_roles WHERE rolname = current_user) \gexec
