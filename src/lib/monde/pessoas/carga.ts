import { OrcamentoEsgotado, ErroTransitorio, ErroMonde, ErroFormato, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import { zPessoaMonde, type PessoaMonde } from '../schemas'

// Carga de PESSOAS pela API (v6.6.5, desenho §3): tick `pessoas` (cron 1/16/31/46) da rota /api/monde/ingest, sob o lock da
// API e com cliente de prazo próprio (160 s). Biblioteca PURA em relação à rota: recebe `db` (RPC frouxa) e o cliente (que
// carrega o orçamento e o ritmo). Molde: `demonstrativo/carga.ts` (passada dividida entre os ticks).
//
// Três passos, nesta ordem, cada um só enquanto `cliente.restaMs() > reservaMs`:
//   1. WEBHOOK (D4) — `people.changed`/`people.deleted` avisam ids; o tick relê cada um em `GET /people/{id}` (200 = item,
//      404 = excluída) e aplica numa chamada (`monde_pessoa_aplicar`). A pendência só é limpa pelo banco até
//      `p_inicio_leitura` (capturado ANTES da 1ª leitura).
//   2. CIDADES — `/people` só traz o id da cidade; o cache (`monde.cidade`) é preenchido aos poucos por `GET /cities/{id}`
//      (no máx. `LIMITE_CIDADES` por tick e ~30% do orçamento, para a passada andar).
//   3. PASSADA (D3) — `/people` não tem filtro incremental: manter em dia = reler a lista inteira, DIVIDIDA entre os ticks.
//      Cursor, nº da passada e páginas vivem em `monde.ingest_control` e só são gravados DEPOIS de cada página (queda
//      retoma sem pular). Uma passada completa por dia: não começa nova se a última fechou há menos de 20 h.
//
// PII (D2): o item da API é mapeado para a LISTA FECHADA de chaves de `monde_pessoa_gravar` (qualquer outra chave faz o banco
// recusar o lote). Nome, documento, e-mail, telefone e o CURSOR (que é o nome em base64) NUNCA vão a log, resumo, erro ou
// exceção. Erro da API: só nome do erro e status.
// NUNCA lança: tudo vira `resumo.erros`.

import { instanteDeControle } from '../demonstrativo/carga'

export const CONTROLE_PESSOA_PASSADA = 'pessoa_passada'
export const CONTROLE_PESSOA_CURSOR = 'pessoa_cursor'
export const CONTROLE_PESSOA_PAGINAS = 'pessoa_paginas'
export const CONTROLE_PESSOA_INICIADA_EM = 'pessoa_passada_iniciada_em'
/** Gravada pelo banco no fechamento da passada (texto de timestamptz). */
export const CONTROLE_PESSOA_COMPLETA_EM = 'pessoa_passada_completa_em'
/** Quando a última passada ENCOLHEU (guarda de 90% do banco): a próxima espera o mesmo intervalo de uma completa, em vez
 *  de recomeçar no tick seguinte e reler a lista inteira sem parar. Quem avisa é a saúde `parada:pessoas` (28 h sem completa). */
export const CONTROLE_PESSOA_ENCOLHEU_EM = 'pessoa_passada_encolheu_em'
/** Não começa passada nova se a última completa tem menos que isto. */
export const INTERVALO_PASSADA_PESSOAS_MS = 20 * 3_600_000
export const LIMITE_PENDENCIAS_PESSOAS = 100
export const LIMITE_CIDADES = 40
/** Fatia do orçamento (do início do tick) que as cidades podem consumir. */
const FRACAO_ORCAMENTO_CIDADES = 0.3

export interface OpcoesCargaPessoas {
  db: MondeDb
  /** Cliente da API já criado com o prazo do tick (160 s). */
  cliente: ClienteMonde
  /** O passo só começa/continua enquanto `cliente.restaMs()` for MAIOR que isto. */
  reservaMs?: number
  onLog?: (mensagem: string) => void
  /** Relógio injetável (teste). */
  agora?: () => Date
  limiteCidades?: number
}

export interface ResumoCargaPessoas {
  /** `ignorados` = avisados pelo webhook que voltaram sem `id`/`name` válidos: saem do espelho e da fila (a passada faria o
   *  mesmo — item fora da forma não entra), contados aqui em vez de virar erro a cada tick. */
  webhook: { pendentes: number; lidos: number; excluidos: number; ignorados: number }
  cidades: { pendentes: number; lidas: number; gravadas: number; sem_dados: number; ausentes: number }
  passada: {
    /** Passada em curso ao fim do tick (já avançada se a anterior fechou). */
    numero: number
    paginas: number
    itens: number
    /** Itens sem `id` ou sem `name` (ou fora da forma): não gravados. */
    ignorados: number
    /** Número da passada que FECHOU neste tick (`null` = nenhuma). */
    concluida: number | null
    adiada: boolean
    encolheu: boolean
    fechamento?: { situacao: string; removidos: number | null; faltaram: number | null; vistos: number | null; total: number | null }
  }
  erros: string[]
  orcamento_esgotado: boolean
}

/** Item no formato de `monde_pessoa_gravar` (lista FECHADA — o banco recusa o lote com qualquer outra chave). */
export interface ItemPessoaApi {
  id: string
  codigo: number | null
  tipo: string | null
  nome: string
  razao_social: string | null
  documento: string | null
  email: string | null
  telefone: string | null
  celular: string | null
  endereco: string | null
  numero: string | null
  complemento: string | null
  bairro: string | null
  cep: string | null
  cidade_id: string | null
  inscricao_estadual: string | null
  inscricao_municipal: string | null
  criado_em: string | null
}

const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

const vazioParaNulo = (v: string | null | undefined): string | null => {
  if (v === null || v === undefined) return null
  return v.trim() === '' ? null : v
}

function codigoDe(v: PessoaMonde['code']): number | null {
  if (v === null || v === undefined) return null
  const t = String(v).trim()
  return /^\d{1,15}$/.test(t) ? Number(t) : null
}

/**
 * Item da API → `p_itens`. `null` = item sem `id`/`name` válidos (fora da lista, contado). IE só de PJ (em PF o `rg_ie` é
 * o RG — D2). Nada além das 18 chaves da lista fechada sai daqui.
 */
export function mapearPessoa(bruto: unknown): ItemPessoaApi | null {
  const r = zPessoaMonde.safeParse(bruto)
  if (!r.success) return null
  const p = r.data
  // id fora da forma uuid faria o banco recusar o lote INTEIRO (a página ficaria presa até o alarme `parada`).
  if (p.name.trim() === '' || !RE_UUID.test(p.id)) return null
  const a = p.address ?? null
  const cidade = vazioParaNulo(a?.city?.id ?? null)
  const criado = vazioParaNulo(p.created_at)
  return {
    id: p.id,
    codigo: codigoDe(p.code),
    tipo: vazioParaNulo(p.person_kind),
    nome: p.name,
    razao_social: vazioParaNulo(p.legal_name),
    documento: vazioParaNulo(p.cpf_cnpj),
    email: vazioParaNulo(p.email),
    telefone: vazioParaNulo(p.phone_number),
    celular: vazioParaNulo(p.mobile_number),
    endereco: vazioParaNulo(a?.street),
    numero: vazioParaNulo(a?.street_number),
    complemento: vazioParaNulo(a?.additional_info),
    bairro: vazioParaNulo(a?.neighborhood),
    cep: vazioParaNulo(a?.postal_code),
    // uuid inválido faria o banco recusar o lote inteiro: fora da forma, a pessoa entra sem cidade.
    cidade_id: cidade !== null && RE_UUID.test(cidade) ? cidade : null,
    inscricao_estadual: p.person_kind === 'company' ? vazioParaNulo(p.rg_ie) : null,
    inscricao_municipal: vazioParaNulo(p.city_inscription),
    // data ilegível faria o banco recusar o lote inteiro
    criado_em: criado !== null && !Number.isNaN(Date.parse(criado)) ? criado : null,
  }
}

/** Mapeia a lista de uma página; devolve os itens válidos e quantos ficaram de fora. */
export function mapearPagina(data: readonly unknown[]): { itens: ItemPessoaApi[]; ignorados: number } {
  const itens: ItemPessoaApi[] = []
  let ignorados = 0
  for (const x of data) {
    const m = mapearPessoa(x)
    if (m === null) ignorados++
    else itens.push(m)
  }
  return { itens, ignorados }
}

async function rpc(db: MondeDb, fn: string, args?: Record<string, unknown>): Promise<unknown> {
  const { data, error } = await db.rpc(fn, args)
  if (error) throw new Error(`RPC ${fn} falhou: ${JSON.stringify(error)}`)
  return data
}

function objeto(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
}

async function controle(db: MondeDb, chave: string): Promise<string | null> {
  const v = await rpc(db, 'monde_ingest_control_get', { p_chave: chave })
  return v === null || v === undefined || v === '' ? null : String(v)
}

async function definirControle(db: MondeDb, chave: string, valor: string): Promise<void> {
  await rpc(db, 'monde_ingest_control_set', { p_chave: chave, p_valor: valor })
}

function inteiroPositivo(v: string | null): number | null {
  return v !== null && /^\d+$/.test(v) && Number(v) > 0 ? Number(v) : null
}

const numeroOuNulo = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null)

/**
 * Erro seguro para o resumo: só o tipo e o status — nunca o corpo, a URL (o cursor é o nome da pessoa em base64) nem
 * conteúdo. Erro de RPC (mensagem do banco, sem valores: o lote é validado antes do cast) sai truncado.
 */
function erroSeguro(contexto: string, e: unknown): string {
  if (e instanceof ErroMonde) return `${contexto}: ${e.name} (HTTP ${e.status})`
  if (e instanceof ErroFormato) return `${contexto}: ${e.name}`
  if (e instanceof Error && e.message.startsWith('RPC ')) return `${contexto}: ${e.message.slice(0, 200)}`
  return `${contexto}: ${e instanceof Error ? e.name : 'erro desconhecido'}`
}

// `instanteDeControle` (timestamptz em texto → epoch ms) é o MESMO do Demonstrativo: uma cópia só.
export { instanteDeControle }

function lerIds(pend: Record<string, unknown> | null): { ids: string[]; total: number } {
  const bruto: unknown = pend?.ids
  const ids = Array.isArray(bruto) ? bruto.filter((x): x is string => typeof x === 'string') : []
  return { ids, total: numeroOuNulo(pend?.total) ?? ids.length }
}

// ── Passo 1: pendências do webhook ─────────────────────────────────────────────────────────────
/** Devolve `false` quando o tick deve parar (orçamento esgotado ou API fora do ar). */
async function passoWebhook(op: OpcoesCargaPessoas, reserva: number, agora: () => Date, resumo: ResumoCargaPessoas): Promise<boolean> {
  const { db, cliente } = op
  const { ids, total } = lerIds(objeto(await rpc(db, 'monde_pessoa_pendencias', { p_limite: LIMITE_PENDENCIAS_PESSOAS })))
  resumo.webhook.pendentes = total
  if (ids.length === 0) return true

  const inicio = agora().toISOString()
  const itens: ItemPessoaApi[] = []
  const excluidos: string[] = []
  const foraDaForma: string[] = []
  let continuar = true
  for (const id of ids) {
    if (cliente.restaMs() <= reserva) { resumo.orcamento_esgotado = true; continuar = false; break }
    try {
      const obj = await cliente.pessoaPorId(id)
      if (obj === null) { excluidos.push(id); continue }
      const item = mapearPessoa(obj)
      // Fora da forma (sem nome válido): a passada também o deixaria de fora e o apagaria do espelho. Sai da fila agora,
      // contado — antes ficava pendente para sempre e virava erro (e o tick, `erro`) a cada 15 min.
      if (item === null) { excluidos.push(id); foraDaForma.push(id) }
      else itens.push(item)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; continuar = false; break }
      resumo.erros.push(erroSeguro(`pessoa ${id}`, e))
      // Forma inesperada de UM id: só ele fica pendente. Qualquer outra (API fora, 5xx, permissão): para.
      if (!(e instanceof ErroFormato)) { continuar = false; break }
    }
  }

  if (itens.length === 0 && excluidos.length === 0) return continuar
  const ignorados = foraDaForma.length
  try {
    const r = objeto(await rpc(db, 'monde_pessoa_aplicar', { p_itens: itens, p_excluidos: excluidos, p_inicio_leitura: inicio }))
    resumo.webhook.lidos += itens.length
    resumo.webhook.excluidos += excluidos.length - ignorados
    resumo.webhook.ignorados += ignorados
    if (!r) resumo.erros.push('pessoas (webhook): retorno de monde_pessoa_aplicar ilegível.')
    // VISÍVEL, uma vez (a pendência já saiu da fila — não vira erro eterno): se a forma do detalhe mudar, todo id avisado
    // sairia do espelho calado. Só o id (uuid do Monde), nunca nome/documento.
    if (ignorados > 0) {
      const amostra = foraDaForma.slice(0, 5).join(', ')
      resumo.erros.push(`pessoas (webhook): ${ignorados} pessoa(s) relida(s) fora da forma (sem nome válido ou id não-uuid) e tirada(s) do espelho: ${amostra}${ignorados > 5 ? ', …' : ''}.`)
    }
    op.onLog?.(`pessoas: webhook: ${itens.length} lida(s), ${excluidos.length - ignorados} excluída(s), ${ignorados} fora da forma`)
  } catch (e) {
    resumo.erros.push(erroSeguro('pessoas (webhook)', e))
  }
  return continuar
}

// ── Passo 2: cidades ──────────────────────────────────────────────────────────────────────────
async function passoCidades(
  op: OpcoesCargaPessoas, reserva: number, inicioRestaMs: number, resumo: ResumoCargaPessoas,
): Promise<boolean> {
  const { db, cliente } = op
  const limite = op.limiteCidades ?? LIMITE_CIDADES
  const { ids, total } = lerIds(objeto(await rpc(db, 'monde_cidade_pendentes', { p_limite: limite })))
  resumo.cidades.pendentes = total
  if (ids.length === 0) return true
  // O passo só pode gastar ~30% do orçamento do tick (medido pelo que restava ao entrar no PRIMEIRO passo do tick).
  const piso = Math.max(reserva, inicioRestaMs * (1 - FRACAO_ORCAMENTO_CIDADES))

  // 404 ou cidade sem nome ⇒ `{ id, ausente: true }`: o banco grava sem nome e tira da fila por 7 dias (senão a mesma
  // cidade seria pedida a cada tick, para sempre).
  const itens: ({ id: string; nome: string; ibge: string | null; uf: string | null; pais: string | null } | { id: string; ausente: true })[] = []
  let continuar = true
  for (const id of ids) {
    if (cliente.restaMs() <= piso) {
      if (cliente.restaMs() <= reserva) { resumo.orcamento_esgotado = true; continuar = false }
      break
    }
    try {
      const c = await cliente.cidade(id)
      resumo.cidades.lidas++
      const nome = c?.name?.trim() ?? ''
      if (c === null || nome === '') { resumo.cidades.sem_dados++; itens.push({ id, ausente: true }); continue }
      itens.push({
        id,
        nome,
        ibge: c.ibge === null || c.ibge === undefined || String(c.ibge).trim() === '' ? null : String(c.ibge),
        uf: vazioParaNulo(c.state?.acronym),
        pais: vazioParaNulo(c.country?.name),
      })
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; continuar = false; break }
      // Forma inesperada de UMA cidade: marcada ausente (sai da fila por 7 dias) em vez de voltar a cada tick com erro.
      if (e instanceof ErroFormato) { resumo.cidades.sem_dados++; itens.push({ id, ausente: true }); continue }
      resumo.erros.push(erroSeguro(`cidade ${id}`, e))
      continuar = false
      break
    }
  }
  if (itens.length > 0) {
    try {
      const r = objeto(await rpc(db, 'monde_cidade_gravar', { p_itens: itens }))
      resumo.cidades.gravadas += numeroOuNulo(r?.gravadas) ?? 0
      resumo.cidades.ausentes += numeroOuNulo(r?.ausentes) ?? 0
      op.onLog?.(`pessoas: cidades: ${itens.length} lida(s)`)
    } catch (e) {
      resumo.erros.push(erroSeguro('cidades', e))
    }
  }
  return continuar
}

// ── Passo 3: passada diária ───────────────────────────────────────────────────────────────────
async function passoPassada(op: OpcoesCargaPessoas, reserva: number, agora: () => Date, resumo: ResumoCargaPessoas): Promise<void> {
  const { db, cliente } = op
  let passada = inteiroPositivo(await controle(db, CONTROLE_PESSOA_PASSADA)) ?? 1
  let cursor = await controle(db, CONTROLE_PESSOA_CURSOR)
  const iniciadaEm = await controle(db, CONTROLE_PESSOA_INICIADA_EM)
  let paginas = Number((await controle(db, CONTROLE_PESSOA_PAGINAS)) ?? '0')
  if (!Number.isInteger(paginas) || paginas < 0) paginas = 0
  resumo.passada.numero = passada

  // Cadência (D3): uma completa por dia. Passada em curso (cursor guardado OU iniciada e não fechada) sempre continua.
  if (cursor === null && iniciadaEm === null) {
    const completaEm = instanteDeControle(await controle(db, CONTROLE_PESSOA_COMPLETA_EM))
    const encolheuEm = instanteDeControle(await controle(db, CONTROLE_PESSOA_ENCOLHEU_EM))
    const ultima = Math.max(completaEm ?? -Infinity, encolheuEm ?? -Infinity)
    if (Number.isFinite(ultima) && agora().getTime() - ultima < INTERVALO_PASSADA_PESSOAS_MS) {
      resumo.passada.adiada = true
      return
    }
    await definirControle(db, CONTROLE_PESSOA_INICIADA_EM, agora().toISOString())
    paginas = 0
  }

  const limpar = async () => {
    await definirControle(db, CONTROLE_PESSOA_CURSOR, '')
    await definirControle(db, CONTROLE_PESSOA_PAGINAS, '0')
    await definirControle(db, CONTROLE_PESSOA_INICIADA_EM, '')
  }

  for (;;) {
    if (cliente.restaMs() <= reserva) { resumo.orcamento_esgotado = true; return }

    let pagina: Awaited<ReturnType<ClienteMonde['listarPessoas']>>
    try {
      pagina = await cliente.listarPessoas(cursor)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; return }
      // Cursor recusado (4xx no MEIO da passada; 429 já vira ErroTransitorio): recomeça a passada, mesmo número.
      // Só os status de "cursor inválido": 401/403 (chave expirada, sem permissão) caem no erro comum e NÃO zeram a passada.
      if (cursor !== null && e instanceof ErroMonde && !(e instanceof ErroTransitorio) && [400, 404, 410, 422].includes(e.status)) {
        resumo.erros.push(`pessoas: cursor recusado pela API (HTTP ${e.status}) — a passada ${passada} recomeça do início.`)
        await limpar()
        return
      }
      resumo.erros.push(erroSeguro('pessoas (lista)', e))
      return
    }

    const proximo = pagina.pagination.has_next_page ? (pagina.pagination.next_cursor ?? null) : null
    if (pagina.pagination.has_next_page && !proximo) {
      resumo.erros.push('pessoas: has_next_page sem next_cursor.')
      return
    }
    // Itens primeiro, controle DEPOIS: queda no meio relê a página (upsert idempotente), nunca pula uma.
    const { itens, ignorados } = mapearPagina(pagina.data)
    const r = objeto(await rpc(db, 'monde_pessoa_gravar', { p_itens: itens, p_passada: passada }))
    paginas++
    resumo.passada.paginas++
    resumo.passada.itens += itens.length
    resumo.passada.ignorados += ignorados
    const gravados = numeroOuNulo(r?.gravados)
    if (gravados !== null && gravados !== itens.length) {
      resumo.erros.push(`pessoas: enviei ${itens.length} item(ns) e o banco gravou ${gravados}.`)
    }

    if (proximo !== null) {
      await definirControle(db, CONTROLE_PESSOA_CURSOR, proximo)
      await definirControle(db, CONTROLE_PESSOA_PAGINAS, String(paginas))
      cursor = proximo
      continue
    }

    // Última página: fecha a passada (falta +1; 2 faltas = saiu; guarda de encolhimento; refaz o vínculo automático).
    const f = objeto(await rpc(db, 'monde_pessoa_fechar_passada', { p_passada: passada, p_paginas: paginas }))
    const situacao = typeof f?.situacao === 'string' ? f.situacao : 'ilegível'
    resumo.passada.fechamento = {
      situacao, removidos: numeroOuNulo(f?.removidos), faltaram: numeroOuNulo(f?.faltaram),
      vistos: numeroOuNulo(f?.vistos), total: numeroOuNulo(f?.total),
    }
    if (situacao === 'encolheu') {
      // O banco não apagou nem contou nada e não avançou o nº da passada: limpa o cursor (a próxima passada recomeça).
      resumo.passada.encolheu = true
      resumo.erros.push(`pessoas: passada ${passada} encolheu (guarda de 90%) — nada apagado; a próxima espera 20 h.`)
      await limpar()
      await definirControle(db, CONTROLE_PESSOA_ENCOLHEU_EM, agora().toISOString())
      return
    }
    if (situacao !== 'ok') {
      resumo.erros.push(`pessoas: fechamento da passada ${passada} não confirmado (${situacao}).`)
    }
    resumo.passada.concluida = passada
    passada++
    resumo.passada.numero = passada
    // O banco já gravou `pessoa_passada` (+1), `pessoa_passada_completa_em` etc. no fechamento.
    await limpar()
    op.onLog?.(`pessoas: passada ${passada - 1} fechada (${paginas} página(s))`)
    return
  }
}

/** Um tick de Pessoas. NUNCA lança: tudo vira `resumo.erros`. */
export async function executarCargaPessoas(op: OpcoesCargaPessoas): Promise<ResumoCargaPessoas> {
  const agora = op.agora ?? (() => new Date())
  const reserva = op.reservaMs ?? 0
  const resumo: ResumoCargaPessoas = {
    webhook: { pendentes: 0, lidos: 0, excluidos: 0, ignorados: 0 },
    cidades: { pendentes: 0, lidas: 0, gravadas: 0, sem_dados: 0, ausentes: 0 },
    passada: { numero: 1, paginas: 0, itens: 0, ignorados: 0, concluida: null, adiada: false, encolheu: false },
    erros: [], orcamento_esgotado: false,
  }
  const inicioRestaMs = op.cliente.restaMs()
  // Cada passo é isolado: erro de RPC num deles vai para `erros` e não impede os seguintes (só a falta de API/orçamento para).
  let seguir = true
  try {
    seguir = await passoWebhook(op, reserva, agora, resumo)
  } catch (e) {
    if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; seguir = false }
    else resumo.erros.push(erroSeguro('pessoas (webhook)', e))
  }
  if (seguir) {
    try {
      seguir = await passoCidades(op, reserva, inicioRestaMs, resumo)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; seguir = false }
      else resumo.erros.push(erroSeguro('cidades', e))
    }
  }
  if (seguir) {
    try {
      await passoPassada(op, reserva, agora, resumo)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) resumo.orcamento_esgotado = true
      else resumo.erros.push(erroSeguro('pessoas (passada)', e))
    }
  }
  // Visível uma vez por tick (o item segue fora do espelho; a passada do dia seguinte o conta de novo, se continuar assim).
  if (resumo.passada.ignorados > 0) {
    resumo.erros.push(`pessoas: ${resumo.passada.ignorados} item(ns) da listagem fora da forma (sem nome válido ou id não-uuid) ficaram de fora do espelho.`)
  }
  return resumo
}
