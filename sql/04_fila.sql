-- =====================================================================
-- 04 · FILA: funções que o worker (Edge Function) usa
-- Só a service_role executa. O usuário comum não consegue mexer na fila.
-- =====================================================================

-- Reserva jobs prontos. FOR UPDATE SKIP LOCKED: dois workers rodando juntos
-- nunca pegam o mesmo job.
create or replace function public.reservar_jobs(p_limite integer default 20)
returns setof public.sync_jobs
language sql security definer set search_path = ''
as $$
  update public.sync_jobs j
     set status = 'processando', tentativas = j.tentativas + 1, atualizado_em = now()
   where j.id in (
     select id from public.sync_jobs
      where status in ('pendente', 'erro') and proxima_tentativa <= now()
      order by proxima_tentativa
      for update skip locked
      limit p_limite)
  returning j.*
$$;

-- Fecha o job: sucesso publica o estoque no anúncio; falha agenda retry com backoff
-- exponencial (10s, 20s, 40s, 80s) e, estourando as tentativas, manda para "morto".
create or replace function public.concluir_job(
  p_job bigint, p_sucesso boolean, p_erro text default null, p_ms integer default null)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  j public.sync_jobs;
  v_canal text;
  v_sku   text;
begin
  select * into j from public.sync_jobs where id = p_job for update;
  if not found or j.status <> 'processando' then return; end if;

  select c.nome, p.sku into v_canal, v_sku
  from public.anuncios a
  join public.canais c   on c.id = a.canal_id
  join public.produtos p on p.id = a.produto_id
  where a.id = j.anuncio_id;

  if p_sucesso then
    update public.sync_jobs set status = 'sucesso', ultimo_erro = null, atualizado_em = now() where id = p_job;

    update public.anuncios
       set estoque_publicado = j.estoque_alvo,
           sincronizado_em   = now(),
           status = case when exists (
                      select 1 from public.sync_jobs o
                      where o.anuncio_id = j.anuncio_id and o.status in ('pendente', 'erro', 'processando'))
                    then 'pendente' else 'sincronizado' end
     where id = j.anuncio_id;

    insert into public.sync_logs (tenant_id, job_id, nivel, mensagem)
    values (j.tenant_id, p_job, 'info',
            format('%s · %s: estoque %s publicado (tentativa %s, %s ms)', v_canal, v_sku, j.estoque_alvo, j.tentativas, coalesce(p_ms, 0)));

  elsif j.tentativas >= j.max_tentativas then
    update public.sync_jobs set status = 'morto', ultimo_erro = p_erro, atualizado_em = now() where id = p_job;
    update public.anuncios set status = 'erro' where id = j.anuncio_id;
    insert into public.sync_logs (tenant_id, job_id, nivel, mensagem)
    values (j.tenant_id, p_job, 'erro',
            format('%s · %s: desisti após %s tentativas (%s). Precisa de ação manual.', v_canal, v_sku, j.tentativas, p_erro));

  else
    -- Se já entrou outro job aberto para o mesmo anúncio enquanto este processava,
    -- este aqui é descartado: o outro já leva o estoque mais novo.
    if exists (select 1 from public.sync_jobs o
               where o.anuncio_id = j.anuncio_id and o.id <> p_job and o.status in ('pendente', 'erro')) then
      update public.sync_jobs set status = 'sucesso', ultimo_erro = 'substituído por job mais novo', atualizado_em = now()
       where id = p_job;
      return;
    end if;

    update public.sync_jobs
       set status = 'erro', ultimo_erro = p_erro, atualizado_em = now(),
           proxima_tentativa = now() + make_interval(secs => 5 * power(2, j.tentativas))
     where id = p_job;
    update public.anuncios set status = 'erro' where id = j.anuncio_id;
    insert into public.sync_logs (tenant_id, job_id, nivel, mensagem)
    values (j.tenant_id, p_job, 'aviso',
            format('%s · %s: %s. Nova tentativa em %s s.', v_canal, v_sku, p_erro, 5 * power(2, j.tentativas)::int));
  end if;
end $$;

revoke all on function public.reservar_jobs(integer)                        from public, anon, authenticated;
revoke all on function public.concluir_job(bigint, boolean, text, integer)  from public, anon, authenticated;
grant execute on function public.reservar_jobs(integer)                       to service_role;
grant execute on function public.concluir_job(bigint, boolean, text, integer) to service_role;

-- Reprocessar um job morto: dono ou operador, só da própria loja.
create or replace function public.reprocessar_job(p_job bigint)
returns void
language plpgsql security definer set search_path = ''
as $$
declare j public.sync_jobs;
begin
  select * into j from public.sync_jobs where id = p_job;
  if not found or not privado.tem_papel(j.tenant_id, '{dono,operador}') then
    raise exception 'Sem permissão para reprocessar este job.' using errcode = '42501';
  end if;
  if j.status <> 'morto' then
    raise exception 'Só jobs mortos podem ser reprocessados.' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.sync_jobs o where o.anuncio_id = j.anuncio_id and o.status in ('pendente', 'erro')) then
    update public.sync_jobs set status = 'sucesso', ultimo_erro = 'substituído por job mais novo' where id = p_job;
    return;
  end if;
  update public.sync_jobs
     set status = 'pendente', tentativas = 0, proxima_tentativa = now(), atualizado_em = now()
   where id = p_job;
  update public.anuncios set status = 'pendente' where id = j.anuncio_id;
end $$;

revoke all on function public.reprocessar_job(bigint) from public, anon;
grant execute on function public.reprocessar_job(bigint) to authenticated;

-- ---------------------------------------------------------------------
-- Em produção o worker roda sozinho a cada minuto com pg_cron + pg_net.
-- (Na demo a tela chama o worker; o agendamento fica aqui como referência.)
-- ---------------------------------------------------------------------
-- select cron.schedule('sync-worker', '* * * * *', $$
--   select net.http_post(
--     url     := 'https://<project-ref>.supabase.co/functions/v1/sync-worker',
--     headers := jsonb_build_object('Authorization', 'Bearer ' ||
--                (select decrypted_secret from vault.decrypted_secrets where name = 'worker_token'))
--   );
-- $$);
