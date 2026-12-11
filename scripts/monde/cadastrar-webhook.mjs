#!/usr/bin/env node
// Cadastro do webhook de contas do Monde (v6.6.2, ADR-0187) — ATO HUMANO, depois do deploy.
//
// O webhook pertence à CREDENCIAL que o cadastra: rode com a credencial própria do Janus em MONDE_V3_API_KEY.
// Pré-condições (o modo padrão, sem --confirmar, confere as que dá para conferir e NÃO escreve nada no Monde):
//   1. a v6.6.2 está no ar (rota POST /api/monde/webhook);
//   2. MONDE_WEBHOOK_SECRET (32 a 255 caracteres) está na Vercel E houve redeploy depois — o receptor sem segredo
//      responde 503 (fail-closed), e o Monde desativa o webhook após 10 entregas esgotadas seguidas;
//   3. o MESMO segredo está no ambiente deste comando (.env.local ou variável de ambiente).
//
// Uso:
//   node scripts/monde/cadastrar-webhook.mjs --url https://<domínio do Janus>/api/monde/webhook            # só confere
//   node scripts/monde/cadastrar-webhook.mjs --url https://<domínio do Janus>/api/monde/webhook --confirmar
//
// Nunca imprime a chave da API nem o segredo. A Idempotency-Key é derivada de (url, eventos): repetir o comando
// devolve o MESMO webhook (resposta 200 com X-Idempotent-Replay), não cria um segundo.
import { createHash } from 'node:crypto'
import { existsSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createRequire } from 'node:module'

const RAIZ = join(dirname(fileURLToPath(import.meta.url)), '..', '..')
const require = createRequire(join(RAIZ, 'package.json'))
if (existsSync(join(RAIZ, '.env.local'))) require('dotenv').config({ path: join(RAIZ, '.env.local'), quiet: true })

const BASE = 'https://web.monde.com.br/api/v3'
const EVENTOS = ['bills.changed', 'bills.deleted']
const DESCRICAO = 'Janus — espelho de contas (v6.6.2)'

const args = process.argv.slice(2)
const confirmar = args.includes('--confirmar')
const iUrl = args.indexOf('--url')
const url = iUrl >= 0 ? args[iUrl + 1] : undefined

function sair(msg) {
  console.error(`ERRO: ${msg}`)
  process.exit(1)
}

if (!url) sair('falta --url https://<domínio do Janus>/api/monde/webhook')
let alvo
try { alvo = new URL(url) } catch { sair('--url inválida') }
if (alvo.protocol !== 'https:') sair('--url tem de ser https')
if (alvo.pathname.replace(/\/$/, '') !== '/api/monde/webhook') sair('--url tem de terminar em /api/monde/webhook')

const chave = process.env.MONDE_V3_API_KEY?.trim()
if (!chave) sair('MONDE_V3_API_KEY ausente (.env.local ou ambiente)')
const segredo = process.env.MONDE_WEBHOOK_SECRET ?? ''
if (segredo.length < 32 || segredo.length > 255) sair('MONDE_WEBHOOK_SECRET ausente ou fora de 32–255 caracteres (o mesmo da Vercel)')

async function monde(metodo, caminho, corpo, extra = {}) {
  const r = await fetch(`${BASE}${caminho}`, {
    method: metodo,
    headers: { Authorization: `Bearer ${chave}`, Accept: 'application/json', 'Content-Type': 'application/json', ...extra },
    body: corpo === undefined ? undefined : JSON.stringify(corpo),
  })
  const texto = await r.text()
  let json = null
  try { json = JSON.parse(texto) } catch { /* corpo não-JSON: fica em `texto` */ }
  return { status: r.status, json, texto, replay: r.headers.get('x-idempotent-replay') === 'true' }
}

// 1. O receptor no ar e COM segredo? POST sem assinatura: 401 = segredo configurado; 503 = falta segredo/redeploy.
const sonda = await fetch(alvo, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' })
console.log(`receptor ${alvo.href} → ${sonda.status}`)
if (sonda.status === 503) sair('o receptor está SEM MONDE_WEBHOOK_SECRET nesse deploy (503) — configurar na Vercel e fazer redeploy')
if (sonda.status === 404) sair('o receptor não existe nesse domínio (404) — a v6.6.2 está no ar?')
if (sonda.status !== 401) sair(`resposta inesperada do receptor (${sonda.status}) — esperado 401 (assinatura ausente)`)

// 2. Os eventos são assináveis por esta credencial?
const cat = await monde('GET', '/webhook_events')
if (cat.status !== 200 || !Array.isArray(cat.json?.data)) sair(`GET /webhook_events → ${cat.status}`)
for (const ev of EVENTOS) {
  const e = cat.json.data.find((x) => x?.name === ev)
  if (!e) sair(`evento ${ev} fora do catálogo`)
  if (e.subscribable !== true) sair(`evento ${ev} NÃO assinável por esta credencial (falta permissão de leitura de contas?)`)
}
console.log(`eventos assináveis: ${EVENTOS.join(', ')}`)

// 3. Já existe webhook desta credencial para a mesma URL?
const lista = await monde('GET', '/webhooks')
if (lista.status !== 200 || !Array.isArray(lista.json?.data)) sair(`GET /webhooks → ${lista.status}`)
const existentes = lista.json.data.filter((w) => w?.url === alvo.href)
for (const w of existentes) {
  console.log(`já cadastrado: id=${w.id} ativo=${w.active} eventos=${(w.events ?? []).join(',')} falhas_seguidas=${w.consecutive_failures}`)
}

if (!confirmar) {
  console.log('\nModo conferência: NADA foi escrito no Monde. Para cadastrar, repita com --confirmar.')
  process.exit(0)
}
if (existentes.length > 0) sair('já existe webhook desta credencial para essa URL — não cadastro outro (alterar/remover é outro ato)')

// 4. Cadastro (idempotente por url + eventos).
// A API exige a Idempotency-Key no formato UUID v4 (400 com hex cru, 11/12/2026). Derivada do hash de (url, eventos), com
// os bits de versão (4) e variante (10xx) fixados: determinística, então repetir o comando reaproveita a mesma chave.
const h = createHash('sha256').update(`janus-v6.6.2|${alvo.href}|${EVENTOS.join(',')}`).digest('hex')
const variante = ((parseInt(h[16], 16) & 0x3) | 0x8).toString(16)
const idem = `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-${variante}${h.slice(17, 20)}-${h.slice(20, 32)}`
if (!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(idem)) sair('Idempotency-Key fora do formato UUID v4')
const r = await monde('POST', '/webhooks', { url: alvo.href, description: DESCRICAO, events: EVENTOS, active: true, secret: segredo },
  { 'Idempotency-Key': idem })
if (r.status !== 201 && r.status !== 200) sair(`POST /webhooks → ${r.status} ${r.texto.slice(0, 300)}`)
const w = r.json ?? {}
console.log(`webhook ${r.replay ? 'JÁ existia (repetição idempotente)' : 'cadastrado'}: id=${w.id} ativo=${w.active} eventos=${(w.events ?? []).join(',')}`)
if (typeof w.secret === 'string') console.log('ATENÇÃO: a API devolveu um segredo GERADO — o enviado não foi aceito; conferir antes de seguir.')
console.log('Próximo: editar uma conta de teste no Monde e conferir a entrega em GET /webhooks/{id}/deliveries e em monde.conta_webhook_entrega.')
