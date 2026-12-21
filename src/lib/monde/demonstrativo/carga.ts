import { OrcamentoEsgotado, ErroTransitorio, ErroMonde, ErroFormato, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import {
  ErroDemonstrativo, transformarPaginaVendasDemonstrativo, transformarPaginaReembolsos, transformarReembolso, somaCentavosDem,
  type LinhaDemVenda, type LinhaDemReembolso,
} from './transform'

// Leituras do Demonstrativo pela API (v6.6.4, spec M4–M6 §1): passo do tick `vendas-produto`, DEPOIS de
// `executarCargaVendasProduto`, sob o mesmo lock e o mesmo cliente (o RITMO da API é compartilhado). Biblioteca
// PURA em relação à rota: recebe `db` (RPC frouxa) e o cliente (que carrega o orçamento de tempo da invocação).
//
// Dois passos, nesta ordem, cada um só enquanto `cliente.restaMs() > reservaMs`:
//   1. VENDAS — faixas pendentes (`monde_dem_venda_pendencias`), mais recente primeiro: lê o relatório inteiro
//      da faixa (vendas fechadas, produtos ativos e cancelados) e substitui o intervalo atomicamente.
//   2. REEMBOLSOS — `/refunds` não tem filtro incremental: manter em dia = reler a lista inteira (~208 páginas),
//      DIVIDIDA entre os ticks (D7). Cursor, nº da passada e páginas da passada vivem em `monde.ingest_control`.
//      v6.6.5 (D8): o webhook `refunds.changed`/`refunds.deleted` avisa os ids; ANTES da passada o tick relê cada id
//      em `GET /refunds/{id}` (200 = grava se mudou; 404 ou sem emissão = apaga) e aplica numa chamada
//      (`monde_dem_reembolso_aplicar`). Vista a 1ª entrega (`dem_reemb_webhook_desde`), a passada completa cai para
//      1 por dia: não começa uma nova se a última fechou há menos de 23 h.
//
// NUNCA lança: tudo vira `erros`; a rota decide o que fazer (aqui os erros NÃO mudam o status da execução).

export const CONTROLE_REEMB_PASSADA = 'dem_reemb_passada'
export const CONTROLE_REEMB_CURSOR = 'dem_reemb_cursor'
export const CONTROLE_REEMB_PAGINAS = 'dem_reemb_paginas'
/** v6.6.5: gravada pelo banco na 1ª entrega de `refunds.*`; presente ⇒ o webhook está vivo e a passada espaça. */
export const CONTROLE_REEMB_WEBHOOK_DESDE = 'dem_reemb_webhook_desde'
/** v6.6.5: quando a última passada completa fechou (texto de timestamptz; gravada pelo banco no fechamento). */
export const CONTROLE_REEMB_PASSADA_COMPLETA_EM = 'dem_reemb_passada_completa_em'
/** Com o webhook ativo, não começa passada nova se a última completa tem menos que isto. */
export const INTERVALO_PASSADA_COM_WEBHOOK_MS = 23 * 3_600_000
/** Ids de reembolso relidos por tick (a 1,3 s por chamada; o resto fica pendente para o próximo). */
const LIMITE_PENDENCIAS_REEMB_WEBHOOK = 100
/** Faixas pedidas ao banco por tick. */
export const LIMITE_PENDENCIAS_DEM = 30
/** Teto de páginas por faixa — uma faixa cabe num mês (~1.500 linhas ≈ 30 páginas); estourou ⇒ filtro ignorado. */
export const TETO_PAGINAS_FAIXA_DEM = 80
const RE_DATA = /^\d{4}-\d{2}-\d{2}$/

export interface OpcoesLeiturasDemonstrativo {
  db: MondeDb
  /**
   * Cliente da API já criado com o `prazo` PRÓPRIO do passo (o que limita também as esperas de repetição) e o ritmo
   * compartilhado com a carga de Vendas por produto (`RitmoCompartilhado`).
   */
  cliente: ClienteMonde
  /** O passo só começa/continua enquanto `cliente.restaMs()` for MAIOR que isto. */
  reservaMs: number
  onLog?: (mensagem: string) => void
  /** Relógio injetável (teste). */
  agora?: () => Date
  tetoPaginasFaixa?: number
  limitePendencias?: number
}

export interface ResumoLeiturasDemonstrativo {
  vendas: { faixas: number; paginas: number; inseridas: number; removidas: number }
  reembolsos: {
    paginas: number
    itens: number
    /** Ocorrências repetidas de um mesmo id (na página ou entre páginas do tick): vale a última; não é erro. */
    duplicados: number
    /** Itens sem `issue_date` (fora do Demonstrativo; não gravados) vistos neste tick. */
    sem_emissao: number
    /** Passada em curso ao fim do tick (já avançada se a anterior fechou). */
    passada: number
    /** Número da passada que FECHOU neste tick (`null` = nenhuma). */
    passada_concluida: number | null
    fechamento?: Record<string, unknown>
    /** v6.6.5: reembolsos avisados pelo webhook — `pendentes` = total na fila ao início; lidos/excluídos = aplicados neste tick. */
    webhook: { pendentes: number; lidos: number; excluidos: number }
    /** v6.6.5: a passada completa não começou porque a última é recente e o webhook está ativo. */
    passada_adiada: boolean
  }
  erros: string[]
  orcamento_esgotado: boolean
}

/** Teto de páginas estourado — a API ignorou um filtro ou a paginação não termina. */
export class ErroTetoPaginasDem extends Error {
  constructor(contexto: string, teto: number) {
    super(`[monde:demonstrativo] ${contexto}: mais de ${teto} páginas — filtro ignorado ou paginação sem fim; nada foi gravado.`)
    this.name = 'ErroTetoPaginasDem'
  }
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

const msg = (e: unknown): string => (e instanceof Error ? e.message : String(e))

// ── Passo 1: vendas ─────────────────────────────────────────────────────────────────────────
interface Faixa { de: string; ate: string }

function lerFaixas(data: unknown): Faixa[] {
  if (data === null || data === undefined) return []
  if (!Array.isArray(data)) throw new Error('RPC monde_dem_venda_pendencias devolveu formato inesperado.')
  return data.map((f) => {
    const o = objeto(f)
    const de = typeof o?.de === 'string' ? o.de.slice(0, 10) : ''
    const ate = typeof o?.ate === 'string' ? o.ate.slice(0, 10) : ''
    if (!RE_DATA.test(de) || !RE_DATA.test(ate)) throw new Error('RPC monde_dem_venda_pendencias devolveu faixa inválida.')
    return { de, ate }
  })
}

async function lerFaixa(op: OpcoesLeiturasDemonstrativo, faixa: Faixa, resumo: ResumoLeiturasDemonstrativo): Promise<LinhaDemVenda[]> {
  const teto = op.tetoPaginasFaixa ?? TETO_PAGINAS_FAIXA_DEM
  const ctx = { de: faixa.de, ate: faixa.ate, vistos: new Set<string>() }
  const linhas: LinhaDemVenda[] = []
  let cursor: string | null = null
  let paginas = 0
  for (;;) {
    // A reserva vale TAMBÉM no meio da faixa: sem isto uma faixa começada aos 109 s correria até o prazo da
    // invocação e passaria dos 120 s do pg_net do cron. A faixa em curso é descartada (nada foi gravado).
    if (paginas > 0 && op.cliente.restaMs() <= op.reservaMs) throw new OrcamentoEsgotado()
    const pagina = await op.cliente.relatorioVendasDemonstrativo(faixa.de, faixa.ate, cursor)
    paginas++
    resumo.vendas.paginas++
    linhas.push(...transformarPaginaVendasDemonstrativo(pagina.data, ctx))
    if (!pagina.pagination.has_next_page) return linhas
    if (paginas >= teto) throw new ErroTetoPaginasDem(`faixa ${faixa.de}..${faixa.ate}`, teto)
    cursor = pagina.pagination.next_cursor ?? null
    if (!cursor) throw new ErroDemonstrativo('CURSOR_AUSENTE', `faixa ${faixa.de}..${faixa.ate}: has_next_page sem next_cursor.`)
  }
}

/** O banco devolve o que gravou: confere contagem e somas (em centavos) contra o que foi enviado. */
function conferirRetorno(faixa: Faixa, linhas: readonly LinhaDemVenda[], r: Record<string, unknown> | null, resumo: ResumoLeiturasDemonstrativo): void {
  const rotulo = `faixa ${faixa.de}..${faixa.ate}`
  if (!r) { resumo.erros.push(`${rotulo}: retorno de monde_dem_venda_substituir ilegível.`); return }
  if (Number(r.inseridas) !== linhas.length) {
    resumo.erros.push(`${rotulo}: enviei ${linhas.length} linha(s) e o banco inseriu ${String(r.inseridas)}.`)
  }
  const esperado = { centavos_comissao: somaCentavosDem(linhas, 'comissao'), centavos_valor_total: somaCentavosDem(linhas, 'valor_total') }
  for (const campo of ['centavos_comissao', 'centavos_valor_total'] as const) {
    const gravado = r[campo]
    // Campo ausente no retorno não é divergência (a contagem acima é a conferência mínima).
    if (gravado !== undefined && gravado !== null && Number(gravado) !== esperado[campo]) {
      resumo.erros.push(`${rotulo}: ${campo} enviado ${esperado[campo]}, gravado ${String(gravado)}.`)
    }
  }
}

/** Devolve `false` quando o tick deve parar de vez (orçamento ou falha que repetiria nas demais faixas). */
async function passoVendas(op: OpcoesLeiturasDemonstrativo, agora: () => Date, resumo: ResumoLeiturasDemonstrativo): Promise<boolean> {
  const { db, cliente } = op
  const faixas = lerFaixas(await rpc(db, 'monde_dem_venda_pendencias', { p_limite: op.limitePendencias ?? LIMITE_PENDENCIAS_DEM }))
  for (const faixa of faixas) {
    if (cliente.restaMs() <= op.reservaMs) { resumo.orcamento_esgotado = true; return false }
    // Capturado ANTES da 1ª página: pendência marcada depois não pode ser limpa por esta leitura (o banco só
    // limpa `marcado_em <= p_inicio_leitura`). Sem recuo de propósito, como na v6.6.0.
    const inicioLeitura = agora().toISOString()
    try {
      const linhas = await lerFaixa(op, faixa, resumo)
      // Faixa SEM linhas também substitui: é assim que o item removido/cancelado sai e a pendência é limpa.
      const r = objeto(await rpc(db, 'monde_dem_venda_substituir', {
        p_de: faixa.de, p_ate: faixa.ate, p_linhas: linhas, p_inicio_leitura: inicioLeitura,
      }))
      resumo.vendas.faixas++
      resumo.vendas.inseridas += linhas.length
      resumo.vendas.removidas += typeof r?.removidas === 'number' ? r.removidas : 0
      conferirRetorno(faixa, linhas, r, resumo)
      op.onLog?.(`demonstrativo: faixa ${faixa.de}..${faixa.ate}: ${linhas.length} linha(s)`)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; return false }
      resumo.erros.push(`faixa ${faixa.de}..${faixa.ate}: ${msg(e)}`)
      // Falha só desta faixa (conteúdo: guarda do transform, cursor ausente, teto de páginas, envelope fora da forma):
      // segue para a próxima, senão a mais recente trava a fila — e os reembolsos continuam rodando.
      // Qualquer outra (API fora do ar, permissão, banco) repetiria nas demais: encerra o passo (e pula os reembolsos).
      if (!(e instanceof ErroDemonstrativo || e instanceof ErroTetoPaginasDem || e instanceof ErroFormato)) return false
    }
  }
  return true
}

// ── Passo 2: reembolsos ─────────────────────────────────────────────────────────────────────
/** Mensagem de erro de UM reembolso: só o id (uuid) e o tipo do erro — nunca conteúdo do item (pessoa, descrição). */
function erroDoReembolso(id: string, e: unknown): string {
  if (e instanceof ErroDemonstrativo) return `reembolso ${id}: ${e.name} (${e.codigo})`
  if (e instanceof ErroMonde) return `reembolso ${id}: ${e.name} (HTTP ${e.status})`
  return `reembolso ${id}: ${e instanceof Error ? e.name : 'erro desconhecido'}`
}

/**
 * Sub-passo do webhook (v6.6.5, D8): relê, por id, os reembolsos avisados (`refunds.changed`/`refunds.deleted`) e aplica
 * numa chamada só. 200 = item (grava se mudou); 404 ou sem `issue_date` = fora do Demonstrativo (apaga). A pendência só é
 * limpa pelo banco até `p_inicio_leitura` (capturado ANTES da 1ª leitura): aviso que chegou durante a leitura vira releitura.
 * Devolve `false` quando o tick deve parar (orçamento esgotado ou API fora do ar: a passada repetiria a falha); o erro de
 * conteúdo de UM id só registra e deixa os outros e a passada seguirem.
 */
async function passoPendenciasWebhook(op: OpcoesLeiturasDemonstrativo, agora: () => Date, resumo: ResumoLeiturasDemonstrativo): Promise<boolean> {
  const { db, cliente } = op
  const pend = objeto(await rpc(db, 'monde_dem_reembolso_pendencias', { p_limite: LIMITE_PENDENCIAS_REEMB_WEBHOOK }))
  const bruto: unknown = pend?.ids
  const ids = Array.isArray(bruto) ? bruto.filter((x): x is string => typeof x === 'string') : []
  resumo.reembolsos.webhook.pendentes = typeof pend?.total === 'number' ? pend.total : ids.length
  if (ids.length === 0) return true

  const inicio = agora().toISOString()
  const itens: LinhaDemReembolso[] = []
  const excluidos: string[] = []
  let continuar = true
  for (const id of ids) {
    if (cliente.restaMs() <= op.reservaMs) { resumo.orcamento_esgotado = true; continuar = false; break }
    try {
      const obj = await cliente.reembolso(id)
      const item = obj === null ? null : transformarReembolso(obj)
      if (item === null) excluidos.push(id)
      else itens.push(item)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; continuar = false; break }
      resumo.erros.push(erroDoReembolso(id, e))
      // Conteúdo do id (guarda do transform): só ele fica pendente, os outros seguem. Qualquer outra (API fora, 5xx): para.
      if (!(e instanceof ErroDemonstrativo || e instanceof ErroFormato)) { continuar = false; break }
    }
  }

  if (itens.length === 0 && excluidos.length === 0) return continuar
  try {
    const r = objeto(await rpc(db, 'monde_dem_reembolso_aplicar', { p_itens: itens, p_excluidos: excluidos, p_inicio_leitura: inicio }))
    resumo.reembolsos.webhook.lidos += itens.length
    resumo.reembolsos.webhook.excluidos += excluidos.length
    if (!r) resumo.erros.push('reembolsos (webhook): retorno de monde_dem_reembolso_aplicar ilegível.')
    op.onLog?.(`demonstrativo: webhook de reembolsos: ${itens.length} lido(s), ${excluidos.length} excluído(s)`)
  } catch (e) {
    resumo.erros.push(`reembolsos (webhook): ${msg(e)}`)
  }
  return continuar
}

/**
 * `timestamptz` em texto do Postgres (ex.: `2026-12-21 12:23:21.787991-03`) → epoch ms; `null` se não reconhece.
 * `Date.parse` não aceita espaço, fração de 6 dígitos nem offset de 2 dígitos, então normaliza antes. Sem offset ⇒ UTC.
 */
export function instanteDeControle(texto: string | null): number | null {
  if (texto === null) return null
  const m = /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}(?::?\d{2})?)?$/.exec(texto.trim())
  if (!m) return null
  const fracao = (m[3] ?? '0').slice(0, 3).padEnd(3, '0')
  let off = m[4] ?? 'Z'
  if (off !== 'Z') {
    const d = off.replace(':', '')
    off = `${d.slice(0, 3)}:${d.length > 3 ? d.slice(3, 5) : '00'}`
  }
  const ms = Date.parse(`${m[1]}T${m[2]}.${fracao}${off}`)
  return Number.isNaN(ms) ? null : ms
}

async function passoReembolsos(op: OpcoesLeiturasDemonstrativo, agora: () => Date, resumo: ResumoLeiturasDemonstrativo): Promise<void> {
  const { db, cliente } = op
  // Antes da passada: o que o webhook avisou. Falha aqui (inclui a RPC) não impede a passada.
  try {
    if (!(await passoPendenciasWebhook(op, agora, resumo))) return
  } catch (e) {
    resumo.erros.push(`reembolsos (webhook): ${msg(e)}`)
  }

  let passada = inteiroPositivo(await controle(db, CONTROLE_REEMB_PASSADA)) ?? 1
  let cursor = await controle(db, CONTROLE_REEMB_CURSOR)
  let paginas = Number(await controle(db, CONTROLE_REEMB_PAGINAS) ?? '0')
  if (!Number.isInteger(paginas) || paginas < 0) paginas = 0
  resumo.reembolsos.passada = passada

  // Cadência (D8): com o webhook ativo, a passada completa cai para 1 por dia. Passada em curso sempre continua.
  if (cursor === null) {
    const desde = await controle(db, CONTROLE_REEMB_WEBHOOK_DESDE)
    if (desde !== null) {
      const completaEm = instanteDeControle(await controle(db, CONTROLE_REEMB_PASSADA_COMPLETA_EM))
      if (completaEm !== null && agora().getTime() - completaEm < INTERVALO_PASSADA_COM_WEBHOOK_MS) {
        resumo.reembolsos.passada_adiada = true
        return
      }
    }
  }
  const vistos = new Set<string>()

  for (;;) {
    if (cliente.restaMs() <= op.reservaMs) { resumo.orcamento_esgotado = true; return }

    let pagina: Awaited<ReturnType<ClienteMonde['reembolsos']>>
    try {
      pagina = await cliente.reembolsos(cursor)
    } catch (e) {
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; return }
      // Cursor recusado (4xx no MEIO da passada; 429 já vira ErroTransitorio): recomeça a passada, mesmo número.
      if (cursor !== null && e instanceof ErroMonde && !(e instanceof ErroTransitorio) && e.status >= 400 && e.status < 500) {
        resumo.erros.push(`reembolsos: cursor recusado pela API (HTTP ${e.status}) — a passada ${passada} recomeça do início.`)
        await definirControle(db, CONTROLE_REEMB_CURSOR, '')
        await definirControle(db, CONTROLE_REEMB_PAGINAS, '0')
        return
      }
      resumo.erros.push(`reembolsos: ${msg(e)}`)
      return
    }

    const proximo = pagina.pagination.has_next_page ? (pagina.pagination.next_cursor ?? null) : null
    if (pagina.pagination.has_next_page && !proximo) {
      resumo.erros.push('reembolsos: has_next_page sem next_cursor.')
      return
    }
    // Itens primeiro, controle DEPOIS: queda no meio relê a página (upsert idempotente), nunca pula uma.
    const { itens: linhas, duplicados, semEmissao } = transformarPaginaReembolsos(pagina.data, vistos)
    const r = objeto(await rpc(db, 'monde_dem_reembolso_gravar', { p_itens: linhas, p_passada: passada }))
    paginas++
    resumo.reembolsos.paginas++
    resumo.reembolsos.itens += linhas.length
    resumo.reembolsos.duplicados += duplicados
    resumo.reembolsos.sem_emissao += semEmissao
    if (r && r.gravados !== undefined && Number(r.gravados) !== linhas.length) {
      resumo.erros.push(`reembolsos: enviei ${linhas.length} item(ns) e o banco gravou ${String(r.gravados)}.`)
    }

    if (proximo !== null) {
      await definirControle(db, CONTROLE_REEMB_CURSOR, proximo)
      await definirControle(db, CONTROLE_REEMB_PAGINAS, String(paginas))
      cursor = proximo
      continue
    }

    // Última página: fecha a passada (apaga o que faltou em duas passadas, com guarda de encolhimento).
    const fechamento = objeto(await rpc(db, 'monde_dem_reembolso_fechar_passada', { p_passada: passada, p_paginas: paginas }))
    if (fechamento) resumo.reembolsos.fechamento = fechamento
    if (fechamento?.situacao !== 'ok') {
      resumo.erros.push(`reembolsos: fechamento da passada ${passada} não confirmado (${String(fechamento?.situacao ?? 'ilegível')}).`)
    }
    resumo.reembolsos.passada_concluida = passada
    passada++
    resumo.reembolsos.passada = passada
    await definirControle(db, CONTROLE_REEMB_PASSADA, String(passada))
    await definirControle(db, CONTROLE_REEMB_CURSOR, '')
    await definirControle(db, CONTROLE_REEMB_PAGINAS, '0')
    op.onLog?.(`demonstrativo: passada ${passada - 1} de reembolsos fechada (${paginas} página(s))`)
    return
  }
}

/** Um tick das leituras do Demonstrativo. NUNCA lança: tudo vira `resumo.erros`. */
export async function executarLeiturasDemonstrativo(op: OpcoesLeiturasDemonstrativo): Promise<ResumoLeiturasDemonstrativo> {
  const agora = op.agora ?? (() => new Date())
  const resumo: ResumoLeiturasDemonstrativo = {
    vendas: { faixas: 0, paginas: 0, inseridas: 0, removidas: 0 },
    reembolsos: { paginas: 0, itens: 0, duplicados: 0, sem_emissao: 0, passada: 1, passada_concluida: null,
      webhook: { pendentes: 0, lidos: 0, excluidos: 0 }, passada_adiada: false,
    },
    erros: [], orcamento_esgotado: false,
  }
  try {
    const seguir = await passoVendas(op, agora, resumo)
    if (seguir) await passoReembolsos(op, agora, resumo)
  } catch (e) {
    if (e instanceof OrcamentoEsgotado) resumo.orcamento_esgotado = true
    else resumo.erros.push(msg(e))
  }
  return resumo
}
