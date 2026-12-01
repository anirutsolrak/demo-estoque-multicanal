-- =====================================================================
-- 05 · DEMO: cada visitante (login anônimo) ganha a própria loja,
-- e existe uma "Outra Loja" fixa que ninguém da demo deve conseguir ver.
-- =====================================================================

-- Popula uma loja com canais, produtos e anúncios
create or replace function privado.popular_loja(p_tenant uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_ml uuid; v_sh uuid; v_lp uuid;
begin
  insert into public.canais (tenant_id, nome, tipo, taxa_falha) values (p_tenant, 'Mercado Livre', 'mercado_livre', 0.25) returning id into v_ml;
  insert into public.canais (tenant_id, nome, tipo, taxa_falha) values (p_tenant, 'Shopee',        'shopee',        0.40) returning id into v_sh;
  insert into public.canais (tenant_id, nome, tipo, taxa_falha) values (p_tenant, 'Loja própria',  'loja_propria',  0.00) returning id into v_lp;

  insert into public.produtos (tenant_id, sku, nome, preco, estoque) values
    (p_tenant, 'GT-1000', 'Garrafa térmica inox 1 L',        89.90, 14),
    (p_tenant, 'FB-X2',   'Fone Bluetooth X2',              129.00,  6),
    (p_tenant, 'MC-15',   'Mochila para notebook 15,6"',    159.90,  9),
    (p_tenant, 'CT-20W',  'Carregador turbo USB-C 20 W',     59.90, 22),
    (p_tenant, 'LM-LED',  'Luminária de mesa LED',           99.00,  3),
    (p_tenant, 'KP-06',   'Kit 6 potes herméticos',          74.50, 11);

  insert into public.anuncios (tenant_id, produto_id, canal_id, codigo_externo, estoque_publicado, sincronizado_em)
  select p_tenant, p.id, c.id,
         case c.tipo when 'mercado_livre' then 'MLB' || (3000000000 + floor(random() * 999999999))::bigint
                     when 'shopee'        then 'SHP-' || upper(substr(md5(random()::text), 1, 10))
                     else 'LP-' || p.sku end,
         p.estoque, now()
  from public.produtos p cross join public.canais c
  where p.tenant_id = p_tenant and c.tenant_id = p_tenant;
end $$;

revoke all on function privado.popular_loja(uuid) from public, anon, authenticated;

-- Entrar na demo: cria a loja do visitante (se ainda não tiver) com o papel escolhido
create or replace function public.iniciar_demo(p_papel public.papel_app default 'dono')
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare v_tenant uuid;
begin
  if auth.uid() is null then
    raise exception 'Faça login (anônimo) antes.' using errcode = '42501';
  end if;

  select tenant_id into v_tenant from public.memberships where user_id = auth.uid() limit 1;
  if v_tenant is null then
    insert into public.tenants (nome) values ('Loja Demo ' || upper(substr(auth.uid()::text, 1, 4))) returning id into v_tenant;
    insert into public.memberships (tenant_id, user_id, papel) values (v_tenant, auth.uid(), p_papel);
    perform privado.popular_loja(v_tenant);
  end if;
  return v_tenant;
end $$;

-- Atalho que SÓ existe na demo: trocar o próprio papel para mostrar as permissões ao vivo.
-- Em produção, papel é atribuído pelo dono, nunca pelo próprio usuário.
create or replace function public.demo_trocar_papel(p_papel public.papel_app)
returns void
language sql security definer set search_path = ''
as $$
  update public.memberships m
     set papel = p_papel
    from public.tenants t
   where t.id = m.tenant_id and t.demo and m.user_id = auth.uid()
$$;

revoke all on function public.iniciar_demo(public.papel_app)      from public, anon;
revoke all on function public.demo_trocar_papel(public.papel_app) from public, anon;
grant execute on function public.iniciar_demo(public.papel_app)      to authenticated;
grant execute on function public.demo_trocar_papel(public.papel_app) to authenticated;

-- Loja de outro cliente, com id fixo, para testar o isolamento na tela
insert into public.tenants (id, nome, demo)
values ('00000000-0000-0000-0000-0000000000aa', 'Outra Loja (cliente B)', false)
on conflict (id) do nothing;
select privado.popular_loja('00000000-0000-0000-0000-0000000000aa');

-- Limpeza: lojas demo com mais de 2 dias (rodar manualmente ou agendar com pg_cron)
-- delete from public.tenants where demo and criado_em < now() - interval '2 days';
