-- =====================================================================
-- 02 · SEGURANÇA: helpers, GRANTs e RLS
-- Camada 1: GRANT diz QUAIS operações e colunas o papel do Postgres pode tocar.
-- Camada 2: RLS diz QUAIS LINHAS o usuário enxerga (só as da loja dele)
--           e o papel da aplicação (dono / operador / visualizador) decide o que pode mudar.
-- Camada 3: triggers guardam regras que nem GRANT nem RLS expressam (ex.: preço só o dono).
-- =====================================================================

-- Schema privado: não é exposto pela API REST
create schema if not exists privado;
grant usage on schema privado to authenticated;

-- Lojas do usuário logado. SECURITY DEFINER evita recursão de RLS em memberships.
create or replace function privado.minhas_lojas()
returns setof uuid
language sql stable security definer set search_path = ''
as $$
  select m.tenant_id from public.memberships m where m.user_id = auth.uid()
$$;

-- O usuário tem um desses papéis nesta loja?
create or replace function privado.tem_papel(p_tenant uuid, p_papeis public.papel_app[])
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.memberships m
    where m.tenant_id = p_tenant and m.user_id = auth.uid() and m.papel = any (p_papeis)
  )
$$;

revoke all on function privado.minhas_lojas()                        from public, anon;
revoke all on function privado.tem_papel(uuid, public.papel_app[])   from public, anon;
grant execute on function privado.minhas_lojas()                      to authenticated;
grant execute on function privado.tem_papel(uuid, public.papel_app[]) to authenticated;

-- ---------------------------------------------------------------------
-- GRANTs: o Supabase dá tudo para anon/authenticated por padrão. Aqui a gente fecha
-- e reabre só o necessário. anon não toca em nada.
-- ---------------------------------------------------------------------
revoke all on all tables in schema public from anon, authenticated;

grant select on all tables in schema public to authenticated;

grant insert                      on public.pedidos  to authenticated;  -- registrar venda
grant insert, delete              on public.produtos to authenticated;  -- cadastro (RLS restringe ao dono)
grant update (estoque, preco, nome) on public.produtos to authenticated; -- GRANT por coluna: sku e tenant_id são imutáveis
grant update (ativo, taxa_falha)  on public.canais   to authenticated;  -- só esses campos do canal

-- sync_jobs, sync_logs, anuncios e movimentos: só leitura para o usuário.
-- Quem escreve são os triggers e o worker (service_role).

-- ---------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------
alter table public.tenants            enable row level security;
alter table public.memberships        enable row level security;
alter table public.canais             enable row level security;
alter table public.produtos           enable row level security;
alter table public.anuncios           enable row level security;
alter table public.pedidos            enable row level security;
alter table public.movimentos_estoque enable row level security;
alter table public.sync_jobs          enable row level security;
alter table public.sync_logs          enable row level security;

-- Leitura: só dados das lojas do usuário (vale para os três papéis)
create policy "ler minha loja" on public.tenants
  for select to authenticated using (id in (select privado.minhas_lojas()));
create policy "ver equipe da minha loja" on public.memberships
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler canais" on public.canais
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler produtos" on public.produtos
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler anuncios" on public.anuncios
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler pedidos" on public.pedidos
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler movimentos" on public.movimentos_estoque
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler fila" on public.sync_jobs
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));
create policy "ler log" on public.sync_logs
  for select to authenticated using (tenant_id in (select privado.minhas_lojas()));

-- Escrita por papel
create policy "dono e operador registram venda" on public.pedidos
  for insert to authenticated
  with check (privado.tem_papel(tenant_id, '{dono,operador}') and criado_por = auth.uid());

create policy "dono e operador ajustam produto" on public.produtos
  for update to authenticated
  using      (privado.tem_papel(tenant_id, '{dono,operador}'))
  with check (privado.tem_papel(tenant_id, '{dono,operador}'));

create policy "dono cadastra produto" on public.produtos
  for insert to authenticated with check (privado.tem_papel(tenant_id, '{dono}'));

create policy "dono remove produto" on public.produtos
  for delete to authenticated using (privado.tem_papel(tenant_id, '{dono}'));

create policy "dono configura canal" on public.canais
  for update to authenticated
  using      (privado.tem_papel(tenant_id, '{dono}'))
  with check (privado.tem_papel(tenant_id, '{dono}'));
