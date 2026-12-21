#!/usr/bin/env node
// Chave de FONTE por base financeira (v6.6.3, M6b) — ATO HUMANO: trocar a chave decide de onde a tela lê a base
// (`upload` = a carga por planilha/RPA; `api` = a cópia promovida da sombra lida pela API do Monde).
// Quem troca a chave é o Yan; o agente NUNCA roda com --aplicar.
//
// Bases: lancamentos-movimentacao | lancamentos-aberto | contas-receber | lancamentos-centro-custo | lancamentos-operacao | demonstrativo-competencia | pessoas
//
// Uso:
//   node scripts/monde/fonte-base.mjs                          # confere TODAS as bases: fonte atual + critério de "pode ligar"
//   node scripts/monde/fonte-base.mjs --base contas-receber    # confere só uma
//   node scripts/monde/fonte-base.mjs --aplicar --base <base> --fonte api|upload [--motivo "texto"] [--forcar]
//
// Sem --aplicar NADA é escrito: só chama `fonte_bases` e `monde_sb_pode_ligar` (leitura).
// Com --aplicar chama `monde_sb_fonte_definir`; o banco pode RECUSAR (critério não atendido) — o script sai com código 1.
// `--forcar` passa por cima do critério e EXIGE `--motivo` (fica registrado no banco).
//
// Usa NEXT_PUBLIC_SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY do .env.local da raiz (ou do ambiente). Nunca imprime chave.
import { existsSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createRequire } from 'node:module'

const RAIZ = join(dirname(fileURLToPath(import.meta.url)), '..', '..')
const require = createRequire(join(RAIZ, 'package.json'))
if (existsSync(join(RAIZ, '.env.local'))) require('dotenv').config({ path: join(RAIZ, '.env.local'), quiet: true })

const BASES = ['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber', 'lancamentos-centro-custo', 'lancamentos-operacao', 'demonstrativo-competencia', 'pessoas']
const FONTES = ['api', 'upload']

const args = process.argv.slice(2)
const aplicar = args.includes('--aplicar')
const forcar = args.includes('--forcar')
const valorDe = (flag) => {
  const i = args.indexOf(flag)
  if (i < 0) return undefined
  const v = args[i + 1]
  return v === undefined || v.startsWith('--') ? null : v
}
const base = valorDe('--base')
const fonte = valorDe('--fonte')
const motivo = valorDe('--motivo')

function sair(msg) {
  console.error(`ERRO: ${msg}`)
  process.exit(1)
}

const conhecidos = new Set(['--aplicar', '--forcar', '--base', '--fonte', '--motivo'])
for (const [i, a] of args.entries()) {
  if (a.startsWith('--') && !conhecidos.has(a)) sair(`argumento desconhecido: ${a}`)
  if (!a.startsWith('--') && !['--base', '--fonte', '--motivo'].includes(args[i - 1])) sair(`valor solto: ${a}`)
}
if (base === null) sair(`--base exige um valor (${BASES.join(' | ')})`)
if (base !== undefined && !BASES.includes(base)) sair(`--base inválida: use ${BASES.join(' | ')}`)
if (fonte === null) sair(`--fonte exige um valor (${FONTES.join(' | ')})`)
if (motivo === null) sair('--motivo exige um texto')
if (!aplicar && (fonte !== undefined || forcar || motivo !== undefined)) sair('--fonte/--motivo/--forcar só valem com --aplicar')
if (aplicar) {
  if (base === undefined) sair('--aplicar exige --base <base>')
  if (fonte === undefined || !FONTES.includes(fonte)) sair(`--aplicar exige --fonte ${FONTES.join('|')}`)
  if (forcar && (motivo === undefined || motivo.trim() === '')) sair('--forcar exige --motivo "..." (fica registrado)')
}

// O .env.local traz a URL com o sufixo /rest/v1/ — corta-o (mesmo tratamento de scripts/credencial/*.mjs).
const url = process.env.NEXT_PUBLIC_SUPABASE_URL?.trim().replace(/\/(rest\/v1\/?)?$/, '')
const chave = process.env.SUPABASE_SERVICE_ROLE_KEY?.trim()
if (!url) sair('NEXT_PUBLIC_SUPABASE_URL ausente (.env.local ou ambiente)')
if (!chave) sair('SUPABASE_SERVICE_ROLE_KEY ausente (.env.local ou ambiente)')

async function rpc(fn, corpo = {}) {
  const r = await fetch(`${url}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: chave, Authorization: `Bearer ${chave}`, 'Content-Type': 'application/json', Accept: 'application/json' },
    body: JSON.stringify(corpo),
  })
  const texto = await r.text()
  if (!r.ok) throw new Error(`${fn} → HTTP ${r.status}: ${texto.slice(0, 600)}`)
  try { return JSON.parse(texto) } catch { throw new Error(`${fn} → resposta não-JSON: ${texto.slice(0, 300)}`) }
}

const alvo = base === undefined ? BASES : [base]

if (!aplicar) {
  let atuais
  try { atuais = await rpc('fonte_bases') } catch (e) { sair(e.message) }
  const porBase = new Map((Array.isArray(atuais) ? atuais : []).map((x) => [x?.base, x]))
  let falhas = 0
  for (const b of alvo) {
    const f = porBase.get(b)
    console.log(`\n== ${b}`)
    console.log(f
      ? `fonte atual: ${f.fonte} · espelho até: ${f.espelho_ate ?? '—'} · última promoção: ${f.promovida_em ?? '—'}`
      : 'fonte atual: (não informada por fonte_bases)')
    try {
      const p = await rpc('monde_sb_pode_ligar', { p_base: b })
      console.log(`pode ligar a API: ${p?.pode === true ? 'SIM' : 'NÃO'}${p?.janela ? ` · janela ${p.janela.inicio ?? '—'} a ${p.janela.fim ?? '—'}` : ''}`)
      for (const c of Array.isArray(p?.criterios) ? p.criterios : []) {
        console.log(`  [${c.ok ? 'ok   ' : 'FALHA'}] ${c.nome}${c.evidencia ? ` — ${typeof c.evidencia === 'string' ? c.evidencia : JSON.stringify(c.evidencia)}` : ''}`)
      }
    } catch (e) {
      falhas++
      console.error(`  erro ao avaliar o critério: ${e.message}`)
    }
  }
  console.log('\nModo conferência: NADA foi alterado. Para trocar a chave (ato do Yan): --aplicar --base <base> --fonte api|upload [--motivo "..."] [--forcar].')
  process.exit(falhas > 0 ? 1 : 0)
}

let r
try {
  r = await rpc('monde_sb_fonte_definir', {
    p_base: base, p_fonte: fonte, p_motivo: motivo ?? null, p_forcar: forcar,
  })
} catch (e) { sair(e.message) }

console.log(JSON.stringify(r, null, 2))
if (r?.situacao === 'recusado') sair(`troca RECUSADA${r.motivo ? `: ${r.motivo}` : ''}`)
if (r?.situacao !== 'ok') sair('retorno inesperado de monde_sb_fonte_definir')
console.log(`\nOK: ${base} ${r.de ? `${r.de} → ` : '→ '}${r.para ?? fonte}.`)
