# Sincronizador de estoque multicanal · demo

Demo de um sincronizador de estoque entre marketplaces construída em cima do Supabase.
Quem abre a página ganha uma loja própria (login anônimo) e pode simular vendas,
trocar de papel e ver o banco barrando o que não deve passar.

**Demo:** https://anirutsolrak.github.io/demo-estoque-multicanal/

## O que é real e o que é simulado

| Parte | Situação |
|---|---|
| Banco Postgres, RLS, GRANTs, triggers, fila | Real, rodando no Supabase |
| Edge Function `sync-worker` | Real, publicada no Supabase |
| APIs do Mercado Livre e da Shopee | Simuladas dentro da função (latência e erros 429, 503, timeout) |
| Botão de IA | Conceito: mostra o que um LLM devolveria |

## Como funciona

1. Um pedido entra em `pedidos`.
2. O trigger `validar_pedido` trava a linha do produto (`FOR UPDATE`) e confere o saldo, para a mesma peça não ser vendida duas vezes.
3. O trigger `baixar_estoque_do_pedido` baixa o estoque central.
4. O trigger `enfileirar_sincronizacao` registra o movimento e cria um job por anúncio ativo. O job leva o valor absoluto do estoque, então reprocessar é idempotente. Um índice único parcial garante um único job aberto por anúncio: vendas seguidas só atualizam o alvo.
5. A Edge Function `sync-worker` reserva jobs com `FOR UPDATE SKIP LOCKED`, chama o canal e fecha o job. Em caso de falha, agenda nova tentativa com backoff exponencial (10 s, 20 s, 40 s, 80 s). Depois de 5 tentativas o job vai para `morto` e pede ação manual.

## Segurança em três camadas

- **GRANT**: `anon` não acessa nada. `authenticated` lê tudo, mas só escreve em `pedidos`, nas colunas `estoque`, `preco` e `nome` de `produtos` e em `ativo` e `taxa_falha` de `canais`. A fila e o log só a `service_role` escreve.
- **RLS**: toda tabela filtra por `tenant_id` nas lojas do usuário (`privado.minhas_lojas()`). Papéis: dono, operador e visualizador.
- **Triggers**: regras que GRANT e RLS não expressam, como "preço só o dono altera".
- **FKs compostas** `(tenant_id, id)`: impedem ligar um anúncio de uma loja a um produto de outra.

## Arquivos

- `sql/01_schema.sql` · tabelas, tipos, índices
- `sql/02_seguranca.sql` · helpers, GRANTs e RLS
- `sql/03_triggers.sql` · regras de venda, estoque e fila
- `sql/04_fila.sql` · funções do worker e agendamento com pg_cron (referência)
- `sql/05_demo.sql` · loja por visitante e a "Outra Loja" para testar isolamento
- `supabase/functions/sync-worker/index.ts` · worker
- `index.html` · tela
