import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import type { AlarmeContasApiDivergencia } from '@/lib/email/template'
import { abrirIncidente, resolverIncidente, marcarNotificado, comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { enviarAlarmeIngestao } from '@/lib/email/alarme-ingestao'
import { erroRpcDe } from './carga'

// Conferência do ESPELHO DE CONTAS do Monde (v6.6.2, ADR-0187) contra as três bases de upload que ele substitui:
// Em aberto, Movimentação e Contas a receber. Três tempos, todos aqui:
//   1. `monde_ct_conferir` (só leitura) compara o arquivo da última carga aplicada com o espelho;
//   2. o PORTÃO (TS) decide se o espelho já está em condições de ser comparado. Portão VERMELHO grava uma
//      conferência `parcial` (sem divergentes) e pede ao carregador o que falta (varredura de abertas / releitura
//      de dias da Movimentação) — não abre nem resolve alarme. Portão VERDE relê o que diverge, reconfere e
//      classifica cada divergência: atrasada (sumiu depois da releitura), em trânsito (alterada depois da
//      exportação — por alteração conhecida ou pelo /logs da conta), real (sem explicação) ou não classificada
//      (não coube nos tetos / sem acesso ao /logs: a RPC converte em real na 3ª execução sem prova);
//   3. o alarme de ESTADO `contas_api_divergencia` (chave = a base): reais > 0 abre (só a 1ª abertura notifica),
//      gravação `completa` com reais = 0 resolve, o resto não mexe. Nunca `dispararAlarmeDeEvento` (resolveria
//      logo depois de notificar). Retorno ilegível de RPC NUNCA vira "zero divergências".
//    Alarme que NÃO se aplicou (abrir → null; resolver falhou) não se perde: a decisão fica em `ct_alarme_pendente:<base>`
//    (a próxima execução a reaplica ANTES do `conferir`, porque a carga já sai `ja_conferida`) e a base sai `erro`.
// Tudo que é API do Monde chega por INJEÇÃO (`comApi`, que a rota implementa tomando o lock): só se pede quando há
// base com portão verde E divergentes; o resto é só banco e não precisa de lock.

export const TIPO_ALARME_CONTAS = 'contas_api_divergencia' as const
export const BASES_CONFERIDAS = ['lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber'] as const
export type BaseConferida = (typeof BASES_CONFERIDAS)[number]

export const FOLGA_PADRAO_MIN = 5
/** Linhas de amostra no e-mail (a lista completa fica em `monde.contas_conferencia`/`contas_divergencia`). */
export const AMOSTRA_NO_EMAIL = 5
/** Tetos por EXECUÇÃO (as três bases juntas). O limite que manda de fato é o PRAZO do cliente da API (a rota dá à
 *  conferência ~100 s de API, a 1 chamada / 1,3 s): o que não couber nele sai `nao_classificada`, nunca `real`. */
export const TETOS_PADRAO = { releitura: 120, numero: 20, logs: 60 } as const

/** Chaves de controle (`monde.ingest_control`, só prefixo `ct_`). */
export const CHAVE_HISTORICO_CONCLUIDO = 'ct_historico_concluido_em'
export const CHAVE_PEDIDO_ABERTAS = 'ct_pedido_abertas'
export const CHAVE_PEDIDO_MOVIMENTOS = 'ct_pedido_movimentos'

export type ClasseDivergencia = 'atrasada' | 'em_transito' | 'real' | 'nao_classificada'

export interface ApiConferencia {
  /** Relê o DETALHE de cada conta (grava no espelho). Devolve contagens; `falhas` = ids que não foram lidos. */
  relerDetalhes(ids: string[]): Promise<{ lidas: number; excluidas: number; falhas: number }>
  /** Instantes (ISO UTC) dos registros de /logs da conta; `null` = sem acesso/404. */
  instantesDeLogs(contaId: string): Promise<string[] | null>
  /** Ids achados por número (já gravados no espelho e com detalhe lido). Custa 1 página de lista. */
  buscarPorNumero(numero: string): Promise<string[]>
}

export interface Tetos { releitura: number; numero: number; logs: number }

// ── Leitura do retorno de `monde_ct_conferir` (ilegível ⇒ null) ────────────────────────────────────────────────

// (exportados desde a v6.6.3: a conferência da SOMBRA lê os retornos das RPCs dela com as mesmas regras)
export function objeto(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
}
export function inteiro(v: unknown): number | null {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN
  return Number.isInteger(n) && n >= 0 ? n : null
}
export function numeroOuNulo(v: unknown): number | null {
  if (typeof v === 'number') return Number.isFinite(v) ? v : null
  if (typeof v === 'string' && v.trim() !== '') { const n = Number(v); return Number.isFinite(n) ? n : null }
  return null
}
export function texto(v: unknown): string | null {
  return typeof v === 'string' && v !== '' ? v : null
}
export function instante(v: unknown): number | null {
  if (typeof v !== 'string') return null
  const t = Date.parse(v)
  return Number.isFinite(t) ? t : null
}

export interface DivergenteLido {
  chave: string
  numero: string | null
  data: string | null
  valor_upload: number | null
  valor_api: number | null
  contas: string[]
  alteracao: { inicio: string; fim: string; fonte: string } | null
  detalhe_lido_em: string | null
}

export interface PortaoLido {
  varredura_abertas: { iniciada_em: string | null; concluida_em: string | null } | null
  fila_prioridade_0: number
  fila_prioridade_1: number
  fila_com_falha: number
  /** Só na Movimentação. */
  mov: {
    dias_sem_leitura: number
    dias_sem_leitura_amostra: string[]
    dias_lidos_antes_de_t_upload: number
    movimentos_sem_detalhe: number
    movimentos_sem_conta: number
    fila_contas_liquidadas_na_janela: number
    fila_contas_liquidadas_na_janela_com_falha: number
    movimentos_multi_conta: number
  } | null
}

export interface ConferirPronta {
  situacao: 'pronta'
  cargaId: string
  tUpload: string
  corte: string
  janela: { inicio: string | null; fim: string | null }
  portao: PortaoLido
  contagens: { titulosUpload: number; titulosApi: number; iguais: number; divergentes: number }
  divergentes: DivergenteLido[]
  truncado: boolean
}
export type ConferirLido = { situacao: 'sem_carga' | 'ja_conferida' } | ConferirPronta

function lerDivergente(v: unknown): DivergenteLido | null {
  const o = objeto(v)
  if (!o) return null
  const chave = texto(o.chave)
  if (!chave || !Array.isArray(o.contas) || !o.contas.every((c) => typeof c === 'string')) return null
  let alteracao: DivergenteLido['alteracao'] = null
  if (o.alteracao !== null && o.alteracao !== undefined) {
    const a = objeto(o.alteracao)
    const inicio = a ? texto(a.inicio) : null
    // Alteração malformada NÃO vira "sem alteração": o lote inteiro fica ilegível.
    if (!a || !inicio || instante(inicio) === null) return null
    alteracao = { inicio, fim: texto(a.fim) ?? inicio, fonte: texto(a.fonte) ?? '' }
  }
  return {
    chave,
    numero: texto(o.numero),
    data: typeof o.data === 'string' && /^\d{4}-\d{2}-\d{2}/.test(o.data) ? o.data.slice(0, 10) : null,
    valor_upload: numeroOuNulo(o.valor_upload),
    valor_api: numeroOuNulo(o.valor_api),
    contas: o.contas as string[],
    alteracao,
    detalhe_lido_em: texto(o.detalhe_lido_em),
  }
}

function lerPortao(v: unknown, base: BaseConferida): PortaoLido | null {
  const o = objeto(v)
  if (!o) return null
  const f0 = inteiro(o.fila_prioridade_0)
  const f1 = inteiro(o.fila_prioridade_1)
  const fFalha = inteiro(o.fila_com_falha)
  if (f0 === null || f1 === null || fFalha === null) return null
  let varredura: PortaoLido['varredura_abertas'] = null
  if (o.varredura_abertas !== null && o.varredura_abertas !== undefined) {
    const vr = objeto(o.varredura_abertas)
    if (!vr) return null
    varredura = { iniciada_em: texto(vr.iniciada_em), concluida_em: texto(vr.concluida_em) }
  }
  let mov: PortaoLido['mov'] = null
  if (base === 'lancamentos-movimentacao') {
    const diasSem = inteiro(o.dias_sem_leitura)
    const antes = inteiro(o.dias_lidos_antes_de_t_upload)
    const semDet = inteiro(o.movimentos_sem_detalhe)
    const semConta = inteiro(o.movimentos_sem_conta)
    const filaJan = inteiro(o.fila_contas_liquidadas_na_janela)
    const filaJanFalha = inteiro(o.fila_contas_liquidadas_na_janela_com_falha)
    const multi = inteiro(o.movimentos_multi_conta)
    const amostra = o.dias_sem_leitura_amostra
    if (diasSem === null || antes === null || semDet === null || semConta === null || filaJan === null
      || filaJanFalha === null || multi === null) return null
    if (amostra !== undefined && amostra !== null && (!Array.isArray(amostra) || !amostra.every((d) => typeof d === 'string'))) return null
    mov = {
      dias_sem_leitura: diasSem,
      dias_sem_leitura_amostra: (Array.isArray(amostra) ? amostra : []).map((d) => String(d).slice(0, 10)),
      dias_lidos_antes_de_t_upload: antes,
      movimentos_sem_detalhe: semDet,
      movimentos_sem_conta: semConta,
      fila_contas_liquidadas_na_janela: filaJan,
      fila_contas_liquidadas_na_janela_com_falha: filaJanFalha,
      movimentos_multi_conta: multi,
    }
  }
  return { varredura_abertas: varredura, fila_prioridade_0: f0, fila_prioridade_1: f1, fila_com_falha: fFalha, mov }
}

/** Lê o retorno jsonb de `monde_ct_conferir`. `null` = ilegível (nunca vira "zero divergências"). */
export function lerConferir(data: unknown, base: BaseConferida): ConferirLido | null {
  const o = objeto(data)
  if (!o) return null
  if (o.situacao === 'sem_carga' || o.situacao === 'ja_conferida') return { situacao: o.situacao }
  if (o.situacao !== 'pronta') return null
  const carga = objeto(o.carga)
  const cargaId = carga ? texto(carga.carga_id) : null
  const tUpload = carga ? texto(carga.t_upload) : null
  const corte = texto(o.corte)
  if (!cargaId || !tUpload || !corte || instante(tUpload) === null || instante(corte) === null) return null
  const cont = objeto(o.contagens)
  const titulosUpload = cont ? inteiro(cont.titulos_upload) : null
  const titulosApi = cont ? inteiro(cont.titulos_api) : null
  const iguais = cont ? inteiro(cont.iguais) : null
  const divergentesN = cont ? inteiro(cont.divergentes) : null
  if (titulosUpload === null || titulosApi === null || iguais === null || divergentesN === null) return null
  if (!Array.isArray(o.divergentes) || typeof o.truncado !== 'boolean') return null
  const divergentes: DivergenteLido[] = []
  for (const el of o.divergentes) {
    const d = lerDivergente(el)
    if (!d) return null
    divergentes.push(d)
  }
  const portao = lerPortao(o.portao, base)
  if (!portao) return null
  const j = objeto(o.janela)
  const dia = (v: unknown) => (typeof v === 'string' && /^\d{4}-\d{2}-\d{2}/.test(v) ? v.slice(0, 10) : null)
  return {
    situacao: 'pronta', cargaId, tUpload, corte,
    janela: { inicio: dia(j?.inicio), fim: dia(j?.fim) },
    portao,
    contagens: { titulosUpload, titulosApi, iguais, divergentes: divergentesN },
    divergentes, truncado: o.truncado,
  }
}

/** Lê o retorno de `monde_ct_conferencia_gravar`. `null` = ilegível. */
export interface GravacaoLida { completa: boolean; reais: number; naoClassificadas: number }
export function lerGravacao(data: unknown): GravacaoLida | null {
  const o = objeto(data)
  if (!o || typeof o.completa !== 'boolean') return null
  const reais = inteiro(o.reais)
  const nao = inteiro(o.nao_classificadas)
  if (reais === null || nao === null) return null
  return { completa: o.completa, reais, naoClassificadas: nao }
}

// ── Portão (puro) ─────────────────────────────────────────────────────────────────────────────────────────────

export interface AvaliacaoPortao {
  verde: boolean
  /** Condições que seguraram o portão, em texto de negócio (sem nome de ninguém). */
  motivos: string[]
  /** `true` ⇒ falta uma varredura de abertas concluída e iniciada depois de T_upload (pedir ao carregador). */
  precisaVarredura: boolean
  /** Dias a reler na Movimentação (`de`/`ate` = 1º/último dia da amostra de dias sem leitura). */
  pedidoMovimentos: { de: string; ate: string } | null
  /** Só informados — NÃO seguram o portão. */
  informados: Record<string, number>
}

export function avaliarPortao(base: BaseConferida, r: ConferirPronta, historicoConcluidoEm: string | null): AvaliacaoPortao {
  const p = r.portao
  const motivos: string[] = []
  const informados: Record<string, number> = {}
  let precisaVarredura = false
  let pedidoMovimentos: AvaliacaoPortao['pedidoMovimentos'] = null
  const tUpload = instante(r.tUpload) as number

  // Fila viva: itens com 5+ falhas não seguram o portão (viram contagem informada).
  const filaViva = p.fila_prioridade_0 + p.fila_prioridade_1 - p.fila_com_falha
  if (p.fila_com_falha > 0) informados.fila_com_falha = p.fila_com_falha
  if (filaViva > 0) motivos.push(`fila de contas do espelho ainda com ${filaViva} item(ns) pendente(s)`)

  if (base === 'lancamentos-aberto' || base === 'contas-receber') {
    const v = p.varredura_abertas
    const iniciada = v ? instante(v.iniciada_em) : null
    if (!v) { precisaVarredura = true; motivos.push('nenhuma varredura de contas abertas registrada') }
    else if (!v.concluida_em) { precisaVarredura = true; motivos.push('varredura de contas abertas ainda não concluída') }
    else if (iniciada === null || iniciada < tUpload) {
      precisaVarredura = true
      motivos.push('última varredura de contas abertas começou antes da exportação do upload')
    }
  }

  if (base === 'contas-receber' && !historicoConcluidoEm) {
    motivos.push('histórico de listas do espelho ainda não concluído')
  }

  if (base === 'lancamentos-movimentacao' && p.mov) {
    const m = p.mov
    if (m.dias_sem_leitura > 0) {
      motivos.push(`${m.dias_sem_leitura} dia(s) da janela sem leitura completa`)
      // Estreito: do 1º ao ÚLTIMO dia da amostra (não relê dias já lidos). Janela só se a amostra vier vazia.
      const dias = [...m.dias_sem_leitura_amostra].sort()
      const de = dias[0] ?? r.janela.inicio
      const ate = dias.length > 0 ? dias[dias.length - 1] : r.janela.fim
      if (de && ate) pedidoMovimentos = { de, ate }
    }
    if (m.movimentos_sem_detalhe > 0) motivos.push(`${m.movimentos_sem_detalhe} movimento(s) sem detalhe lido`)
    const filaJan = m.fila_contas_liquidadas_na_janela - m.fila_contas_liquidadas_na_janela_com_falha
    if (filaJan > 0) motivos.push(`${filaJan} conta(s) liquidada(s) na janela ainda na fila`)
    if (m.movimentos_sem_conta > 0) informados.movimentos_sem_conta = m.movimentos_sem_conta
    if (m.movimentos_multi_conta > 0) informados.movimentos_multi_conta = m.movimentos_multi_conta
    if (m.dias_lidos_antes_de_t_upload > 0) informados.dias_lidos_antes_de_t_upload = m.dias_lidos_antes_de_t_upload
    if (m.fila_contas_liquidadas_na_janela_com_falha > 0) {
      informados.fila_contas_liquidadas_na_janela_com_falha = m.fila_contas_liquidadas_na_janela_com_falha
    }
  }
  return { verde: motivos.length === 0, motivos, precisaVarredura, pedidoMovimentos, informados }
}

// ── Alarme de estado (puro) ───────────────────────────────────────────────────────────────────────────────────

function dataBR(iso: string | null): string {
  if (!iso) return '—'
  const [a, m, d] = iso.split('-')
  return `${d}/${m}/${a}`
}
function valorPt(v: number | null): string {
  return v === null ? '—' : v.toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
}

/** Linha da amostra do e-mail: `numero · data · upload × API` — número do título, data e valores. NUNCA nome/descrição. */
export function linhaAmostra(d: Pick<DivergenteLido, 'numero' | 'data' | 'valor_upload' | 'valor_api' | 'chave'>): string {
  const numero = (d.numero ?? d.chave).slice(0, 40)
  return `${numero} · ${dataBR(d.data)} · ${valorPt(d.valor_upload)} × ${valorPt(d.valor_api)}`
}

export type DecisaoAlarmeContas =
  | { acao: 'abrir'; alarme: AlarmeContasApiDivergencia }
  | { acao: 'resolver' }
  | { acao: 'nada'; motivo: 'parcial' | 'resultado_ilegivel' | 'nao_classificadas' }

/**
 * Decisão PURA. `g` = retorno LIDO de `monde_ct_conferencia_gravar` (`null` = ilegível: não abre nem resolve).
 * `reais` vem da RPC (ela promove "não classificada" a real na 3ª execução). Parcial (portão vermelho) tem 0
 * divergentes e `completa = false`: cai em "nada".
 */
export function decidirAlarmeContas(
  base: BaseConferida, g: GravacaoLida | null,
  info: { emTransito: number; titulosUpload: number; titulosApi: number; amostra: string[]; semProva: number },
): DecisaoAlarmeContas {
  if (g === null) return { acao: 'nada', motivo: 'resultado_ilegivel' }
  if (g.reais > 0) {
    return {
      acao: 'abrir',
      alarme: {
        tipo: TIPO_ALARME_CONTAS, base, reais: g.reais, emTransito: info.emTransito, semProva: info.semProva,
        titulosUpload: info.titulosUpload, titulosApi: info.titulosApi,
        amostra: info.amostra.slice(0, AMOSTRA_NO_EMAIL),
      },
    }
  }
  if (g.completa) return { acao: 'resolver' }
  return { acao: 'nada', motivo: g.naoClassificadas > 0 ? 'nao_classificadas' : 'parcial' }
}

// ── Execução ──────────────────────────────────────────────────────────────────────────────────────────────────

export interface ContagensBase {
  titulosUpload: number
  titulosApi: number
  iguais: number
  divergentes: number
  atrasadas: number
  emTransito: number
  reais: number
  naoClassificadas: number
}

export interface SaidaBase {
  base: BaseConferida
  situacao: 'nada' | 'parcial' | 'completa' | 'pulado' | 'erro'
  /** Texto curto, sem nome de pessoa. */
  motivo: string | null
  contagens: ContagensBase | null
  /** Pedidos gravados ao carregador nesta execução (`ct_pedido_abertas`, `ct_pedido_movimentos`). */
  pedidos: string[]
  /** Só informados do portão (contagens), não seguram nada. */
  informados: Record<string, number>
  /** `true` se ESTA execução abriu o incidente e o e-mail saiu. */
  notificado: boolean
}

export interface OpcoesConferenciaContas {
  db: MondeDb
  /** Toma o lock e entrega a API injetada; `null` = lock não obtido. Só é chamado se houver base verde com divergentes. */
  comApi: <T>(fn: (api: ApiConferencia) => Promise<T>) => Promise<T | null>
  /** Linha de log operacional (sem nome de pessoa). */
  onLog: (msg: string) => void
  alarme?: DependenciasAlarme
  tetos?: Partial<Tetos>
  folgaMin?: number
  /** Recuo-base (ms) entre as tentativas de gravar a decisão de alarme pendente: 1×base, 2×base. Padrão 1000; 0 = sem espera (testes). */
  recuoPendenteMs?: number
}

const RECUO_PENDENTE_PADRAO_MS = 1000
const TENTATIVAS_PENDENTE = 3

/**
 * Mesma regra da carga (`erroRpcDe`): a mensagem do erro é só nome da RPC + SQLSTATE + o identificador MAIÚSCULO das
 * validações nossas (`NOME: …` → `NOME`). O resto da mensagem do banco NUNCA entra: erros de cast do Postgres
 * (22P02/22007) ecoam o valor recebido, e `details`/`hint` podem ecoar valores de linha.
 */
export async function chamar(db: MondeDb, fn: string, args: Record<string, unknown>): Promise<unknown> {
  const { data, error } = await db.rpc(fn, args)
  if (error) throw erroRpcDe(fn, error)
  return data
}

export async function lerControle(db: MondeDb, chave: string): Promise<string | null> {
  const v = await chamar(db, 'monde_ingest_control_get', { p_chave: chave })
  return v === null || v === undefined || v === '' ? null : String(v)
}

function saida(base: BaseConferida, situacao: SaidaBase['situacao'], motivo: string | null, extra: Partial<SaidaBase> = {}): SaidaBase {
  return { base, situacao, motivo, contagens: null, pedidos: [], informados: {}, notificado: false, ...extra }
}

function dif(d: Pick<DivergenteLido, 'valor_upload' | 'valor_api'>): number {
  return Math.abs((d.valor_upload ?? 0) - (d.valor_api ?? 0))
}

/** Itens de `divergentes` aceitos por `monde_ct_conferencia_gravar` (chaves fora da lista são recusadas). */
function itemGravar(d: DivergenteLido, classe: ClasseDivergencia) {
  return { chave: d.chave, numero: d.numero, data: d.data, classe, valor_upload: d.valor_upload, valor_api: d.valor_api }
}

/** Saldo dos tetos por execução + o que já foi consultado nela (cache por conta e por número). */
export interface Orcamento {
  releitura: number; numero: number; logs: number
  logsCache: Map<string, string[] | null>; busca: Set<string>; relidas: Set<string>
}

/**
 * `/logs` de UMA conta, uma vez por execução (a mesma conta serve a várias chaves/bases). `'sem_orcamento'` = o teto
 * acabou antes de consultar; `null` = sem acesso/erro (sem prova); senão os instantes (ISO) que alteram a conta.
 * Guarda os INSTANTES no cache, não o veredito: o corte muda por base/carga.
 */
export async function instantesDaConta(
  orc: Pick<Orcamento, 'logs' | 'logsCache'>, api: Pick<ApiConferencia, 'instantesDeLogs'>, conta: string,
): Promise<string[] | null | 'sem_orcamento'> {
  if (orc.logsCache.has(conta)) return orc.logsCache.get(conta) ?? null
  if (orc.logs <= 0) return 'sem_orcamento'
  orc.logs--
  let inst: string[] | null
  try { inst = await api.instantesDeLogs(conta) } catch { inst = null }
  orc.logsCache.set(conta, inst)
  return inst
}

/** Maior instante (ms) da lista; `-Infinity` se vazia ou sem instante legível. */
export function maiorInstante(instantes: readonly string[]): number {
  let maior = -Infinity
  for (const s of instantes) { const t = instante(s); if (t !== null && t > maior) maior = t }
  return maior
}

/** Passo 2 (precisa da API): releitura → reconferência → classificação → gravação. Isolado por base. */
async function classificarEGravar(
  op: OpcoesConferenciaContas, base: BaseConferida, c1: ConferirPronta, api: ApiConferencia,
  orc: Orcamento, informados: Record<string, number>,
): Promise<{ s: SaidaBase; g: GravacaoLida | null; amostra: string[]; emTransito: number; semProva: number; c2: ConferirPronta } | SaidaBase> {
  const folga = op.folgaMin ?? FOLGA_PADRAO_MIN
  const ordenados = [...c1.divergentes].sort((a, b) => dif(b) - dif(a))

  // a. Releitura (maior diferença primeiro) e busca por número dos que não existem no espelho. Quem já tem alteração
  //    conhecida depois do corte é `em_transito` de qualquer jeito: não gasta o orçamento de API (que é por execução).
  const corte1 = instante(c1.corte) as number
  const provado = (d: DivergenteLido) => !!d.alteracao && (instante(d.alteracao.inicio) as number) >= corte1
  const ids: string[] = []
  for (const d of ordenados) {
    if (provado(d)) continue
    for (const id of d.contas) {
      if (orc.relidas.has(id)) continue
      if (orc.releitura <= 0) break
      orc.releitura--
      orc.relidas.add(id)
      ids.push(id)
    }
  }
  if (ids.length > 0) {
    const r = await api.relerDetalhes(ids)
    if (r.falhas > 0) op.onLog(`[contas/conferencia] ${base}: ${r.falhas} detalhe(s) não lido(s) na releitura`)
  }
  // Na Movimentação a chave é `numero|data`: o mesmo número aparece em várias chaves, e a busca (1 página de lista)
  // roda UMA vez por número por execução, valendo para todas as chaves dele.
  for (const d of ordenados) {
    if (d.contas.length > 0) continue
    if (d.numero === null) continue
    if (orc.busca.has(d.numero)) continue
    if (orc.numero <= 0) continue
    orc.numero--
    try { await api.buscarPorNumero(d.numero); orc.busca.add(d.numero) }
    catch { op.onLog(`[contas/conferencia] ${base}: busca por número falhou para ${d.chave}`) }
  }
  const buscadoOk = (d: DivergenteLido) => d.numero === null || orc.busca.has(d.numero)

  // b. Reconferência: a carga não pode ter mudado no meio.
  const c2lido = lerConferir(await chamar(op.db, 'monde_ct_conferir', { p_base: base, p_folga_min: folga }), base)
  if (c2lido === null) return saida(base, 'erro', 'retorno ilegível de monde_ct_conferir (reconferência)', { informados })
  if (c2lido.situacao !== 'pronta' || c2lido.cargaId !== c1.cargaId) {
    return saida(base, 'nada', 'a carga mudou durante a conferência — nada gravado', { informados })
  }
  const c2 = c2lido
  const novas = new Set(c2.divergentes.map((d) => d.chave))
  // Só vale "sumiu ⇒ atrasada" com a lista nova completa (truncada, a chave pode estar além do teto).
  const atrasadas = c2.truncado ? [] : c1.divergentes.filter((d) => !novas.has(d.chave))

  // c. Classificação.
  const corte = instante(c2.corte) as number
  const tUpload = instante(c2.tUpload) as number
  const classes = new Map<string, ClasseDivergencia>()
  const registros: { conta_id: string; inicio: string; fim: string; fonte: 'logs' }[] = []
  for (const d of c2.divergentes) {
    if (d.alteracao && (instante(d.alteracao.inicio) as number) >= corte) { classes.set(d.chave, 'em_transito'); continue }
    if (d.contas.length === 0) {
      // O número não existe no espelho nem depois da busca ⇒ o título do upload não existe na API. Sem busca
      // (teto/falha) — ou sem número para buscar — não dá para dizer.
      classes.set(d.chave, d.numero !== null && buscadoOk(d) ? 'real' : 'nao_classificada')
      continue
    }
    // Espelho lido ANTES do upload não prova nada (releitura falhou/não coube no teto): ausência de prova ≠ real.
    let incerto = !(d.detalhe_lido_em && (instante(d.detalhe_lido_em) ?? -Infinity) >= tUpload)
    let prova: { conta: string; maior: number } | null = null
    for (const conta of d.contas) {
      // /logs por conta uma vez por execução (a mesma conta serve a várias chaves da Movimentação).
      const inst = await instantesDaConta(orc, api, conta)
      if (inst === 'sem_orcamento') { incerto = true; break }
      if (inst === null) { incerto = true; continue }
      const maior = maiorInstante(inst)
      if (maior >= corte) { prova = { conta, maior }; break }
    }
    if (prova) {
      registros.push({ conta_id: prova.conta, inicio: new Date(prova.maior).toISOString(), fim: new Date(prova.maior).toISOString(), fonte: 'logs' })
      classes.set(d.chave, 'em_transito')
    } else classes.set(d.chave, incerto ? 'nao_classificada' : 'real')
  }
  if (registros.length > 0) {
    try { await chamar(op.db, 'monde_ct_alteracoes_registrar', { p_itens: registros }) }
    catch (e) { op.onLog(`[contas/conferencia] ${base}: registro das alterações por /logs falhou: ${e instanceof Error ? e.message : String(e)}`) }
  }

  // d. Gravação.
  const itens = [
    ...atrasadas.map((d) => itemGravar(d, 'atrasada')),
    ...c2.divergentes.map((d) => itemGravar(d, classes.get(d.chave) as ClasseDivergencia)),
  ]
  const excedente = c2.truncado ? Math.max(0, c2.contagens.divergentes - c2.divergentes.length) : 0
  const resultado: Record<string, unknown> = {
    portao_verde: true, t_upload: c2.tUpload,
    titulos_upload: c2.contagens.titulosUpload, titulos_api: c2.contagens.titulosApi, iguais: c2.contagens.iguais,
    excedente, divergentes: itens,
  }
  if (c2.janela.inicio && c2.janela.fim) resultado.janela = { inicio: c2.janela.inicio, fim: c2.janela.fim }
  const g = lerGravacao(await chamar(op.db, 'monde_ct_conferencia_gravar', { p_base: base, p_carga_id: c2.cargaId, p_resultado: resultado }))

  const conta = (k: ClasseDivergencia) => c2.divergentes.filter((d) => classes.get(d.chave) === k)
  const reaisLocais = conta('real')
  const emTransito = conta('em_transito').length
  const naoClass = conta('nao_classificada')
  // Amostra: reais primeiro; se a RPC promoveu "não classificadas" a real (3ª execução), elas completam a amostra.
  const amostraBase = g !== null && g.reais > reaisLocais.length ? [...reaisLocais, ...naoClass] : reaisLocais
  const amostra = amostraBase.slice(0, AMOSTRA_NO_EMAIL).map(linhaAmostra)
  const contagens: ContagensBase = {
    titulosUpload: c2.contagens.titulosUpload, titulosApi: c2.contagens.titulosApi, iguais: c2.contagens.iguais,
    divergentes: c2.contagens.divergentes, atrasadas: atrasadas.length, emTransito,
    reais: g?.reais ?? reaisLocais.length, naoClassificadas: g?.naoClassificadas ?? naoClass.length + excedente,
  }
  const s: SaidaBase = g === null
    ? saida(base, 'erro', 'retorno ilegível de monde_ct_conferencia_gravar', { contagens, informados })
    : saida(base, g.completa ? 'completa' : 'parcial', g.completa ? null : 'divergências ainda não classificadas', { contagens, informados })
  // Reais que a RPC contou além dos que ESTA execução classificou como reais (promoção na 3ª execução sem prova).
  const semProva = g === null ? 0 : Math.max(0, g.reais - reaisLocais.length)
  return { s, g, amostra, emTransito, semProva, c2 }
}

/** Decisão que SE APLICA (abrir/resolver) — é o que fica guardado em `ct_alarme_pendente:<base>` se falhar. */
type DecisaoAplicavel = Extract<DecisaoAlarmeContas, { acao: 'abrir' | 'resolver' }>

export const PREFIXO_ALARME_PENDENTE = 'ct_alarme_pendente:'
export const chaveAlarmePendente = (base: BaseConferida) => `${PREFIXO_ALARME_PENDENTE}${base}`

export interface ResultadoAplicacao {
  notificado: boolean
  /** Razão da falha de ABRIR/RESOLVER (a decisão não foi aplicada); `null` = aplicada (ou nada a aplicar). */
  falha: string | null
}

/**
 * Aplica a decisão de alarme (abre/resolve). Nunca lança: as camadas de alarme não lançam. Abrir que devolve `null`
 * ou resolver que falha ⇒ `falha` (o chamador guarda a decisão como pendente). Envio de e-mail que falha NÃO é falha
 * aqui: o incidente existe e o vigia reenvia.
 */
async function aplicarAlarme(
  op: OpcoesConferenciaContas, base: BaseConferida, d: DecisaoAlarmeContas, alarmes: DependenciasAlarme,
): Promise<ResultadoAplicacao> {
  if (d.acao === 'resolver') {
    const ok = await alarmes.resolverIncidente(TIPO_ALARME_CONTAS, base)
    return ok === false ? { notificado: false, falha: 'resolver o incidente falhou' } : { notificado: false, falha: null }
  }
  if (d.acao === 'nada') {
    if (d.motivo === 'resultado_ilegivel') op.onLog(`[contas/conferencia] ${base}: monde_ct_conferencia_gravar devolveu formato inesperado — alarme não alterado.`)
    return { notificado: false, falha: null }
  }
  const aberto = await alarmes.abrirIncidente(TIPO_ALARME_CONTAS, base, d.alarme)
  if (!aberto) return { notificado: false, falha: 'abrir o incidente falhou' }
  if (!aberto.novo) return { notificado: false, falha: null }
  const envio = await alarmes.enviarAlarmeIngestao(d.alarme)
  if (!envio.ok) {
    op.onLog(`[contas/conferencia] envio do alarme "${TIPO_ALARME_CONTAS}" (${base}) falhou — incidente ${aberto.id} fica pendente de notificação (o vigia reenvia): ${envio.erro}`)
    return { notificado: false, falha: null }
  }
  await alarmes.marcarNotificado(aberto.id)
  return { notificado: true, falha: null }
}

/** Lê a decisão guardada. `null` = ilegível (a chave fica, a base sai `erro`: nunca se descarta em silêncio). */
export function lerDecisaoPendente(valor: string, base: BaseConferida): DecisaoAplicavel | null {
  let o: Record<string, unknown> | null
  try { o = objeto(JSON.parse(valor)) } catch { return null }
  if (!o) return null
  if (o.acao === 'resolver') return { acao: 'resolver' }
  if (o.acao !== 'abrir') return null
  const alarme = comoAlarmeIngestao(TIPO_ALARME_CONTAS, o.alarme)
  if (!alarme || alarme.tipo !== TIPO_ALARME_CONTAS || alarme.base !== base) return null
  return { acao: 'abrir', alarme }
}

interface Pendente { base: BaseConferida; c1: ConferirPronta; informados: Record<string, number> }

/**
 * Confere as três bases (Em aberto, Movimentação, Contas a receber), nessa ordem, isolando o erro de uma das outras.
 * Fase A (só banco): conferir, portão, pedidos, parcial, e as bases verdes SEM divergentes. Fase B: as verdes COM
 * divergentes, todas sob UMA chamada de `comApi` (um lock; o teto de /logs e de busca por número é por execução).
 */
export async function executarConferenciaContas(op: OpcoesConferenciaContas): Promise<SaidaBase[]> {
  const alarmes: DependenciasAlarme = op.alarme ?? { abrirIncidente, resolverIncidente, marcarNotificado, enviarAlarmeIngestao }
  const tetos: Tetos = { ...TETOS_PADRAO, ...op.tetos }
  const folga = op.folgaMin ?? FOLGA_PADRAO_MIN
  const resultados = new Map<BaseConferida, SaidaBase>()
  const pendentes: Pendente[] = []

  const falhou = (base: BaseConferida, e: unknown) => {
    const msg = e instanceof Error ? e.message : String(e)
    op.onLog(`[contas/conferencia] ${base}: erro — ${msg}`)
    resultados.set(base, saida(base, 'erro', msg.slice(0, 300)))
  }
  // Pendência de alarme que ficou (reaplicação falhou/ilegível) — vira `erro` da base no fim da execução.
  const pendenteRetido = new Map<BaseConferida, { msg: string; ilegivel: boolean }>()
  const notificadoNaReaplicacao = new Set<BaseConferida>()

  const gravarControlePendente = async (base: BaseConferida, valor: string): Promise<boolean> => {
    try {
      await chamar(op.db, 'monde_ct_controle_gravar', { p_itens: [{ chave: chaveAlarmePendente(base), valor }] })
      return true
    } catch (e) {
      op.onLog(`[contas/conferencia] ${base}: não foi possível ${valor === '' ? 'limpar' : 'gravar'} ${chaveAlarmePendente(base)}: ${e instanceof Error ? e.message : String(e)}`)
      return false
    }
  }

  // Fase A, antes do `conferir`: reaplica a decisão de alarme que falhou numa execução anterior.
  const reaplicarPendente = async (base: BaseConferida) => {
    const valor = await lerControle(op.db, chaveAlarmePendente(base))
    if (valor === null) return
    const d = lerDecisaoPendente(valor, base)
    if (d === null) {
      op.onLog(`[contas/conferencia] ${base}: ${chaveAlarmePendente(base)} ilegível — mantido para análise.`)
      pendenteRetido.set(base, { msg: 'alarme pendente ilegível — mantido para análise', ilegivel: true })
      return
    }
    const r = await aplicarAlarme(op, base, d, alarmes)
    if (r.falha !== null) {
      op.onLog(`[contas/conferencia] ${base}: reaplicação do alarme pendente falhou (${r.falha}) — mantido.`)
      pendenteRetido.set(base, { msg: `alarme pendente não reaplicado (${r.falha}) — mantido para a próxima execução`, ilegivel: false })
      return
    }
    if (r.notificado) notificadoNaReaplicacao.add(base)
    if (!(await gravarControlePendente(base, ''))) {
      pendenteRetido.set(base, { msg: 'alarme pendente reaplicado, mas a chave não pôde ser limpa', ilegivel: false })
    }
  }

  const finalizar = async (s: SaidaBase, g: GravacaoLida | null, info: { emTransito: number; titulosUpload: number; titulosApi: number; amostra: string[]; semProva: number }) => {
    const decisao = decidirAlarmeContas(s.base, g, info)
    const r = await aplicarAlarme(op, s.base, decisao, alarmes)
    s.notificado = r.notificado
    if (decisao.acao !== 'nada') {
      const antigo = pendenteRetido.get(s.base)
      if (r.falha !== null) {
        // A decisão NÃO se perde: fica gravada para a próxima execução (a base já sai `completa`/`ja_conferida`).
        // Falha de banco costuma ser correlacionada com a da ação de alarme: só a gravação é repetida (3 tentativas, recuo curto).
        const recuo = op.recuoPendenteMs ?? RECUO_PENDENTE_PADRAO_MS
        let gravado = false
        for (let t = 1; t <= TENTATIVAS_PENDENTE && !gravado; t++) {
          if (t > 1 && recuo > 0) await new Promise<void>((ok) => setTimeout(ok, recuo * (t - 1)))
          gravado = await gravarControlePendente(s.base, JSON.stringify(decisao))
        }
        op.onLog(`[contas/conferencia] ${s.base}: alarme não aplicado (${r.falha}) — decisão ${gravado ? 'gravada como pendente' : 'NÃO pôde ser gravada'}.`)
        s.situacao = 'erro'
        s.motivo = gravado
          ? 'conferência gravada, mas o alarme não foi aplicado — pendente para a próxima execução'
          : 'conferência gravada, mas o alarme não foi aplicado e a decisão pendente NÃO pôde ser gravada'
        if (antigo && !antigo.ilegivel) pendenteRetido.delete(s.base)
      } else if (antigo && !antigo.ilegivel && await gravarControlePendente(s.base, '')) {
        // Decisão nova aplicada: supera o pendente antigo que não coube reaplicar.
        pendenteRetido.delete(s.base)
      }
    }
    resultados.set(s.base, s)
  }

  // ── Fase A ──
  for (const base of BASES_CONFERIDAS) {
    try {
      await reaplicarPendente(base)
      const c1 = lerConferir(await chamar(op.db, 'monde_ct_conferir', { p_base: base, p_folga_min: folga }), base)
      if (c1 === null) {
        op.onLog(`[contas/conferencia] ${base}: monde_ct_conferir devolveu formato inesperado — nada alterado.`)
        resultados.set(base, saida(base, 'erro', 'retorno ilegível de monde_ct_conferir'))
        continue
      }
      if (c1.situacao !== 'pronta') {
        resultados.set(base, saida(base, 'nada', c1.situacao === 'sem_carga' ? 'sem carga aplicada' : 'carga já conferida'))
        continue
      }
      const historico = base === 'contas-receber' ? await lerControle(op.db, CHAVE_HISTORICO_CONCLUIDO) : null
      const portao = avaliarPortao(base, c1, historico)

      if (!portao.verde) {
        const pedidos: string[] = []
        const itens: { chave: string; valor: string }[] = []
        if (portao.precisaVarredura) {
          const t = new Date(instante(c1.tUpload) as number).toISOString()
          const atual = instante(await lerControle(op.db, CHAVE_PEDIDO_ABERTAS))
          if (atual === null || atual < (instante(c1.tUpload) as number)) { itens.push({ chave: CHAVE_PEDIDO_ABERTAS, valor: t }); pedidos.push(CHAVE_PEDIDO_ABERTAS) }
        }
        if (portao.pedidoMovimentos) {
          const novo = JSON.stringify({ de: portao.pedidoMovimentos.de, ate: portao.pedidoMovimentos.ate })
          const atual = await lerControle(op.db, CHAVE_PEDIDO_MOVIMENTOS)
          let igual = false
          if (atual) {
            try { const o = objeto(JSON.parse(atual)); igual = !!o && o.de === portao.pedidoMovimentos.de && o.ate === portao.pedidoMovimentos.ate }
            catch { igual = false }
          }
          if (!igual) { itens.push({ chave: CHAVE_PEDIDO_MOVIMENTOS, valor: novo }); pedidos.push(CHAVE_PEDIDO_MOVIMENTOS) }
        }
        const parcial: Record<string, unknown> = {
          portao_verde: false, motivo: portao.motivos.join('; ').slice(0, 300), t_upload: c1.tUpload,
          titulos_upload: c1.contagens.titulosUpload, titulos_api: c1.contagens.titulosApi, iguais: c1.contagens.iguais,
          divergentes: [],
        }
        if (c1.janela.inicio && c1.janela.fim) parcial.janela = { inicio: c1.janela.inicio, fim: c1.janela.fim }
        // O pedido ANTES do registro: é ele que destrava o portão (o carregador o atende no próximo tick).
        if (itens.length > 0) await chamar(op.db, 'monde_ct_controle_gravar', { p_itens: itens })
        await chamar(op.db, 'monde_ct_conferencia_gravar', { p_base: base, p_carga_id: c1.cargaId, p_resultado: parcial })
        // Portão vermelho: NENHUMA ação de alarme (nem abrir, nem resolver).
        resultados.set(base, saida(base, 'parcial', portao.motivos.join('; ').slice(0, 300), {
          contagens: { titulosUpload: c1.contagens.titulosUpload, titulosApi: c1.contagens.titulosApi, iguais: c1.contagens.iguais, divergentes: c1.contagens.divergentes, atrasadas: 0, emTransito: 0, reais: 0, naoClassificadas: 0 },
          pedidos, informados: portao.informados,
        }))
        continue
      }

      if (c1.divergentes.length === 0 && !c1.truncado) {
        // Verde e sem divergentes: não precisa de API nem de lock.
        const resultado: Record<string, unknown> = {
          portao_verde: true, t_upload: c1.tUpload,
          titulos_upload: c1.contagens.titulosUpload, titulos_api: c1.contagens.titulosApi, iguais: c1.contagens.iguais,
          excedente: 0, divergentes: [],
        }
        if (c1.janela.inicio && c1.janela.fim) resultado.janela = { inicio: c1.janela.inicio, fim: c1.janela.fim }
        const g = lerGravacao(await chamar(op.db, 'monde_ct_conferencia_gravar', { p_base: base, p_carga_id: c1.cargaId, p_resultado: resultado }))
        const contagens: ContagensBase = {
          titulosUpload: c1.contagens.titulosUpload, titulosApi: c1.contagens.titulosApi, iguais: c1.contagens.iguais,
          divergentes: 0, atrasadas: 0, emTransito: 0, reais: g?.reais ?? 0, naoClassificadas: g?.naoClassificadas ?? 0,
        }
        const s = g === null
          ? saida(base, 'erro', 'retorno ilegível de monde_ct_conferencia_gravar', { contagens, informados: portao.informados })
          : saida(base, g.completa ? 'completa' : 'parcial', null, { contagens, informados: portao.informados })
        await finalizar(s, g, { emTransito: 0, titulosUpload: c1.contagens.titulosUpload, titulosApi: c1.contagens.titulosApi, amostra: [], semProva: g?.reais ?? 0 })
        continue
      }
      pendentes.push({ base, c1, informados: portao.informados })
    } catch (e) {
      falhou(base, e)
    }
  }

  // ── Fase B ──
  if (pendentes.length > 0) {
    try {
      const orc: Orcamento = {
        releitura: tetos.releitura, numero: tetos.numero, logs: tetos.logs,
        logsCache: new Map(), busca: new Set(), relidas: new Set(),
      }
      const feito = await op.comApi(async (api) => {
        for (const p of pendentes) {
          try {
            const r = await classificarEGravar(op, p.base, p.c1, api, orc, p.informados)
            if ('s' in r) await finalizar(r.s, r.g, { emTransito: r.emTransito, titulosUpload: r.c2.contagens.titulosUpload, titulosApi: r.c2.contagens.titulosApi, amostra: r.amostra, semProva: r.semProva })
            else resultados.set(p.base, r)
          } catch (e) {
            falhou(p.base, e)
          }
        }
        return true
      })
      if (feito === null) {
        for (const p of pendentes) resultados.set(p.base, saida(p.base, 'pulado', 'lock da API do Monde não obtido', { informados: p.informados }))
      }
    } catch (e) {
      for (const p of pendentes) if (!resultados.has(p.base)) falhou(p.base, e)
    }
  }

  return BASES_CONFERIDAS.map((b) => {
    const s = resultados.get(b) ?? saida(b, 'erro', 'base não processada')
    if (notificadoNaReaplicacao.has(b)) s.notificado = true
    const p = pendenteRetido.get(b)
    if (!p) return s
    // Pendente retido (falhou/ilegível): a base sai `erro`, nunca "ok" por cima de um alarme não aplicado.
    const motivo = s.situacao === 'erro' && s.motivo ? `${p.msg}; ${s.motivo}` : p.msg
    return { ...s, situacao: 'erro' as const, motivo: motivo.slice(0, 300) }
  })
}

/**
 * Status da execução para o vigia (`ingestao.execucao`): `pulado` SÓ quando o lock não veio (nem sequer houve
 * tentativa de conferir a base verde); "nada a fazer" e parcial são `ok`; qualquer base com erro ⇒ `erro`.
 */
export function statusDaExecucao(saidas: readonly SaidaBase[]): 'ok' | 'pulado' | 'erro' {
  if (saidas.some((s) => s.situacao === 'erro')) return 'erro'
  if (saidas.some((s) => s.situacao === 'pulado')) return 'pulado'
  return 'ok'
}
