-- =====================================================================
-- 01 · SCHEMA
-- Sincronizador de estoque multicanal (demo)
-- Multi-tenant: toda tabela de negócio carrega tenant_id.
-- FKs compostas (tenant_id, id) impedem ligar registros de lojas diferentes.
-- =====================================================================

create extension if not exists pgcrypto;

create type public.papel_app  as enum ('dono', 'operador', 'visualizador');
create type public.canal_tipo as enum ('mercado_livre', 'shopee', 'loja_propria');
create type public.job_status as enum ('pendente', 'processando', 'sucesso', 'erro', 'morto');

-- Lojas (tenants)
create table public.tenants (
  id         uuid primary key default gen_random_uuid(),
  nome       text not null,
  demo       boolean not null default true,
  criado_em  timestamptz not null default now()
);

-- Quem pertence a qual loja, e com qual papel
create table public.memberships (
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  user_id    uuid not null references auth.users(id)     on delete cascade,
  papel      public.papel_app not null,
  criado_em  timestamptz not null default now(),
  primary key (tenant_id, user_id)
);
create index on public.memberships (user_id);

-- Canais de venda (marketplaces)
create table public.canais (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  nome        text not null,
  tipo        public.canal_tipo not null,
  ativo       boolean not null default true,
  taxa_falha  numeric(3,2) not null default 0 check (taxa_falha between 0 and 1), -- só para simular instabilidade da API
  unique (tenant_id, id)
);

-- Produtos com o estoque central (fonte da verdade)
create table public.produtos (
  id             uuid primary key default gen_random_uuid(),
  tenant_id      uuid not null references public.tenants(id) on delete cascade,
  sku            text not null,
  nome           text not null,
  preco          numeric(12,2) not null check (preco >= 0),
  estoque        integer not null default 0 check (estoque >= 0),
  atualizado_em  timestamptz not null default now(),
  unique (tenant_id, sku),
  unique (tenant_id, id)
);

-- Anúncio de um produto em um canal, com o estoque que o canal está mostrando
create table public.anuncios (
  id                 uuid primary key default gen_random_uuid(),
  tenant_id          uuid not null,
  produto_id         uuid not null,
  canal_id           uuid not null,
  codigo_externo     text not null,
  estoque_publicado  integer not null default 0,
  status             text not null default 'sincronizado'
                     check (status in ('sincronizado', 'pendente', 'erro')),
  sincronizado_em    timestamptz,
  unique (produto_id, canal_id),
  unique (tenant_id, id),
  foreign key (tenant_id, produto_id) references public.produtos(tenant_id, id) on delete cascade,
  foreign key (tenant_id, canal_id)   references public.canais(tenant_id, id)   on delete cascade
);

-- Pedidos que chegam dos canais
create table public.pedidos (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null,
  canal_id    uuid not null,
  produto_id  uuid not null,
  quantidade  integer not null check (quantidade > 0),
  criado_por  uuid default auth.uid(),
  criado_em   timestamptz not null default now(),
  foreign key (tenant_id, produto_id) references public.produtos(tenant_id, id) on delete cascade,
  foreign key (tenant_id, canal_id)   references public.canais(tenant_id, id)   on delete cascade
);
create index on public.pedidos (tenant_id, criado_em desc);

-- Histórico de toda movimentação de estoque (auditoria)
create table public.movimentos_estoque (
  id          bigint generated always as identity primary key,
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  produto_id  uuid not null references public.produtos(id) on delete cascade,
  delta       integer not null,
  saldo       integer not null,
  motivo      text not null,
  pedido_id   uuid references public.pedidos(id) on delete set null,
  criado_por  uuid,
  criado_em   timestamptz not null default now()
);
create index on public.movimentos_estoque (tenant_id, criado_em desc);

-- Fila de sincronização: um job por anúncio que precisa receber o estoque novo
create table public.sync_jobs (
  id                 bigint generated always as identity primary key,
  tenant_id          uuid not null references public.tenants(id) on delete cascade,
  anuncio_id         uuid not null references public.anuncios(id) on delete cascade,
  estoque_alvo       integer not null,
  status             public.job_status not null default 'pendente',
  tentativas         integer not null default 0,
  max_tentativas     integer not null default 5,
  proxima_tentativa  timestamptz not null default now(),
  ultimo_erro        text,
  criado_em          timestamptz not null default now(),
  atualizado_em      timestamptz not null default now()
);
-- Só pode existir UM job aberto por anúncio: vendas seguidas atualizam o mesmo job (deduplicação)
create unique index sync_jobs_um_aberto_por_anuncio
  on public.sync_jobs (anuncio_id) where status in ('pendente', 'erro');
create index on public.sync_jobs (status, proxima_tentativa);
create index on public.sync_jobs (tenant_id, criado_em desc);

-- Log do worker
create table public.sync_logs (
  id         bigint generated always as identity primary key,
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  job_id     bigint references public.sync_jobs(id) on delete cascade,
  nivel      text not null check (nivel in ('info', 'aviso', 'erro')),
  mensagem   text not null,
  criado_em  timestamptz not null default now()
);
create index on public.sync_logs (tenant_id, criado_em desc);
