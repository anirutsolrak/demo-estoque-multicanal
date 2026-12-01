// =====================================================================
// sync-worker · Edge Function
// Pega jobs da fila (reservar_jobs, com SKIP LOCKED), "chama" a API de cada
// marketplace e fecha o job (concluir_job): sucesso publica o estoque,
// falha agenda retry com backoff exponencial.
//
// As APIs do Mercado Livre e da Shopee são SIMULADAS aqui: latência variável e
// erros reais desses canais (429, 503, timeout) sorteados pela taxa_falha do canal.
// Em produção, simularCanal() vira um fetch para a API de verdade.
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

// Chave administrativa injetada pelo próprio Supabase no ambiente da função
// (nunca vai para o front). Aceita o formato antigo e o novo de chaves.
function chaveAdmin(): string {
  const antiga = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY");
  if (antiga) return antiga;
  const novas = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (novas) {
    try {
      const obj = JSON.parse(novas);
      return obj.default ?? Object.values(obj)[0] as string;
    } catch { /* formato inesperado */ }
  }
  throw new Error("chave administrativa não encontrada no ambiente");
}

const admin = createClient(Deno.env.get("SUPABASE_URL")!, chaveAdmin(), { auth: { persistSession: false } });

const ERROS: Record<string, string[]> = {
  mercado_livre: ["429 Too Many Requests (limite de requisições)", "503 Service Unavailable"],
  shopee: ["timeout após 5 s", "500 Internal Server Error", "401 token expirado"],
  loja_propria: ["502 Bad Gateway"],
};

const dormir = (ms: number) => new Promise((r) => setTimeout(r, ms));

type Canal = { nome: string; tipo: string; ativo: boolean; taxa_falha: number };

async function simularCanal(canal: Canal, codigo: string, estoque: number) {
  const inicio = Date.now();
  await dormir(120 + Math.random() * 480);
  if (!canal.ativo) throw new Error("canal desativado");
  if (Math.random() < Number(canal.taxa_falha)) {
    const lista = ERROS[canal.tipo] ?? ["erro desconhecido"];
    throw new Error(lista[Math.floor(Math.random() * lista.length)]);
  }
  // Aqui entraria: PUT /items/{codigo} { available_quantity: estoque } no Mercado Livre,
  // ou /api/v2/product/update_stock na Shopee.
  return { ms: Date.now() - inicio, codigo, estoque };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });

  // Só usuário autenticado (inclusive anônimo da demo) pode acionar o worker
  const token = (req.headers.get("Authorization") ?? "").replace("Bearer ", "");
  const { data: auth, error: authErr } = await admin.auth.getUser(token);
  if (authErr || !auth?.user) return json({ erro: "não autenticado" }, 401);

  const { data: jobs, error } = await admin.rpc("reservar_jobs", { p_limite: 25 });
  if (error) return json({ erro: error.message }, 500);

  const resultado = { processados: 0, sucesso: 0, falha: 0 };

  await Promise.all((jobs ?? []).map(async (job: { id: number; anuncio_id: string; estoque_alvo: number }) => {
    const { data: anuncio } = await admin
      .from("anuncios")
      .select("codigo_externo, canal:canais(nome, tipo, ativo, taxa_falha)")
      .eq("id", job.anuncio_id)
      .single();

    resultado.processados++;
    try {
      const r = await simularCanal(anuncio!.canal as unknown as Canal, anuncio!.codigo_externo, job.estoque_alvo);
      await admin.rpc("concluir_job", { p_job: job.id, p_sucesso: true, p_ms: r.ms });
      resultado.sucesso++;
    } catch (e) {
      await admin.rpc("concluir_job", { p_job: job.id, p_sucesso: false, p_erro: (e as Error).message });
      resultado.falha++;
    }
  }));

  return json(resultado);
});
