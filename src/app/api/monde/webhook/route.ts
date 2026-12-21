// Receptor dos avisos (webhooks) do Monde — espelho de contas (v6.6.2, M5), reembolsos do Demonstrativo e Pessoas (v6.6.5).
// runtime nodejs, server-only. O aviso é FINO (só ids): esta rota é SÓ SINAL — registra na fila os ids avisados
// (contas `bills.*` → RPC `monde_ct_webhook_registrar`; reembolsos `refunds.*` e pessoas `people.*` → RPC
// `monde_webhook_registrar`); o dado em si é buscado depois na API pelo tick correspondente (espelho / `vendas-produto` / `pessoas`).
// NUNCA chama a API do Monde e NUNCA usa o corpo como dado além dos ids.
//
// Autenticação própria (HMAC), por isso está em `API_AUTH_PROPRIA` (src/proxy.ts):
//   X-Monde-Signature: sha256=<hex>, hex = HMAC-SHA256(MONDE_WEBHOOK_SECRET, "<timestamp>.<corpo cru>").
//
// Códigos (o Monde re-tenta 8× em ~2 h; 10 entregas esgotadas seguidas DESATIVAM o webhook; 410 = desistência
// definitiva — nunca devolvido aqui):
//   503 sem segredo configurado (fail-closed) · 413 corpo grande · 401 assinatura/timestamp ·
//   400 corpo fora da forma · 500 falha da RPC (re-tenta) · 2xx recebido (inclusive duplicada/evento alheio).
export const runtime = 'nodejs'

import { createHmac } from 'node:crypto'
import { NextResponse } from 'next/server'
import { z } from 'zod'
import { getAdminClient } from '@/lib/supabase/admin'
import { compararHashConstante } from '@/lib/api-externa/segredo'
import { instanteMonde } from '@/lib/monde/contas/transform'

/** Eventos de conta assinados no Monde; qualquer outro é confirmado (2xx) sem processar. */
const EVENTOS_DE_CONTA = new Set(['bills.changed', 'bills.deleted'])
/** v6.6.5: eventos de reembolso (Demonstrativo); fila própria, RPC `monde_webhook_registrar`. */
const EVENTOS_DE_REEMBOLSO = new Set(['refunds.changed', 'refunds.deleted'])
/** v6.6.5 (D4): eventos de pessoa; mesma RPC dos reembolsos (`monde_webhook_registrar`), fila própria no banco. */
const EVENTOS_DE_PESSOA = new Set(['people.changed', 'people.deleted'])

/** Teto do corpo: um aviso tem até 100 ids (~10 KiB). */
const MAX_BYTES = 262_144

/**
 * Tolerância do timestamp, padrão 3 h: maior que a janela de re-tentativa (~2 h), porque não se sabe se o
 * timestamp muda a cada tentativa — recusar uma re-tentativa legítima levaria o Monde a desativar o webhook.
 */
const TOLERANCIA_PADRAO_S = 10_800

const RE_ASSINATURA =/^sha256=([0-9a-f]{64})$/i
const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

/** Retorno de `monde_ct_webhook_registrar` e de `monde_webhook_registrar` (mesma forma). Forma inesperada ⇒ erro ⇒ 500 (o Monde re-tenta), nunca "recebido". */
const RetornoRpcSchema = z.object({ duplicada: z.boolean(), enfileiradas: z.number() })

// Não estrito: chaves extras são aceitas (o Monde pode acrescentar campos).
const AvisoSchema = z.object({
  event: z.string().min(1),
  occurred_at: z.string().refine((s) => !Number.isNaN(instanteMonde(s)), 'occurred_at inválido'),
  data: z.array(z.object({ id: z.string().regex(RE_UUID) })).max(1000),
})

function resposta(status: number, corpo: Record<string, unknown>): Response {
  return NextResponse.json(corpo, { status })
}

function toleranciaSegundos(): number {
  const n = Number(process.env.MONDE_WEBHOOK_TOLERANCIA_S)
  return Number.isFinite(n) && n > 0 ? n : TOLERANCIA_PADRAO_S
}

/**
 * Timestamp em ms desde a época, ou `null` se o formato não é reconhecido. A doc não fixa o formato:
 * aceita epoch em segundos, epoch em ms e ISO-8601. Numérico acima de 1e11 é ms (1e11 s = ano 5138).
 */
function timestampEmMs(texto: string): number | null {
  const t = texto.trim()
  if (/^\d+(\.\d+)?$/.test(t)) {
    const n = Number(t)
    if (!Number.isFinite(n)) return null
    return n > 1e11 ? n : n * 1000
  }
  if (/^\d{4}-\d{2}-\d{2}T/.test(t)) {
    const ms = Date.parse(t)
    return Number.isNaN(ms) ? null : ms
  }
  return null
}

/**
 * Lê o corpo CRU (a assinatura é sobre ele, antes de qualquer parse) com teto de tamanho.
 * `lerBodyLimitado` (lib/api-externa/http) não serve aqui: devolve o JSON já parseado e descarta o texto
 * original, e re-serializar quebraria o HMAC. Mesmo critério dele: content-length e o texto lido.
 */
async function lerCorpoCru(req: Request): Promise<{ ok: true; texto: string } | { ok: false }> {
  const contentLength = req.headers.get('content-length')
  if (contentLength && Number(contentLength) > MAX_BYTES) return { ok: false }
  let texto: string
  try {
    texto = await req.text()
  } catch {
    return { ok: false }
  }
  if (Buffer.byteLength(texto, 'utf8') > MAX_BYTES) return { ok: false }
  return { ok: true, texto }
}

export async function POST(req: Request): Promise<Response> {
  // 1. Fail-closed: sem segredo não há como autenticar nada. 503 (re-tentável), nunca 410.
  const segredo = process.env.MONDE_WEBHOOK_SECRET
  if (!segredo) return resposta(503, { error: 'webhook não configurado' })

  // 2. Corpo cru com limite.
  const lido = await lerCorpoCru(req)
  if (!lido.ok) return resposta(413, { error: 'corpo excede o limite' })
  const corpoCru = lido.texto

  // 3. Assinatura (HMAC sobre o corpo cru, tempo constante).
  const assinatura = RE_ASSINATURA.exec(req.headers.get('x-monde-signature') ?? '')
  if (!assinatura) return resposta(401, { error: 'assinatura ausente ou malformada' })
  const timestamp = req.headers.get('x-monde-timestamp') ?? ''
  if (timestamp === '') return resposta(401, { error: 'timestamp ausente' })
  const esperado = createHmac('sha256', segredo).update(`${timestamp}.${corpoCru}`, 'utf8').digest('hex')
  if (!compararHashConstante(assinatura[1].toLowerCase(), esperado)) {
    return resposta(401, { error: 'assinatura inválida' })
  }

  // 4. Timestamp dentro da tolerância (anti-replay), nos dois sentidos.
  const tsMs = timestampEmMs(timestamp)
  if (tsMs === null) return resposta(401, { error: 'timestamp em formato não reconhecido' })
  if (Math.abs(Date.now() - tsMs) > toleranciaSegundos() * 1000) {
    return resposta(401, { error: 'timestamp fora da tolerância' })
  }

  // 5. Autenticado: agora sim, parse e forma.
  let json: unknown
  try {
    json = JSON.parse(corpoCru)
  } catch {
    return resposta(400, { error: 'JSON inválido' })
  }
  const aviso = AvisoSchema.safeParse(json)
  if (!aviso.success) return resposta(400, { error: 'corpo fora da forma esperada' })

  // 6. Evento alheio: confirmado sem processar.
  const eDeConta = EVENTOS_DE_CONTA.has(aviso.data.event)
  const eDeReembolso = EVENTOS_DE_REEMBOLSO.has(aviso.data.event)
  const eDePessoa = EVENTOS_DE_PESSOA.has(aviso.data.event)
  if (!eDeConta && !eDeReembolso && !eDePessoa) return resposta(200, { ok: true, ignorado: true })

  const entregaId = req.headers.get('x-monde-delivery')
  if (!entregaId) return resposta(400, { error: 'X-Monde-Delivery ausente' })

  // 7. Só sinal: registra os ids na fila (contas ou reembolsos). Falha ⇒ 500 (o Monde re-tenta).
  const nomeRpc = eDeConta ? 'monde_ct_webhook_registrar' : 'monde_webhook_registrar'
  try {
    const args = {
      p_entrega_id: entregaId,
      p_evento: aviso.data.event,
      p_ocorrida_em: new Date(instanteMonde(aviso.data.occurred_at)).toISOString(),
      p_ids: aviso.data.data.map((d) => d.id),
    }
    const admin = getAdminClient()
    const { data, error } = eDeConta
      ? await admin.rpc('monde_ct_webhook_registrar', args)
      : await admin.rpc('monde_webhook_registrar', args)
    if (error) throw new Error(error.message)
    const r = RetornoRpcSchema.safeParse(data)
    if (!r.success) throw new Error(`retorno de ${nomeRpc} fora da forma esperada`)
    return resposta(200, { ok: true, duplicada: r.data.duplicada, enfileiradas: r.data.enfileiradas })
  } catch (e) {
    // Sem corpo nem segredo no log: só o id da entrega e a mensagem do erro.
    console.error(`[monde-webhook] ERRO ao registrar a entrega ${entregaId} (${nomeRpc}): ${(e as Error).message}`)
    return resposta(500, { error: 'falha ao registrar o aviso' })
  }
}
