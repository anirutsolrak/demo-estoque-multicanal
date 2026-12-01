-- =====================================================================
-- 03 · TRIGGERS: regras de negócio dentro do banco
-- Venda entra -> trava o produto -> valida saldo -> baixa estoque central
-- -> registra movimento -> enfileira um job por anúncio ativo (deduplicado).
-- =====================================================================

-- 1) Antes do pedido: trava a linha do produto e valida saldo (evita vender a mesma peça duas vezes)
create or replace function privado.validar_pedido()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_estoque integer;
  v_ativo   boolean;
begin
  select ativo into v_ativo from public.canais where id = new.canal_id;
  if not v_ativo then
    raise exception 'Canal desativado: o pedido não pode entrar por ele.' using errcode = 'P0001';
  end if;

  select estoque into v_estoque from public.produtos where id = new.produto_id for update;
  if v_estoque < new.quantidade then
    raise exception 'Estoque insuficiente: saldo %, pedido %.', v_estoque, new.quantidade
      using errcode = 'P0001';
  end if;
  return new;
end $$;

create trigger trg_pedidos_validar
  before insert on public.pedidos
  for each row execute function privado.validar_pedido();

-- 2) Depois do pedido: baixa o estoque central. O contexto (motivo e pedido) vai por variável
--    de sessão para o trigger de produtos registrar o movimento certo.
create or replace function privado.baixar_estoque_do_pedido()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform set_config('app.motivo',    'venda',          true);
  perform set_config('app.pedido_id', new.id::text,     true);
  update public.produtos set estoque = estoque - new.quantidade where id = new.produto_id;
  perform set_config('app.motivo',    '',               true);
  perform set_config('app.pedido_id', '',               true);
  return new;
end $$;

create trigger trg_pedidos_baixar_estoque
  after insert on public.pedidos
  for each row execute function privado.baixar_estoque_do_pedido();

-- 3) Preço só o dono muda (RLS libera UPDATE para operador, este trigger fecha a coluna preço).
--    auth.uid() nulo = service_role / SQL Editor: liberado.
create or replace function privado.proteger_preco()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.preco is distinct from old.preco
     and auth.uid() is not null
     and not privado.tem_papel(old.tenant_id, '{dono}') then
    raise exception 'Só o dono da loja pode alterar preço.' using errcode = '42501';
  end if;
  new.atualizado_em := now();
  return new;
end $$;

create trigger trg_produtos_proteger_preco
  before update on public.produtos
  for each row execute function privado.proteger_preco();

-- 4) Estoque mudou (venda ou ajuste manual): registra movimento e enfileira sincronização.
--    O job leva o VALOR ABSOLUTO do estoque (não o delta): reprocessar é idempotente.
--    ON CONFLICT no índice parcial: se já existe job aberto para o anúncio, só atualiza o alvo.
create or replace function privado.enfileirar_sincronizacao()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_motivo text := coalesce(nullif(current_setting('app.motivo', true), ''), 'ajuste manual');
  v_pedido uuid := nullif(current_setting('app.pedido_id', true), '')::uuid;
begin
  insert into public.movimentos_estoque (tenant_id, produto_id, delta, saldo, motivo, pedido_id, criado_por)
  values (new.tenant_id, new.id, new.estoque - old.estoque, new.estoque, v_motivo, v_pedido, auth.uid());

  insert into public.sync_jobs (tenant_id, anuncio_id, estoque_alvo)
  select a.tenant_id, a.id, new.estoque
  from public.anuncios a
  join public.canais c on c.id = a.canal_id
  where a.produto_id = new.id and c.ativo
  on conflict (anuncio_id) where status in ('pendente', 'erro')
  do update set estoque_alvo = excluded.estoque_alvo, atualizado_em = now();

  update public.anuncios a set status = 'pendente'
  from public.canais c
  where c.id = a.canal_id and a.produto_id = new.id and c.ativo;

  return new;
end $$;

create trigger trg_produtos_enfileirar
  after update of estoque on public.produtos
  for each row
  when (old.estoque is distinct from new.estoque)
  execute function privado.enfileirar_sincronizacao();

-- Triggers não são chamáveis pela API
revoke all on function privado.validar_pedido()            from public, anon, authenticated;
revoke all on function privado.baixar_estoque_do_pedido()  from public, anon, authenticated;
revoke all on function privado.proteger_preco()            from public, anon, authenticated;
revoke all on function privado.enfileirar_sincronizacao()  from public, anon, authenticated;
