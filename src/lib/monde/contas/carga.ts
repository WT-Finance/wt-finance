import { OrcamentoEsgotado, ErroTransitorio, ErroMonde, ErroFormato, INTERVALO_MS, type ClienteMonde, type FiltroContas, type PaginaLista } from '../client'
import type { MondeDb } from '../ingest'
import { brasilia, type InstanteBrasilia } from '../vendas-produto/carga'
import { menosDias } from '../auditoria'
import { rangeDoMes } from '../reconciliacao'
import {
  ErroContas, transformarCategoria, transformarListaContas, transformarDetalheConta, transformarMovimentacaoDetalhe,
  transformarMovimentosDoDia, type ContaDetalhePayload, type ContaListaPayload,
  nomesDoDetalheConta, nomesDoDetalheMovimento, novosNomes, itemNomeContaBancaria, itemNomeCentroCusto,
  TIPOS_NOME, type NomesAcumulados, type TipoNome, type ItemNomeConta,
} from './transform'

// Um TICK do espelho de contas do Monde (v6.6.2, ADR-0187): `monde.conta` (+ filhos), `monde.movimentacao`,
// `monde.categoria` alimentados pela API oficial v3 e conferidos contra as bases de upload (conferência = M6).
// Biblioteca PURA em relação à rota: recebe `db` (RPC frouxa), o cliente (que carrega o ORÇAMENTO de tempo e o
// ritmo de 1 chamada / 1,3 s) e o relógio. Nunca decide nada sobre o lock — a rota o segura.
//
// ── Custo ─────────────────────────────────────────────────────────────────────────────────────
// Cada PÁGINA de LISTA (`/bills`, `/account_movements`) vira 1 linha no Histórico de exportações do Monde (o recurso
// escasso). Detalhe, `/categories` e `/logs` não geram — só custam tempo. O passo de REFERÊNCIAS só faz GET de
// DETALHE de movimento (não gera linha no Histórico do Monde). Por isso os passos b–e (que listam) têm TETO por tick
// e a FILA DE DETALHES (grátis) fica com o resto do orçamento: aviso de webhook (prioridade 0) não espera mais que
// um tick. O passo de referências nunca consome a reserva da fila (`RESERVA_PARA_FILA_MS`).
//
// ── Ordem do tick (cada passo é idempotente e se cura no tick seguinte se a função morrer no meio) ──
//   a. categorias (≤ 1×/dia)            e. histórico desde 2024-01 (uma vez, em fatias de `historicoPaginas`)
//   b. descoberta (liquidadas/emitidas) e'. referências ausentes (contas citadas → fila prio 1; movimentos citados → GET)
//   c. movimentos de hoje (≤ 1×/h) + pedido de releitura de dias
//   d. varredura das ABERTAS (retomável, ≤ 60 páginas/tick)   f. fila de detalhes (prioridade 0 antes da 1)
//   g. movimentos soltos (só se sobrar orçamento)
//   h. poda (≤ 1×/dia)
//   Sombra das bases financeiras (v6.6.3), DEPOIS de g e ANTES de h — só com o que sobrar de orçamento (nunca tiram da
//   fila nem dos avisos do webhook): i. nomes do dia (1×/dia SP: `/accounts` + `/cost_centers` + operações por SQL),
//   j. pessoas (nome de quem as contas citam; ≤ 40/tick), j'. operação das vendas que as contas citam e o espelho de
//   vendas não tem (GET de detalhe da venda; ≤ 20/tick), k. detalhe dos movimentos ligados a conta (≤ 150/tick).
//   Nome é dado pessoal: vai só a `monde_sb_nomes_upsert`; nunca ao `raw`, erro, log, resumo ou resposta da rota.
//
// ── Contratos que NÃO podem ser quebrados ──────────────────────────────────────────────────────
//   • `p_dias_completos` MARCA COMO EXCLUÍDO todo movimento do dia ausente de `p_itens`: só vai com TODAS as páginas
//     do dia juntas, numa chamada, com a data de cada item conferida contra o dia pedido (`lerDia`).
//   • Erro de CONTEÚDO num passo vai para `erros` e o tick SEGUE (a fila nunca fica sem tick). Param o tick só
//     `OrcamentoEsgotado`, `ErroTransitorio` (5xx/429/rede depois das retentativas) e `ErroMonde` 401/403; outro
//     `ErroMonde` (4xx persistente) vira erro DAQUELE passo (`passo()`) — ou daquele item, na fila e nas referências.
//     Esgotar o orçamento NÃO é erro.
//   • Nenhuma mensagem de erro leva conteúdo de campo (nome, descrição, documento): só passo, posição e código.

// ── Chaves de controle (`monde.ingest_control`, prefixo `ct_` — a RPC de gravação recusa outro) ──
export const CT_CATEGORIAS_DIA = 'ct_categorias_dia'
export const CT_DESCOBERTA_FECHADA = 'ct_descoberta_fechada'
export const CT_MOV_HOJE_EM = 'ct_mov_hoje_em'
/** JSON `{de, ate}` — escrito pela conferência (M6) ou à mão; limpo (`''`) ao terminar. */
export const CT_PEDIDO_MOVIMENTOS = 'ct_pedido_movimentos'
/** Progresso do pedido, amarrado ao `{de, ate}` dele: JSON `{de, ate, prox}`. */
export const CT_PEDIDO_MOVIMENTOS_PROX = 'ct_pedido_movimentos_prox'
/** Instante ISO — pedido de nova varredura das abertas (posterior ao início da última ⇒ devida). */
export const CT_PEDIDO_ABERTAS = 'ct_pedido_abertas'
export const CT_VARREDURA_INICIO = 'ct_varredura_inicio'
export const CT_VARREDURA_ABERTA = 'ct_varredura_aberta'
export const CT_HISTORICO = 'ct_historico'
export const CT_PODA_DIA = 'ct_poda_dia'
/** Instante ISO em que o histórico terminou TODAS as etapas de lista; vazio/ausente antes disso. Gravada uma vez. */
export const CT_HISTORICO_CONCLUIDO_EM = 'ct_historico_concluido_em'
/** Dias da fatia da descoberta no PRÓXIMO tick (1..DESCOBERTA_DIAS_MAX): encolhe ao estourar o teto, cresce no sucesso. */
export const CT_DESCOBERTA_DIAS = 'ct_descoberta_dias'
/** Dia (`AAAA-MM-DD`, São Paulo) em que os nomes de contas bancárias/centros de custo foram listados e gravados (v6.6.3). */
export const CT_NOMES_DIA = 'ct_nomes_dia'
/** Instante ISO da última FALHA de nomes do dia (só hora, nunca conteúdo): segura a nova tentativa por `NOMES_ESPERA_FALHA_MIN`. */
export const CT_NOMES_FALHA_EM = 'ct_nomes_falha_em'
/** Espera depois de uma falha de nomes do dia (cada tentativa custa 3 linhas no Histórico do Monde). */
export const NOMES_ESPERA_FALHA_MIN = 120

// ── Tetos e limites ────────────────────────────────────────────────────────────────────────────
export const TETO_PAGINAS_CATEGORIAS = 20
/** Sem estado: a descoberta olha `ontem` e `hoje`. */
export const JANELA_INICIAL_DIAS = 1
/** Dias por tick na descoberta (atraso grande é recuperado em fatias; dia < hoje já é "fechado" por definição). */
export const DESCOBERTA_DIAS_MAX = 7
export const TETO_PAGINAS_DESCOBERTA = 40
/** Folga do "≤ 1×/h" (o cron roda a cada 15 min: 60 min exatos pularia um tick por jitter). */
export const INTERVALO_MOV_HOJE_MIN = 55
/** Páginas de UM dia de movimentos (um dia é lido por inteiro ou nada). */
export const TETO_PAGINAS_DIA = 30
export const TETO_PAGINAS_PEDIDO = 30
export const TETO_DIAS_PEDIDO = 400
export const TETO_PAGINAS_VARREDURA = 60
export const VARREDURA_INTERVALO_H = 24
export const HISTORICO_PAGINAS_PADRAO = 20
export const HISTORICO_INICIO_MES = '2024-01'
export const HISTORICO_MESES_A_FRENTE = 12
export const FILA_LOTE = 20
export const FILA_BUSCA = 50
/** A partir de N falhas a conta é "travada": só 10 por tick são re-tentadas (e não geram novo erro). */
export const FILA_MAX_FALHAS = 5
export const FILA_TRAVADAS_POR_TICK = 10
export const SOLTOS_MAX = 60
export const SOLTOS_LOTE = 20
/** Referências ausentes (contas + movimentos) pedidas à RPC por tick: cada movimento custa 1 GET de 1,3 s (≤ ~78 s no pior caso). */
export const REFERENCIAS_MAX = 60
/** Folga acima de `RESERVA_PARA_FILA_MS` para o passo de referências ENTRAR (a RPC de escolha + o 1º GET também custam). */
export const REFERENCIAS_MARGEM_MS = 10_000
/** Dias relidos por inteiro por tick por causa de movimento solto que deu 404 (cada página do dia é 1 linha no Histórico). */
export const SOLTOS_DIAS_RELIDOS_MAX = 2
/** Sobra mínima de orçamento para gravar o que já foi baixado. */
export const RESERVA_MS = 3_000
/** Movimentos soltos só rodam com folga de orçamento. */
export const RESERVA_SOLTOS_MS = 20_000
/** Pior caso de UM dia relido por inteiro (TETO_PAGINAS_DIA páginas no ritmo do cliente) + a reserva para gravar. */
export const RESERVA_RELEITURA_DIA_MS = TETO_PAGINAS_DIA * INTERVALO_MS + RESERVA_MS
/** `ErroFormato` CONSECUTIVOS no detalhe que param o consumo da fila no tick (a API mudou a forma de TODOS os corpos). */
export const FILA_FORMATO_CONSECUTIVOS_MAX = 3
/** Pessoas lidas (1 GET de detalhe de conta cada) por tick na sombra. */
export const PESSOAS_MAX = 40
/** Vendas ausentes do espelho de vendas (citadas por contas) lidas (1 GET de detalhe cada) por tick na sombra. */
export const VENDAS_AUSENTES_MAX = 20
/** Movimentos ligados a conta lidos (1 GET de detalhe cada) por tick na sombra. */
export const MOVIMENTOS_SOMBRA_MAX = 150
/** Páginas de `/accounts` e de `/cost_centers` (~90 e ~12 itens, 50 por página): estourar = paginação sem fim. */
export const TETO_PAGINAS_NOMES = 20
/** Os passos da sombra só começam GET novo com mais que isto no orçamento (sobra para gravar e para o próximo tick). */
export const RESERVA_SOMBRA_MS = 15_000
/** Motivos aceitos por `monde_sb_pendencia_falha` e o teto de ids por chamada da RPC. */
const PENDENCIA_LOTE = 500
const MAX_ERROS = 20

const RE_DATA = /^\d{4}-\d{2}-\d{2}$/
const STATUS_TODOS = ['open', 'overdue', 'settled', 'canceled'] as const
const STATUS_ABERTAS = ['open', 'overdue'] as const

// ── Tipos ──────────────────────────────────────────────────────────────────────────────────────
export interface OpcoesCargaContas {
  db: MondeDb
  /** Cliente da API já criado com o `prazo` da invocação (`criarClienteMonde({ prazo })`). */
  cliente: ClienteMonde
  onLog?: (mensagem: string) => void
  /** Relógio injetável (teste). */
  agora?: () => Date
  /** Teto de páginas de LISTA do histórico por tick (padrão 20; 0 = não roda o histórico). */
  historicoPaginas?: number
}

/** Só contagens e rótulos: nenhum nome, descrição ou documento. */
export interface ResumoCargaContas {
  /** Páginas de LISTA lidas neste tick (as que geram linha no Histórico do Monde). */
  paginas_lista: number
  categorias: number
  contas: number
  detalhes: number
  excluidas: number
  movimentos: number
  dias_movimentos: number
  movimentos_soltos: number
  /** Movimento solto cujo detalhe devolveu 404 (a RPC atual não tem "excluir movimento por id"). */
  movimentos_404: number
  /** Referências do próprio espelho que ele não tem: contas enfileiradas, movimentos gravados, 404, e o total ausente vivo (null = não medido). */
  referencias: {
    contas: number; movimentos: number; movimentos_404: number
    ausentes_contas: number | null; ausentes_movimentos: number | null
  }
  descoberta: { completa: boolean; de: string | null; ate: string | null }
  varredura: { ativa: boolean; paginas: number; concluida: boolean; sumidas: number | null }
  historico: { paginas: number; dias: number; concluido: boolean }
  pedido_movimentos: { dias: number; concluido: boolean }
  fila: { falhas: number; travadas: number }
  podou: boolean
  /** v6.6.3: a sombra das bases financeiras — SÓ contagens (nunca nome). */
  sombra: ResumoSombra
  orcamento_esgotado: boolean
  erros: string[]
}

export interface ResumoSombra {
  /** Nomes gravados por `monde_sb_nomes_upsert` neste tick, por tipo. */
  nomes: Record<TipoNome, number>
  /** Falhas do upsert de nomes: `tipo:CODIGO` → quantidade (nunca o nome). Não derrubam o passo nem o lote do espelho. */
  erros_nome: Record<string, number>
  /** `descartados`: itens das listas sem id uuid ou sem nome (lista não vazia sem nenhum item válido = falha, o dia não é marcado). */
  nomes_do_dia: { feito: boolean; contas_bancarias: number; centros_custo: number; operacoes: number | null; descartados: number; em_espera: boolean }
  pessoas: { lidas: number; sem_nome: number; nao_encontradas: number; erros: number; pendentes: number | null; travadas: number | null }
  /** `lidas` = vendas gravadas (inclui as `sem_operacao`, que entram com `operacao_id` nulo: é dado, não erro). Só contagens. */
  vendas: { lidas: number; sem_operacao: number; nao_encontradas: number; erros: number; pendentes: number | null; travadas: number | null }
  movimentos: { lidos: number; nao_encontrados: number; erros: number; pendentes: number | null; travados: number | null }
}

function novoResumo(): ResumoCargaContas {
  return {
    paginas_lista: 0, categorias: 0, contas: 0, detalhes: 0, excluidas: 0, movimentos: 0, dias_movimentos: 0,
    movimentos_soltos: 0, movimentos_404: 0,
    referencias: { contas: 0, movimentos: 0, movimentos_404: 0, ausentes_contas: null, ausentes_movimentos: null },
    descoberta: { completa: false, de: null, ate: null },
    varredura: { ativa: false, paginas: 0, concluida: false, sumidas: null },
    historico: { paginas: 0, dias: 0, concluido: false },
    pedido_movimentos: { dias: 0, concluido: false },
    fila: { falhas: 0, travadas: 0 },
    podou: false,
    sombra: {
      nomes: { conta_bancaria: 0, centro_custo: 0, operacao: 0, pessoa: 0 },
      erros_nome: {},
      nomes_do_dia: { feito: false, contas_bancarias: 0, centros_custo: 0, operacoes: null, descartados: 0, em_espera: false },
      pessoas: { lidas: 0, sem_nome: 0, nao_encontradas: 0, erros: 0, pendentes: null, travadas: null },
      vendas: { lidas: 0, sem_operacao: 0, nao_encontradas: 0, erros: 0, pendentes: null, travadas: null },
      movimentos: { lidos: 0, nao_encontrados: 0, erros: 0, pendentes: null, travados: null },
    },
    orcamento_esgotado: false, erros: [],
  }
}

/** Teto de páginas estourado — a API ignorou um filtro ou a paginação não termina. */
export class ErroTetoPaginas extends Error {
  constructor(contexto: string, teto: number) {
    super(`[monde:contas] ${contexto}: mais de ${teto} páginas — filtro ignorado ou paginação sem fim; nada foi gravado.`)
    this.name = 'ErroTetoPaginas'
  }
}

/**
 * Erro de RPC. `codigo` = SQLSTATE do PostgREST (22023 = validação do banco); `ident` = o identificador MAIÚSCULO das
 * validações nossas (`LEITURA_NO_FUTURO: …` → `LEITURA_NO_FUTURO`) ou null. O resto da mensagem do banco NUNCA entra:
 * erros de cast do Postgres (22P02/22007) ecoam o valor recebido.
 */
export class ErroRpc extends Error {
  constructor(readonly fn: string, readonly codigo: string | null, readonly ident: string | null) {
    super(`RPC ${fn} falhou${codigo ? ` [${codigo}]` : ''}${ident ? ` ${ident}` : ''}`)
    this.name = 'ErroRpc'
  }
}

/** Monta o `ErroRpc` a partir do `error` do PostgREST — regra ÚNICA (carga e conferência): só o SQLSTATE e o
 *  identificador das nossas validações; `message`/`details`/`hint` poderiam carregar a linha ou o valor recebido. */
export function erroRpcDe(fn: string, error: unknown): ErroRpc {
  const e = (typeof error === 'object' && error !== null ? error : {}) as { message?: unknown; code?: unknown }
  const ident = typeof e.message === 'string' ? (/^([A-Z][A-Z0-9_]{2,60}):/.exec(e.message)?.[1] ?? null) : null
  return new ErroRpc(fn, typeof e.code === 'string' && e.code !== '' ? e.code.slice(0, 20) : null, ident)
}

interface Ctx {
  op: OpcoesCargaContas
  db: MondeDb
  cliente: ClienteMonde
  agora: () => Date
  hoje: InstanteBrasilia
  resumo: ResumoCargaContas
}

// ── Utilidades ─────────────────────────────────────────────────────────────────────────────────
async function rpc(db: MondeDb, fn: string, args?: Record<string, unknown>): Promise<unknown> {
  const { data, error } = await db.rpc(fn, args)
  if (error) throw erroRpcDe(fn, error)
  return data
}

async function controle(db: MondeDb, chave: string): Promise<string | null> {
  const v = await rpc(db, 'monde_ingest_control_get', { p_chave: chave })
  return v === null || v === undefined || v === '' ? null : String(v)
}

async function gravar(db: MondeDb, itens: { chave: string; valor: string }[]): Promise<void> {
  await rpc(db, 'monde_ct_controle_gravar', { p_itens: itens })
}

function objeto(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
}

function json(texto: string | null): unknown {
  if (texto === null) return null
  try { return JSON.parse(texto) as unknown } catch { return null }
}

const maisDias = (dia: string, n: number) => menosDias(dia, -n)
const diasEntre = (a: string, b: string) => Math.round((Date.parse(`${b}T12:00:00Z`) - Date.parse(`${a}T12:00:00Z`)) / 86_400_000)

function somarMeses(ym: string, n: number): string {
  const [y, m] = ym.split('-').map(Number)
  const d = new Date(Date.UTC(y, m - 1 + n, 1))
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}`
}

/** Mensagem SEGURA para `erros[]`: as classes desta carga já são livres de conteúdo; o resto é truncado. */
function textoErro(e: unknown): string {
  if (e instanceof Error) return e.message.slice(0, 200)
  return 'erro desconhecido'
}

function erro(ctx: Ctx, mensagem: string): void {
  if (ctx.resumo.erros.length < MAX_ERROS) ctx.resumo.erros.push(mensagem)
}

/**
 * Grava os nomes acumulados: UMA chamada de `monde_sb_nomes_upsert` por tipo, itens `{id, nome}` (sem `extra`, que o
 * banco preserva; só `extras` — a lista `/accounts` — o manda). NUNCA lança: a falha vira contagem `tipo:CÓDIGO` em
 * `sombra.erros_nome` (só SQLSTATE/identificador das nossas validações, nunca o nome) e o tipo fica fora do `Set`
 * devolvido (= tipos gravados com sucesso).
 */
async function gravarNomes(
  ctx: Ctx, nomes: NomesAcumulados, extras?: ReadonlyMap<string, ItemNomeConta['extra']>,
): Promise<Set<TipoNome>> {
  const gravados = new Set<TipoNome>()
  for (const tipo of TIPOS_NOME) {
    if (nomes[tipo].size === 0) continue
    const itens = [...nomes[tipo]].map(([id, nome]) => {
      const extra = tipo === 'conta_bancaria' ? extras?.get(id) : undefined
      return extra ? { id, nome, extra } : { id, nome }
    })
    try {
      await rpc(ctx.db, 'monde_sb_nomes_upsert', { p_tipo: tipo, p_itens: itens })
      ctx.resumo.sombra.nomes[tipo] += itens.length
      gravados.add(tipo)
    } catch (e) {
      const codigo = e instanceof ErroRpc ? (e.ident ?? e.codigo ?? 'ERRO') : 'ERRO'
      const chave = `${tipo}:${codigo}`
      ctx.resumo.sombra.erros_nome[chave] = (ctx.resumo.sombra.erros_nome[chave] ?? 0) + 1
    }
  }
  return gravados
}

/** Marca falhas de pendência (`monde_sb_pendencia_falha`), ≤ 500 ids por chamada, e esvazia o acumulador. */
async function marcarPendencias(ctx: Ctx, tipo: 'movimento_detalhe' | 'pessoa_nome' | 'venda_operacao', falhas: Record<string, string[]>): Promise<void> {
  for (const motivo of Object.keys(falhas)) {
    const ids = [...new Set(falhas[motivo])]
    falhas[motivo] = []
    for (let i = 0; i < ids.length; i += PENDENCIA_LOTE) {
      await rpc(ctx.db, 'monde_sb_pendencia_falha', { p_tipo: tipo, p_ids: ids.slice(i, i + PENDENCIA_LOTE), p_motivo: motivo })
    }
  }
}

const ehConteudo = (e: unknown) => e instanceof ErroContas || e instanceof ErroTetoPaginas

/** Roda um passo: erro de conteúdo vai para `erros` e o tick segue; orçamento/API param o tick. */
async function passo(ctx: Ctx, nome: string, fn: () => Promise<void>): Promise<void> {
  try {
    await fn()
  } catch (e) {
    // Só orçamento, API instável (5xx/429/rede) e credencial recusada param o tick. 400/404 persistente numa lista de
    // b–e vira erro daquele passo: não pode impedir a fila (e os avisos de webhook) de rodar.
    if (e instanceof OrcamentoEsgotado || e instanceof ErroTransitorio || (e instanceof ErroMonde && (e.status === 401 || e.status === 403))) throw e
    erro(ctx, `${nome}: ${textoErro(e)}`)
  }
}

/** Passos que listam não começam página/dia novo com menos que isto no orçamento: o resto é da fila de detalhes. */
export const RESERVA_PARA_FILA_MS = 60_000
const semFolgaParaFila = (ctx: Ctx) => ctx.cliente.restaMs() < RESERVA_PARA_FILA_MS

/**
 * Percorre uma lista paginada por cursor, página a página. `aoPagina` roda DEPOIS de cada página (grava e
 * persiste o estado). `terminou=false` quando o teto de páginas da chamada foi atingido; o `cursor` devolvido é o da
 * próxima página a pedir.
 */
async function percorrer(
  ctx: Ctx,
  buscar: (cursor: string | null) => Promise<PaginaLista>,
  opts: {
    teto: number
    cursorInicial?: string | null
    /** `false` para listas que NÃO geram exportação no Monde (`/categories`). */
    contar?: boolean
    /** Não pede página nova quando o orçamento restante é só o da fila (varredura e histórico). */
    cedeFila?: boolean
    aoPagina: (data: unknown[], cursor: string | null, proximo: string | null) => Promise<void>
  },
): Promise<{ terminou: boolean; paginas: number; cursor: string | null }> {
  let cursor = opts.cursorInicial ?? null
  let paginas = 0
  for (;;) {
    if (paginas >= opts.teto || (opts.cedeFila && semFolgaParaFila(ctx))) return { terminou: false, paginas, cursor }
    const pagina = await buscar(cursor)
    paginas++
    if (opts.contar !== false) ctx.resumo.paginas_lista++
    const tem = pagina.pagination.has_next_page
    const proximo = tem ? (pagina.pagination.next_cursor ?? null) : null
    if (tem && !proximo) throw new Error('[monde:contas] has_next_page sem next_cursor.')
    await opts.aoPagina(pagina.data, cursor, proximo)
    if (!tem) return { terminou: true, paginas, cursor }
    cursor = proximo
  }
}

async function upsertLista(
  ctx: Ctx, itens: ContaListaPayload[], varreduraId: number | null, motivo: string, prioridade: 0 | 1,
): Promise<void> {
  if (itens.length === 0) return
  await rpc(ctx.db, 'monde_ct_contas_lista_upsert', {
    p_itens: itens, p_varredura_id: varreduraId, p_motivo: motivo, p_prioridade: prioridade,
  })
  ctx.resumo.contas += itens.length
}

/**
 * Lê UM dia de movimentos por inteiro (todas as páginas juntas, data de cada item = o dia, sem id repetido) e grava
 * numa chamada só com `p_dias_completos=[dia]`. Estourou o teto de páginas do dia ⇒ lança, NADA é gravado (marcar o
 * dia como completo com a lista pela metade excluiria os movimentos que faltaram). Devolve as páginas lidas.
 */
async function lerDia(ctx: Ctx, dia: string): Promise<number> {
  const brutos: unknown[] = []
  const r = await percorrer(ctx, (c) => ctx.cliente.listarMovimentacoes(dia, dia, c), {
    teto: TETO_PAGINAS_DIA, aoPagina: async (data) => { brutos.push(...data) },
  })
  if (!r.terminou) throw new ErroTetoPaginas(`movimentos de ${dia}`, TETO_PAGINAS_DIA)
  const itens = transformarMovimentosDoDia(brutos, dia)
  await rpc(ctx.db, 'monde_ct_movimentacoes_upsert', { p_itens: itens, p_dias_completos: [dia] })
  ctx.resumo.movimentos += itens.length
  ctx.resumo.dias_movimentos++
  return r.paginas
}

// ── a. categorias ──────────────────────────────────────────────────────────────────────────────
async function passoCategorias(ctx: Ctx): Promise<void> {
  if ((await controle(ctx.db, CT_CATEGORIAS_DIA)) === ctx.hoje.data) return
  const brutos: unknown[] = []
  const r = await percorrer(ctx, (c) => ctx.cliente.listarCategorias(c), {
    teto: TETO_PAGINAS_CATEGORIAS, contar: false, aoPagina: async (data) => { brutos.push(...data) },
  })
  if (!r.terminou) throw new ErroTetoPaginas('categorias', TETO_PAGINAS_CATEGORIAS)
  const porId = new Map(brutos.map((b, i) => transformarCategoria(b, i + 1)).map((c) => [c.id, c] as const))
  const itens = [...porId.values()]
  await rpc(ctx.db, 'monde_ct_categorias_upsert', { p_itens: itens })
  ctx.resumo.categorias = itens.length
  await gravar(ctx.db, [{ chave: CT_CATEGORIAS_DIA, valor: ctx.hoje.data }])
}

// ── b. descoberta ──────────────────────────────────────────────────────────────────────────────
async function passoDescoberta(ctx: Ctx): Promise<void> {
  const hoje = ctx.hoje.data
  const fechada = await controle(ctx.db, CT_DESCOBERTA_FECHADA)
  let de = fechada !== null && RE_DATA.test(fechada) ? maisDias(fechada, 1) : menosDias(hoje, JANELA_INICIAL_DIAS)
  if (de > hoje) de = hoje
  // Fatia ADAPTATIVA: estourou o teto de páginas ⇒ a do próximo tick encolhe (metade, mínimo 1); sucesso ⇒ cresce 1 até
  // o máximo SÓ se a projeção de páginas da fatia maior couber no teto (sem isso oscilaria 1↔2, estourando a cada dois
  // ticks). Sem a adaptação a MESMA fatia seria relida a cada tick (até 80 linhas no Histórico do Monde), para sempre.
  const salvo = Number(await controle(ctx.db, CT_DESCOBERTA_DIAS))
  const diasFatia = Number.isInteger(salvo) && salvo >= 1 ? Math.min(salvo, DESCOBERTA_DIAS_MAX) : DESCOBERTA_DIAS_MAX
  const ate = diasEntre(de, hoje) > diasFatia - 1 ? maisDias(de, diasFatia - 1) : hoje
  const diasLidos = diasEntre(de, ate) + 1
  ctx.resumo.descoberta.de = de
  ctx.resumo.descoberta.ate = ate

  const consultas: FiltroContas[] = [
    { status: ['settled'], dateField: 'settlement_date', dateFrom: de, dateTo: ate },
    { status: STATUS_TODOS, dateField: 'issue_date', dateFrom: de, dateTo: ate },
  ]
  let maxPaginas = 0
  for (const filtro of consultas) {
    const r = await percorrer(ctx, (c) => ctx.cliente.listarContas(filtro, c), {
      teto: TETO_PAGINAS_DESCOBERTA,
      aoPagina: async (data) => { await upsertLista(ctx, transformarListaContas(data), null, 'descoberta', 0) },
    })
    if (!r.terminou) {
      const erroTeto = new ErroTetoPaginas(`descoberta ${de}..${ate}`, TETO_PAGINAS_DESCOBERTA)
      // Fatia de 1 dia que ainda estoura segue como erro visível (sem encolher mais).
      if (diasLidos > 1) {
        await gravar(ctx.db, [{ chave: CT_DESCOBERTA_DIAS, valor: String(Math.max(1, Math.floor(diasLidos / 2))) }])
      }
      throw erroTeto
    }
    maxPaginas = Math.max(maxPaginas, r.paginas)
  }
  // Só cresce se a PROJEÇÃO couber (páginas ∝ dias): sem isto 1 dia cabe, 2 não, e a fatia oscilaria 1→2→1→2 para
  // sempre, jogando fora até 80 linhas do Histórico do Monde a cada estouro.
  const cresce = diasFatia < DESCOBERTA_DIAS_MAX && (maxPaginas * (diasLidos + 1)) / diasLidos <= TETO_PAGINAS_DESCOBERTA
  const proximaFatia = cresce ? diasFatia + 1 : diasFatia
  // Um dia só é "fechado" quando um tick de um dia POSTERIOR o leu inteiro (o que entra no fim da noite aparece
  // na leitura do dia seguinte). Fatia que acaba antes de hoje fecha até `ate`; a que alcança hoje fecha até ontem.
  const novoFechado = ate < hoje ? ate : menosDias(hoje, 1)
  await gravar(ctx.db, [
    { chave: CT_DESCOBERTA_FECHADA, valor: novoFechado },
    { chave: CT_DESCOBERTA_DIAS, valor: String(proximaFatia) },
  ])
  ctx.resumo.descoberta.completa = true
}

// ── c. movimentos de hoje e pedido de releitura ────────────────────────────────────────────────
async function passoMovimentosHoje(ctx: Ctx): Promise<void> {
  const ultimo = await controle(ctx.db, CT_MOV_HOJE_EM)
  const ultimoMs = ultimo === null ? Number.NaN : Date.parse(ultimo)
  if (!Number.isNaN(ultimoMs) && ctx.agora().getTime() - ultimoMs < INTERVALO_MOV_HOJE_MIN * 60_000) return
  const inicio = ctx.agora().toISOString()
  await lerDia(ctx, ctx.hoje.data)
  await gravar(ctx.db, [{ chave: CT_MOV_HOJE_EM, valor: inicio }])
}

function lerPedido(texto: string | null): { de: string; ate: string } | null {
  const o = objeto(json(texto))
  if (!o || typeof o.de !== 'string' || typeof o.ate !== 'string') return null
  if (!RE_DATA.test(o.de) || !RE_DATA.test(o.ate) || o.de > o.ate || diasEntre(o.de, o.ate) >= TETO_DIAS_PEDIDO) return null
  return { de: o.de, ate: o.ate }
}

async function passoPedidoMovimentos(ctx: Ctx): Promise<void> {
  const bruto = await controle(ctx.db, CT_PEDIDO_MOVIMENTOS)
  if (bruto === null) return
  const pedido = lerPedido(bruto)
  if (!pedido) {
    erro(ctx, `pedido de movimentos: ${CT_PEDIDO_MOVIMENTOS} inválido (esperado {de, ate} AAAA-MM-DD, até ${TETO_DIAS_PEDIDO} dias) — ignorado`)
    return
  }
  const est = objeto(json(await controle(ctx.db, CT_PEDIDO_MOVIMENTOS_PROX)))
  let prox = est && est.de === pedido.de && est.ate === pedido.ate && typeof est.prox === 'string' && RE_DATA.test(est.prox)
    ? est.prox : pedido.de
  let paginas = 0
  while (prox <= pedido.ate && paginas < TETO_PAGINAS_PEDIDO && !semFolgaParaFila(ctx)) {
    try {
      paginas += await lerDia(ctx, prox)
      ctx.resumo.pedido_movimentos.dias++
    } catch (e) {
      if (!ehConteudo(e)) throw e
      // Estado parado no dia que falhou: o pedido NÃO é dado por atendido com um dia sem leitura completa.
      erro(ctx, `pedido de movimentos ${prox}: ${textoErro(e)}`)
      return
    }
    prox = maisDias(prox, 1)
    await gravar(ctx.db, [{ chave: CT_PEDIDO_MOVIMENTOS_PROX, valor: JSON.stringify({ de: pedido.de, ate: pedido.ate, prox }) }])
  }
  if (prox > pedido.ate) {
    await gravar(ctx.db, [{ chave: CT_PEDIDO_MOVIMENTOS, valor: '' }, { chave: CT_PEDIDO_MOVIMENTOS_PROX, valor: '' }])
    ctx.resumo.pedido_movimentos.concluido = true
  }
}

// ── d. varredura das abertas ───────────────────────────────────────────────────────────────────
async function passoVarredura(ctx: Ctx): Promise<void> {
  const emCurso = (await controle(ctx.db, CT_VARREDURA_ABERTA)) === '1'
  const inicioTxt = await controle(ctx.db, CT_VARREDURA_INICIO)
  const pedido = await controle(ctx.db, CT_PEDIDO_ABERTAS)
  const inicioMs = inicioTxt === null ? Number.NaN : Date.parse(inicioTxt)
  const pedidoMs = pedido === null ? Number.NaN : Date.parse(pedido)
  // `monde_ct_varredura_abrir` CRIA quando não há aberta: não serve para espiar. A decisão é do estado `ct_`.
  const devida = emCurso || Number.isNaN(inicioMs)
    || ctx.agora().getTime() - inicioMs >= VARREDURA_INTERVALO_H * 3_600_000
    || (!Number.isNaN(pedidoMs) && pedidoMs > inicioMs)
  if (!devida || semFolgaParaFila(ctx)) return

  const v =objeto(await rpc(ctx.db, 'monde_ct_varredura_abrir', { p_tipo: 'abertas', p_filtro: { status: [...STATUS_ABERTAS] } }))
  const id = Number(v?.id)
  const iniciada = typeof v?.iniciada_em === 'string' ? v.iniciada_em : null
  if (!Number.isFinite(id) || iniciada === null) throw new Error('[monde:contas] monde_ct_varredura_abrir devolveu formato inesperado.')
  if (!emCurso || inicioTxt !== iniciada) {
    await gravar(ctx.db, [{ chave: CT_VARREDURA_INICIO, valor: iniciada }, { chave: CT_VARREDURA_ABERTA, valor: '1' }])
  }
  ctx.resumo.varredura.ativa = true

  const r = await percorrer(ctx, (c) => ctx.cliente.listarContas({ status: STATUS_ABERTAS }, c), {
    teto: TETO_PAGINAS_VARREDURA,
    cedeFila: true,
    cursorInicial: typeof v?.cursor === 'string' ? v.cursor : null,
    aoPagina: async (data, cursor, proximo) => {
      const itens = transformarListaContas(data)
      await upsertLista(ctx, itens, id, 'lista', 0)
      // Cursor SÓ depois do upsert. Na última página guarda o cursor DELA (não nulo): se o `concluir` falhar, o
      // próximo tick relê só a última página em vez de recomeçar as ~233.
      await rpc(ctx.db, 'monde_ct_varredura_avancar', { p_id: id, p_cursor: proximo ?? cursor, p_paginas: 1, p_contas: itens.length })
      ctx.resumo.varredura.paginas++
    },
  })
  if (!r.terminou) return
  const c = objeto(await rpc(ctx.db, 'monde_ct_varredura_concluir', { p_id: id }))
  await gravar(ctx.db, [{ chave: CT_VARREDURA_ABERTA, valor: '' }])
  ctx.resumo.varredura.concluida = true
  ctx.resumo.varredura.sumidas = typeof c?.sumidas === 'number' ? c.sumidas : null
}

// ── e. histórico ───────────────────────────────────────────────────────────────────────────────
interface EstadoHistorico { mes: string; etapa: 'liquidadas' | 'receber' | 'movimentos'; cursor: string | null; dia: string | null }

function lerHistorico(texto: string | null): EstadoHistorico | null {
  const o = objeto(json(texto))
  if (!o || typeof o.mes !== 'string' || !/^\d{4}-\d{2}$/.test(o.mes)) return null
  if (o.etapa !== 'liquidadas' && o.etapa !== 'receber' && o.etapa !== 'movimentos') return null
  return {
    mes: o.mes, etapa: o.etapa,
    cursor: typeof o.cursor === 'string' ? o.cursor : null,
    dia: typeof o.dia === 'string' && RE_DATA.test(o.dia) ? o.dia : null,
  }
}

/**
 * Histórico desde 2024-01, uma vez. Por mês: (1) liquidadas por `settlement_date`, (2) a receber por `due_date`
 * (até 12 meses à frente do mês corrente), (3) movimentações dia a dia. O estado (`ct_historico`) é gravado a cada
 * página de lista (cursor) e a cada dia de movimento. Contas entram na fila com motivo `historico`, prioridade 1.
 * O teto conta páginas de LISTA; um dia de movimentos já iniciado termina mesmo que passe do teto.
 */
async function passoHistorico(ctx: Ctx): Promise<void> {
  const teto = ctx.op.historicoPaginas ?? HISTORICO_PAGINAS_PADRAO
  const bruto = await controle(ctx.db, CT_HISTORICO)
  if (bruto === 'concluido') { ctx.resumo.historico.concluido = true; return }
  let est: EstadoHistorico = lerHistorico(bruto) ?? { mes: HISTORICO_INICIO_MES, etapa: 'liquidadas', cursor: null, dia: null }
  const mesAtual = ctx.hoje.mes
  const mesFim = somarMeses(mesAtual, HISTORICO_MESES_A_FRENTE)
  const salvar = () => gravar(ctx.db, [{ chave: CT_HISTORICO, valor: JSON.stringify(est) }])
  let usadas = 0

  while (usadas < teto) {
    if (est.mes > mesFim) {
      // As etapas de LISTA acabaram (as filas de detalhe não contam). A conferência (M6) lê este instante.
      await gravar(ctx.db, [
        { chave: CT_HISTORICO, valor: 'concluido' },
        { chave: CT_HISTORICO_CONCLUIDO_EM, valor: ctx.agora().toISOString() },
      ])
      ctx.resumo.historico.concluido = true
      return
    }
    const { from, to } = rangeDoMes(est.mes)
    // Liquidada em mês futuro não existe: pula direto para o "a receber".
    if (est.etapa === 'liquidadas' && est.mes > mesAtual) { est = { mes: est.mes, etapa: 'receber', cursor: null, dia: null }; continue }

    if (est.etapa === 'liquidadas' || est.etapa === 'receber') {
      const etapa = est.etapa
      const filtro: FiltroContas = etapa === 'liquidadas'
        ? { status: ['settled'], dateField: 'settlement_date', dateFrom: from, dateTo: to }
        : { transactionKind: 'credit', dateField: 'due_date', dateFrom: from, dateTo: to, status: STATUS_TODOS }
      const r = await percorrer(ctx, (c) => ctx.cliente.listarContas(filtro, c), {
        teto: teto - usadas,
        cedeFila: true,
        cursorInicial: est.cursor,
        aoPagina: async (data, cursor, proximo) => {
          await upsertLista(ctx, transformarListaContas(data), null, 'historico', 1)
          est = { ...est, cursor: proximo ?? cursor }
          await salvar()
        },
      })
      usadas += r.paginas
      ctx.resumo.historico.paginas += r.paginas
      if (!r.terminou) return
      est = etapa === 'liquidadas'
        ? { ...est, etapa: 'receber', cursor: null }
        : est.mes <= mesAtual
          ? { ...est, etapa: 'movimentos', cursor: null, dia: from }
          : { mes: somarMeses(est.mes, 1), etapa: 'liquidadas', cursor: null, dia: null }
      await salvar()
      continue
    }

    // movimentos, dia a dia (o mês corrente vai até hoje; o resto do mês é dos passos c/descoberta)
    const ultimoDia = to < ctx.hoje.data ? to : ctx.hoje.data
    let dia = est.dia ?? from
    while (dia <= ultimoDia) {
      if (usadas >= teto || semFolgaParaFila(ctx)) return
      let n = 0
      try {
        n = await lerDia(ctx, dia)
      } catch (e) {
        if (!ehConteudo(e)) throw e
        // O estado FICA parado neste dia (e o erro se repete a cada tick): avançar daria o histórico por
        // concluído — e carimbaria `ct_historico_concluido_em`, em que a conferência confia — com um dia não lido.
        erro(ctx, `histórico movimentos ${dia}: ${textoErro(e)}`)
        return
      }
      usadas += n
      ctx.resumo.historico.paginas += n
      ctx.resumo.historico.dias++
      dia = maisDias(dia, 1)
      est = { ...est, dia }
      await salvar()
    }
    est = { mes: somarMeses(est.mes, 1), etapa: 'liquidadas', cursor: null, dia: null }
    await salvar()
  }
}

// ── f. fila de detalhes ────────────────────────────────────────────────────────────────────────
interface ItemFila { conta_id: string; prioridade: number; tentativas: number }

function lerFila(data: unknown): ItemFila[] {
  if (data === null || data === undefined) return []
  if (!Array.isArray(data)) throw new Error('[monde:contas] monde_ct_fila_proximos devolveu formato inesperado.')
  return data.map((x) => {
    const o = objeto(x)
    if (!o || typeof o.conta_id !== 'string') throw new Error('[monde:contas] monde_ct_fila_proximos devolveu item inválido.')
    return { conta_id: o.conta_id, prioridade: Number(o.prioridade ?? 0), tentativas: Number(o.tentativas ?? 0) }
  })
}

/** Código curto do erro de validação do banco (`CHAVE_DESCONHECIDA: …` → `CHAVE_DESCONHECIDA`): nunca o conteúdo. */
function codigoDe(e: ErroRpc): string {
  return e.ident ?? 'VALIDACAO'
}

async function registrarFalha(ctx: Ctx, contaId: string, codigo: string): Promise<void> {
  const t = Number(await rpc(ctx.db, 'monde_ct_fila_falha', { p_conta_id: contaId, p_erro: codigo }))
  ctx.resumo.fila.falhas++
  // Conta travada (≥ N falhas) já foi reportada N vezes: não alarma de novo a cada tick.
  if (!(t >= FILA_MAX_FALHAS)) erro(ctx, `fila: conta falhou (${codigo})`)
}

/**
 * Grava um lote de detalhes. A RPC é atômica e recusa o lote INTEIRO se UM item não passa na validação (22023):
 * nesse caso regrava item a item e manda para `fila_falha` só quem falha sozinho. Erro que não é de validação do
 * item (leitura no futuro, conflito, rede) sobe.
 */
async function gravarLote(
  ctx: Ctx, itens: ContaDetalhePayload[], excluidas: string[], lidoAntes: string | null,
  /** O que fazer com o item que falha SOZINHO na validação (padrão: `fila_falha`; a sombra de pessoas não mexe na fila). */
  falhaItem: (id: string, codigo: string) => Promise<void> = (id, codigo) => registrarFalha(ctx, id, codigo),
): Promise<void> {
  const chamar = (i: ContaDetalhePayload[], e: string[]) =>
    rpc(ctx.db, 'monde_ct_contas_detalhe_upsert', { p_itens: i, p_excluidas: e, p_lido_antes_de: lidoAntes })
  const validacaoDoItem = (e: unknown): e is ErroRpc =>
    e instanceof ErroRpc && e.codigo === '22023' && !/^(LEITURA_NO_FUTURO|CONFLITO)/.test(e.ident ?? '')
  try {
    await chamar(itens, excluidas)
    ctx.resumo.detalhes += itens.length
    ctx.resumo.excluidas += excluidas.length
  } catch (e) {
    if (!validacaoDoItem(e)) throw e
    if (excluidas.length > 0) {
      await chamar([], excluidas)
      ctx.resumo.excluidas += excluidas.length
    }
    for (const item of itens) {
      try {
        await chamar([item], [])
        ctx.resumo.detalhes++
      } catch (e2) {
        if (!validacaoDoItem(e2)) throw e2
        await falhaItem(item.id, codigoDe(e2))
      }
    }
  }
}

async function passoFila(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  const tentados = new Set<string>()
  let travadasTentadas = 0
  const leitor = criarLeitor(ctx, { disjuntor: true, nomes: true })

  try {
    for (;;) {
      if (cliente.restaMs() <= RESERVA_MS) { ctx.resumo.orcamento_esgotado = true; break }
      // `fila_proximos` NÃO tira da fila e `fila_falha` não empurra para trás: o que já foi tentado neste tick sai por
      // conjunto, e o pedido cresce com ele para chegar em quem ainda não foi visto.
      const fila = lerFila(await rpc(ctx.db, 'monde_ct_fila_proximos', { p_limite: Math.min(1000, FILA_BUSCA + tentados.size) }))
      // Defesa: prioridade 0 antes da 1 (ordenação estável; o banco já devolve assim).
      const novos = fila.filter((f) => !tentados.has(f.conta_id)).sort((a, b) => a.prioridade - b.prioridade)
      if (novos.length === 0) break

      for (const f of novos) {
        if (cliente.restaMs() <= RESERVA_MS) { ctx.resumo.orcamento_esgotado = true; await leitor.descarregar(); return }
        tentados.add(f.conta_id)
        if (f.tentativas >= FILA_MAX_FALHAS) {
          if (travadasTentadas >= FILA_TRAVADAS_POR_TICK) { ctx.resumo.fila.travadas++; continue }
          travadasTentadas++
        }
        await leitor.ler(f.conta_id)
      }
      await leitor.descarregar()
    }
    await leitor.descarregar()
  } catch (e) {
    if (e instanceof DisjuntorFormato) {
      // Grava o que já foi lido com sucesso; as contas que não chegaram a ser lidas ficam intactas (sem falha).
      await leitor.descarregar()
      erro(ctx, `fila: ${FILA_FORMATO_CONSECUTIVOS_MAX} detalhes seguidos com FORMATO — consumo da fila interrompido neste tick`)
      return
    }
    await leitor.salvarAoFalhar(e)
    throw e
  }
}

/**
 * Leitor de detalhes em lotes — o miolo da etapa (f), reusado por `lerDetalhesDeContas` (conferência, M6).
 * `ler(id)`: GET do detalhe; 404 ⇒ excluída; erro de UMA conta ⇒ `fila_falha` e segue; infra/credencial/orçamento sobem.
 */
/** Disjuntor: N `ErroFormato` seguidos — interno, capturado por `passoFila` (nunca sai do módulo). */
class DisjuntorFormato extends Error {
  constructor() {
    super('disjuntor de formato')
    this.name = 'DisjuntorFormato'
  }
}

/** `nomes`: extrai os nomes dos detalhes lidos para a sombra (v6.6.3) — só o tick (`passoFila`); a conferência não. */
function criarLeitor(ctx: Ctx, opts: { disjuntor?: boolean; nomes?: boolean } = {}) {
  let formatoSeguidos = 0
  let lote: ContaDetalhePayload[] = []
  let excluidas: string[] = []
  let lidoAntes: string | null = null
  let nomes = novosNomes()

  const descarregar = async () => {
    if (lote.length === 0 && excluidas.length === 0) { lidoAntes = null; return }
    const [l, e, t, n] = [lote, excluidas, lidoAntes, nomes]
    lote = []; excluidas = []; lidoAntes = null; nomes = novosNomes()
    await gravarLote(ctx, l, e, t)
    if (opts.nomes) await gravarNomes(ctx, n) // nunca lança: falha de nome não derruba o lote do espelho
  }

  const ler = async (id: string): Promise<void> => {
    // Instante tomado ANTES do 1º GET do lote: a RPC só tira da fila quem não recebeu sinal depois dele.
    if (lidoAntes === null) lidoAntes = ctx.agora().toISOString()
    let corpo: Record<string, unknown> | null
    try {
      corpo = await ctx.cliente.detalheConta(id)
    } catch (e) {
      // Corpo fora da forma: é DESTA conta (as outras do lote seguem). Sem isto a conta ficava na frente da fila
      // para sempre, sem nunca receber `fila_falha`, e o lote baixado em memória se perdia.
      if (e instanceof ErroFormato) {
        await registrarFalha(ctx, id, 'FORMATO')
        formatoSeguidos++
        if (opts.disjuntor && formatoSeguidos >= FILA_FORMATO_CONSECUTIVOS_MAX) throw new DisjuntorFormato()
        return
      }
      // Infra/autenticação/orçamento: não é culpa da conta (e repetiria nas demais) — para o passo.
      if (!(e instanceof ErroMonde) || e instanceof ErroTransitorio || e.status === 401 || e.status === 403) throw e
      await registrarFalha(ctx, id, `HTTP ${e.status}`)
      return
    }
    formatoSeguidos = 0 // corpo lido (mesmo 404): a API não mudou a forma de TODOS os detalhes
    if (corpo === null) {
      excluidas.push(id)
    } else {
      try {
        lote.push(transformarDetalheConta(corpo))
        if (opts.nomes) nomesDoDetalheConta(corpo, nomes)
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        await registrarFalha(ctx, id, e.codigo)
        return
      }
    }
    if (lote.length + excluidas.length >= FILA_LOTE) await descarregar()
  }

  /** Orçamento esgotado / API fora: grava antes o que JÁ foi baixado (cada GET custou 1,3 s). */
  const salvarAoFalhar = async (e: unknown): Promise<void> => {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      try { await descarregar() } catch (e2) { erro(ctx, `fila: ${textoErro(e2)}`) }
    }
  }

  return { ler, descarregar, salvarAoFalhar }
}

function ctxAvulso(op: { db: MondeDb; cliente: ClienteMonde; onLog?: (m: string) => void; agora?: () => Date }): Ctx {
  const agora = op.agora ?? (() => new Date())
  const resumo = novoResumo()
  return { op: { db: op.db, cliente: op.cliente, onLog: op.onLog, agora }, db: op.db, cliente: op.cliente, agora, hoje: brasilia(agora()), resumo }
}

export interface ResultadoLeituraDetalhes { lidas: number; excluidas: number; falhas: number }

/**
 * Lê o detalhe de uma lista arbitrária de ids (a mesma mecânica da etapa f): instante antes do 1º GET do lote em
 * `p_lido_antes_de`, 404 ⇒ excluída, lote recusado pela validação ⇒ item a item, falha de uma conta ⇒ `fila_falha`.
 * Lança `OrcamentoEsgotado`/`ErroMonde` (depois de gravar o que já baixou): quem chama decide.
 */
export async function lerDetalhesDeContas(
  op: { db: MondeDb; cliente: ClienteMonde; ids: readonly string[]; onLog?: (m: string) => void; agora?: () => Date },
): Promise<ResultadoLeituraDetalhes> {
  const ctx = ctxAvulso(op)
  const leitor = criarLeitor(ctx)
  try {
    for (const id of new Set(op.ids)) {
      if (op.cliente.restaMs() <= RESERVA_MS) throw new OrcamentoEsgotado()
      await leitor.ler(id)
    }
    await leitor.descarregar()
  } catch (e) {
    await leitor.salvarAoFalhar(e)
    throw e
  }
  op.onLog?.(`detalhes: ${ctx.resumo.detalhes} lida(s), ${ctx.resumo.excluidas} excluída(s), ${ctx.resumo.fila.falhas} falha(s)`)
  return { lidas: ctx.resumo.detalhes, excluidas: ctx.resumo.excluidas, falhas: ctx.resumo.fila.falhas }
}

/**
 * Procura contas por NÚMERO (`/bills?number=<n>`, os 4 status, 1 página de lista), grava os campos de lista (motivo
 * `conferencia`, prioridade 0) e lê o detalhe dos achados. Devolve os ids achados (vazio = nenhuma conta com o número).
 */
export async function buscarContasPorNumero(
  op: { db: MondeDb; cliente: ClienteMonde; numero: string; onLog?: (m: string) => void; agora?: () => Date },
): Promise<string[]> {
  const ctx = ctxAvulso(op)
  const numero = op.numero.trim()
  const pagina = await op.cliente.listarContas({ number: numero, status: STATUS_TODOS }, null)
  const itens = transformarListaContas(pagina.data)
  await upsertLista(ctx, itens, null, 'conferencia', 0)
  // Só os de número IGUAL (o casamento da API pode não ser exato; o que sobrar fica no espelho, mas não é "a conta").
  const ids = itens.filter((i) => i.numero === numero).map((i) => i.id)
  if (ids.length > 0) await lerDetalhesDeContas({ db: op.db, cliente: op.cliente, ids, onLog: op.onLog, agora: op.agora })
  op.onLog?.(`número buscado: ${ids.length} conta(s) achada(s)`)
  return ids
}

// ── Carga AVULSA anterior a 2024-01 (v6.6.3, D9) ───────────────────────────────────────────────
/** Estado da carga avulsa: JSON `{mes, cursor}` ou `'concluido'`. Prefixo `ct_` (a RPC de gravação recusa outro). */
export const CT_ANTERIOR = 'ct_anterior'
/** Meses (liquidação) cobertos: o robô cita lançamentos de 2022-10-24 a 2023-12-31. */
export const ANTERIOR_MES_INICIO = '2022-10'
export const ANTERIOR_MES_FIM = '2023-12'
/** Intervalo `[de, ate)` pedido a `monde_sb_operacao_numeros` (a cada chamada). */
export const ANTERIOR_NUMEROS_DE = '2022-10-01'
export const ANTERIOR_NUMEROS_ATE = '2024-01-01'
export const ANTERIOR_PAGINAS_PADRAO = 20

/** Só contagens: nenhum nome, descrição ou documento. */
export interface ResumoCargaAnterior {
  /** Páginas de LISTA lidas nesta chamada (cada uma é 1 linha no Histórico de exportações do Monde). */
  paginas_lista: number
  /** Mês (`AAAA-MM`) em que a carga está/parou; null quando já estava concluída. */
  mes: string | null
  /** Itens listados cujo número o robô cita. */
  achadas: number
  lidas: number
  excluidas: number
  falhas: number
  /** Números distintos que o robô cita no período (null = chamada já concluída, não consultou). */
  numeros_total: number | null
  concluido: boolean
  orcamento_esgotado: boolean
  /** Erros de conteúdo (mensagens fixas, sem dado): a chamada não listou nem avançou. */
  erros: string[]
}

/** Interno: detalhe de conta da página falhou — a página NÃO avança o estado (capturado em `executarCargaContasAnterior`). */
class PaginaComFalha extends Error {
  constructor() {
    super('página com falha de detalhe')
    this.name = 'PaginaComFalha'
  }
}

function lerAnterior(texto: string | null): { mes: string; cursor: string | null } | null {
  const o = objeto(json(texto))
  if (!o || typeof o.mes !== 'string' || !/^\d{4}-\d{2}$/.test(o.mes)) return null
  if (o.mes < ANTERIOR_MES_INICIO || o.mes > ANTERIOR_MES_FIM) return null
  return { mes: o.mes, cursor: typeof o.cursor === 'string' ? o.cursor : null }
}

/**
 * Estende o espelho de contas a 10/2022–12/2023 trazendo SÓ as contas que a base Operação (robô) cita (D9). Resumível
 * (`ct_anterior`), uma fatia de `paginas` páginas de LISTA por chamada; roda sob o lock `contas` da rota, avulsa e
 * supervisionada (não é passo do tick).
 *
 * Caminho: lista as liquidadas do mês (`settlement_date`, `settled` — o filtro do histórico), filtra pelo número (trim)
 * e lê o DETALHE dos achados com extração de nomes. NÃO grava a lista (`monde_ct_contas_lista_upsert` enfileiraria em
 * `monde.conta_fila`, que conta no portão das conferências): o upsert de detalhe cria a conta (natureza/tipo vêm do
 * detalhe, 0313) e não enfileira. O estado só avança DEPOIS dos detalhes da página gravados: orçamento esgotado no
 * meio ⇒ grava o baixado e a página é relida na chamada seguinte (idempotente).
 */
export async function executarCargaContasAnterior(
  op: { db: MondeDb; cliente: ClienteMonde; paginas?: number; onLog?: (m: string) => void; agora?: () => Date },
): Promise<ResumoCargaAnterior> {
  const ctx = ctxAvulso(op)
  const teto = op.paginas ?? ANTERIOR_PAGINAS_PADRAO
  const out: ResumoCargaAnterior = {
    paginas_lista: 0, mes: null, achadas: 0, lidas: 0, excluidas: 0, falhas: 0, numeros_total: null,
    concluido: false, orcamento_esgotado: false, erros: [],
  }
  const fechar = (): ResumoCargaAnterior => {
    out.lidas = ctx.resumo.detalhes
    out.excluidas = ctx.resumo.excluidas
    out.falhas = ctx.resumo.fila.falhas
    out.paginas_lista = ctx.resumo.paginas_lista
    op.onLog?.(
      `contas-anterior: ${out.paginas_lista} página(s), mês ${out.mes ?? '-'}, ${out.achadas} achada(s), ${out.lidas} lida(s), ` +
      `${out.excluidas} excluída(s), ${out.falhas} falha(s), concluído=${out.concluido}`,
    )
    return out
  }

  const bruto = await controle(ctx.db, CT_ANTERIOR)
  if (bruto === 'concluido') { out.concluido = true; return fechar() }
  // Estado presente que não parseia ou está fora da faixa NÃO recomeça de 2022-10 calado: erro de conteúdo, sem listar
  // e sem gravar estado.
  if (bruto !== null && lerAnterior(bruto) === null) {
    out.erros.push(`${CT_ANTERIOR} inválido ou fora da faixa; nada foi listado nem gravado`)
    return fechar()
  }

  const r = objeto(await rpc(ctx.db, 'monde_sb_operacao_numeros', { p_de: ANTERIOR_NUMEROS_DE, p_ate: ANTERIOR_NUMEROS_ATE }))
  const lista = r?.numeros
  // "Robô sem números" (total 0), total divergente ou formato estranho NÃO podem virar "carga concluída": erro de
  // conteúdo (HTTP 200 com `erros`), sem listar, sem avançar o estado.
  let motivo: string | null = null
  const total = r?.total
  if (!Array.isArray(lista) || !lista.every((x) => typeof x === 'string') || typeof total !== 'number') {
    motivo = 'monde_sb_operacao_numeros devolveu formato inesperado'
  } else if (total === 0 || lista.length === 0) {
    motivo = 'a base Operação não cita nenhum número no período'
  } else if (lista.length !== total) {
    motivo = 'monde_sb_operacao_numeros: total diverge da lista de números'
  }
  if (motivo !== null) {
    out.erros.push(motivo)
    return fechar()
  }
  const numeros = new Set((lista as string[]).map((n) => n.trim()).filter((n) => n !== ''))
  out.numeros_total = numeros.size

  let est = lerAnterior(bruto) ?? { mes: ANTERIOR_MES_INICIO, cursor: null as string | null }
  const salvar = () => gravar(ctx.db, [{ chave: CT_ANTERIOR, valor: JSON.stringify(est) }])
  const leitor = criarLeitor(ctx, { nomes: true })
  let usadas = 0

  try {
    while (usadas < teto && est.mes <= ANTERIOR_MES_FIM) {
      out.mes = est.mes
      const { from, to } = rangeDoMes(est.mes)
      const filtro: FiltroContas = { status: ['settled'], dateField: 'settlement_date', dateFrom: from, dateTo: to }
      const mes = est.mes
      const p = await percorrer(ctx, (c) => {
        if (ctx.cliente.restaMs() <= RESERVA_MS) throw new OrcamentoEsgotado()
        return ctx.cliente.listarContas(filtro, c)
      }, {
        teto: teto - usadas,
        cursorInicial: est.cursor,
        aoPagina: async (data, _cursor, proximo) => {
          const achados = transformarListaContas(data).filter((i) => i.numero !== null && numeros.has(i.numero.trim()))
          out.achadas += achados.length
          const falhasAntes = ctx.resumo.fila.falhas
          for (const a of achados) {
            if (ctx.cliente.restaMs() <= RESERVA_MS) throw new OrcamentoEsgotado()
            await leitor.ler(a.id)
          }
          await leitor.descarregar()
          // Falha de detalhe (≠ 404, que é dado) cai em `monde_ct_fila_falha`, que aqui não relê nada (a carga não
          // enfileira): avançar daria a carga por feita com conta faltando. Fail-closed: a página não avança o estado
          // (nem cursor, nem mês, nem `concluido`) e será relida; o já gravado é idempotente.
          const falhou = ctx.resumo.fila.falhas - falhasAntes
          if (falhou > 0) {
            out.erros.push(`detalhe de ${falhou} conta(s) falhou; a página será relida — estado não avançou`)
            throw new PaginaComFalha()
          }
          if (proximo !== null) { est = { mes, cursor: proximo }; await salvar() }
        },
      })
      usadas += p.paginas
      if (!p.terminou) break
      est = { mes: somarMeses(mes, 1), cursor: null }
      if (est.mes > ANTERIOR_MES_FIM) {
        await gravar(ctx.db, [{ chave: CT_ANTERIOR, valor: 'concluido' }])
        out.concluido = true
        break
      }
      await salvar()
    }
  } catch (e) {
    await leitor.salvarAoFalhar(e)
    if (e instanceof PaginaComFalha) return fechar()
    if (e instanceof OrcamentoEsgotado) {
      out.orcamento_esgotado = true
      return fechar()
    }
    throw e
  }
  return fechar()
}

// ── f0. referências ausentes ───────────────────────────────────────────────────────────────────
const RE_UUID = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/

function listaDeIds(v: unknown): string[] | null {
  if (!Array.isArray(v)) return null
  return v.every((x) => typeof x === 'string' && RE_UUID.test(x)) ? (v as string[]) : null
}

/**
 * Busca o que o PRÓPRIO espelho referencia e não tem (contas citadas por fatura/movimento; movimentos citados por conta).
 * Roda ANTES da fila: as contas enfileiradas aqui são lidas no mesmo tick. NUNCA consome a reserva da fila: só entra com
 * `restaMs()` acima de `RESERVA_PARA_FILA_MS + REFERENCIAS_MARGEM_MS` e o laço de movimentos para (sem marcar
 * `orcamento_esgotado`: a fila ainda tem orçamento) ao chegar em `RESERVA_PARA_FILA_MS`.
 *
 * Memória de tentativa (404 persistente não volta a cada tick): `monde_ct_referencias_pendentes` só ESCOLHE; a tentativa é
 * marcada aqui por `monde_ct_referencias_tentadas` e SÓ do que foi consultado — conta enfileirada com sucesso; movimento
 * cujo GET foi feito (lido, 404 ou erro de conteúdo daquele item). O que não chegou a ser consultado (parada por orçamento,
 * erro de infra) mantém a elegibilidade. O 404 aqui só é contado.
 */
async function passoReferencias(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  if (ctx.resumo.orcamento_esgotado || cliente.restaMs() <= RESERVA_PARA_FILA_MS + REFERENCIAS_MARGEM_MS) return
  const r = objeto(await rpc(ctx.db, 'monde_ct_referencias_pendentes', { p_limite: REFERENCIAS_MAX }))
  const contas = listaDeIds(r?.contas)
  const movimentos = listaDeIds(r?.movimentos)
  const aus = objeto(r?.ausentes)
  if (!r || contas === null || movimentos === null || !aus || typeof aus.contas !== 'number' || typeof aus.movimentos !== 'number') {
    erro(ctx, 'referências: monde_ct_referencias_pendentes devolveu formato inesperado')
    return
  }
  ctx.resumo.referencias.ausentes_contas = aus.contas
  ctx.resumo.referencias.ausentes_movimentos = aus.movimentos

  const marcar = async (ids: string[]) => {
    if (ids.length > 0) await rpc(ctx.db, 'monde_ct_referencias_tentadas', { p_ids: ids })
  }

  // Prioridade 1: referência é majoritariamente histórica e não passa à frente de aviso de webhook (prioridade 0).
  if (contas.length > 0) {
    await rpc(ctx.db, 'monde_ct_fila_enfileirar', { p_ids: contas, p_motivo: 'movimento', p_prioridade: 1 })
    ctx.resumo.referencias.contas += contas.length
    await marcar(contas)
  }

  let lote: ReturnType<typeof transformarMovimentacaoDetalhe>[] = []
  let loteIds: string[] = []
  let nomes = novosNomes()
  const consultados: string[] = []
  const descarregar = async () => {
    if (lote.length === 0) return
    const [l, n] = [lote, nomes]
    lote = []
    loteIds = []
    nomes = novosNomes()
    await rpc(ctx.db, 'monde_ct_movimentacoes_upsert', { p_itens: l })
    ctx.resumo.referencias.movimentos += l.length
    ctx.resumo.movimentos += l.length
    await gravarNomes(ctx, n)
  }
  try {
    for (const id of movimentos) {
      // O que sobra é da fila de detalhes: parar aqui NÃO é orçamento esgotado.
      if (cliente.restaMs() <= RESERVA_PARA_FILA_MS) break
      let corpo: unknown
      try {
        corpo = await cliente.detalheMovimentacao(id)
      } catch (e) {
        // Mesma regra da fila de contas: corpo fora da forma ou HTTP persistente (≠ 401/403) é DESTE movimento — conta
        // como tentativa e segue. Sem isto ele voltava primeiro a cada tick e travava as referências de trás.
        // Infra/autenticação/orçamento não são culpa do item: sobem.
        if (e instanceof ErroFormato || (e instanceof ErroMonde && !(e instanceof ErroTransitorio) && e.status !== 401 && e.status !== 403)) {
          consultados.push(id)
          erro(ctx, `referências: detalhe de movimento recusado (${e instanceof ErroMonde ? `HTTP ${e.status}` : 'FORMATO'})`)
          continue
        }
        throw e
      }
      consultados.push(id) // o GET foi feito: lido, 404 ou erro de conteúdo contam como tentativa
      if (corpo === null) { ctx.resumo.referencias.movimentos_404++; continue }
      try {
        lote.push(transformarMovimentacaoDetalhe(corpo))
        loteIds.push(id)
        nomesDoDetalheMovimento(corpo, nomes)
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        erro(ctx, `referências: ${e.codigo}`)
        continue
      }
      if (lote.length >= SOLTOS_LOTE) await descarregar()
    }
    await descarregar()
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      // O lote que não chegou a ser gravado NÃO conta como tentativa (volta no próximo tick, sem esperar 1 h).
      const naoGravados = new Set(loteIds)
      try { await descarregar(); naoGravados.clear() } catch (e2) { erro(ctx, `referências: ${textoErro(e2)}`) }
      // Só os consultados; o erro original segue (falha ao marcar vira erro e NÃO o engole).
      try { await marcar(consultados.filter((x) => !naoGravados.has(x))) } catch (e3) { erro(ctx, `referências: tentativas não marcadas (${textoErro(e3)})`) }
    }
    throw e
  }
  await marcar(consultados)
}

// ── g. movimentos soltos ───────────────────────────────────────────────────────────────────────
async function passoSoltos(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  if (ctx.resumo.orcamento_esgotado || cliente.restaMs() <= RESERVA_SOLTOS_MS) return
  const lista = await rpc(ctx.db, 'monde_ct_movimentos_sem_detalhe', { p_limite: SOLTOS_MAX })
  if (!Array.isArray(lista)) return
  const soltos = lista
    .map((x) => { const o = objeto(x); return { id: o?.id, data: o?.data } })
    .filter((x): x is { id: string; data: unknown } => typeof x.id === 'string')
  // Dias (únicos, na ordem da lista = mais recentes primeiro) dos movimentos que deram 404.
  const dias404 = new Set<string>()

  let lote: ReturnType<typeof transformarMovimentacaoDetalhe>[] = []
  let nomes = novosNomes()
  const descarregar = async () => {
    if (lote.length === 0) return
    const [l, n] = [lote, nomes]
    lote = []
    nomes = novosNomes()
    await rpc(ctx.db, 'monde_ct_movimentacoes_upsert', { p_itens: l })
    ctx.resumo.movimentos_soltos += l.length
    ctx.resumo.movimentos += l.length
    await gravarNomes(ctx, n)
  }
  try {
    for (const { id, data } of soltos) {
      if (cliente.restaMs() <= RESERVA_MS) { ctx.resumo.orcamento_esgotado = true; break }
      const corpo = await cliente.detalheMovimentacao(id)
      if (corpo === null) {
        ctx.resumo.movimentos_404++
        if (typeof data === 'string' && RE_DATA.test(data)) dias404.add(data)
        continue
      }
      try {
        lote.push(transformarMovimentacaoDetalhe(corpo))
        nomesDoDetalheMovimento(corpo, nomes)
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        erro(ctx, `movimentos soltos: ${e.codigo}`)
        continue
      }
      if (lote.length >= SOLTOS_LOTE) await descarregar()
    }
    await descarregar()
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      try { await descarregar() } catch (e2) { erro(ctx, `movimentos soltos: ${textoErro(e2)}`) }
    }
    throw e
  }

  // O 404 prova que o movimento sumiu do Monde, mas a RPC não exclui por id: o DIA dele é relido por inteiro (a
  // releitura completa marca como excluído quem não veio). Sem folga de orçamento fica para o próximo tick — o solto
  // volta da RPC e dá 404 de novo.
  let relidos = 0
  for (const dia of dias404) {
    if (relidos >= SOLTOS_DIAS_RELIDOS_MAX || ctx.resumo.orcamento_esgotado || cliente.restaMs() < Math.max(RESERVA_SOLTOS_MS, RESERVA_RELEITURA_DIA_MS)) break
    try {
      await lerDia(ctx, dia)
      relidos++
    } catch (e) {
      if (!ehConteudo(e)) throw e
      relidos++
      erro(ctx, `movimentos soltos, releitura de ${dia}: ${textoErro(e)}`)
    }
  }
}

// ── i–k. sombra das bases financeiras (v6.6.3) ─────────────────────────────────────────────────
/** `true` quando o erro de GET é DESTE item (corpo fora da forma ou HTTP persistente ≠ 401/403): conta e segue. Infra/credencial/orçamento sobem. */
function erroDoItem(e: unknown): boolean {
  return e instanceof ErroFormato || (e instanceof ErroMonde && !(e instanceof ErroTransitorio) && e.status !== 401 && e.status !== 403)
}

/** Erro de validação do ITEM pelo banco (22023 que não é leitura no futuro nem conflito): o mesmo critério de `gravarLote`. */
function ehValidacaoDeItem(e: unknown): boolean {
  return e instanceof ErroRpc && e.codigo === '22023' && !/^(LEITURA_NO_FUTURO|CONFLITO)/.test(e.ident ?? '')
}

/** i. Nomes do dia: `/accounts` + `/cost_centers` (todas as páginas) + operações (SQL). 1×/dia SP; sem folga ou com falha NÃO marca o dia. */
async function passoNomesDoDia(ctx: Ctx): Promise<void> {
  const s = ctx.resumo.sombra.nomes_do_dia
  if ((await controle(ctx.db, CT_NOMES_DIA)) === ctx.hoje.data) { s.feito = true; return }
  // Depois de uma falha só tenta de novo `NOMES_ESPERA_FALHA_MIN` depois: cada página de lista é 1 linha no Histórico do Monde.
  const falhaEm = Date.parse((await controle(ctx.db, CT_NOMES_FALHA_EM)) ?? '')
  if (!Number.isNaN(falhaEm) && ctx.agora().getTime() - falhaEm < NOMES_ESPERA_FALHA_MIN * 60_000) { s.em_espera = true; return }
  if (ctx.resumo.orcamento_esgotado || ctx.cliente.restaMs() <= RESERVA_SOMBRA_MS) return

  const marcarFalha = () => gravar(ctx.db, [{ chave: CT_NOMES_FALHA_EM, valor: ctx.agora().toISOString() }])
  let ok = false
  try {
    ok = await listarEGravarNomes(ctx)
  } catch (e) {
    // Orçamento esgotado não é falha da lista; o resto (API, banco) é.
    if (!(e instanceof OrcamentoEsgotado)) { try { await marcarFalha() } catch (e2) { erro(ctx, `nomes do dia: falha não registrada (${textoErro(e2)})`) } }
    throw e
  }
  if (!ok) await marcarFalha()
}

/** Lista, grava e marca o dia. `false` = falha já registrada em `erros` (o chamador guarda a hora); lança em erro de API/banco. */
async function listarEGravarNomes(ctx: Ctx): Promise<boolean> {
  const s = ctx.resumo.sombra.nomes_do_dia
  const contas = new Map<string, ItemNomeConta>()
  const centros = new Map<string, string>()
  let recebidosContas = 0
  let recebidosCentros = 0
  const rc = await percorrer(ctx, (c) => ctx.cliente.listarContasBancarias(c), {
    teto: TETO_PAGINAS_NOMES,
    aoPagina: async (data) => { for (const it of data) { recebidosContas++; const i = itemNomeContaBancaria(it); if (i) contas.set(i.id, i) } },
  })
  if (!rc.terminou) throw new ErroTetoPaginas('contas bancárias', TETO_PAGINAS_NOMES)
  const rk = await percorrer(ctx, (c) => ctx.cliente.listarCentrosCusto(c), {
    teto: TETO_PAGINAS_NOMES,
    aoPagina: async (data) => { for (const it of data) { recebidosCentros++; const i = itemNomeCentroCusto(it); if (i) centros.set(i.id, i.nome) } },
  })
  if (!rk.terminou) throw new ErroTetoPaginas('centros de custo', TETO_PAGINAS_NOMES)
  // Lista que veio com itens mas nenhum aproveitável = a forma da API mudou: marcar o dia esconderia o problema.
  s.descartados = recebidosContas - contas.size + (recebidosCentros - centros.size)
  if ((recebidosContas > 0 && contas.size === 0) || (recebidosCentros > 0 && centros.size === 0)) {
    erro(ctx, 'nomes do dia: lista sem nenhum item válido (id uuid + description) — o dia não foi marcado')
    return false
  }

  const nomes = novosNomes()
  for (const [id, i] of contas) nomes.conta_bancaria.set(id, i.nome)
  for (const [id, nome] of centros) nomes.centro_custo.set(id, nome)
  const gravados = await gravarNomes(ctx, nomes, new Map([...contas].map(([id, i]) => [id, i.extra] as const)))
  if ((contas.size > 0 && !gravados.has('conta_bancaria')) || (centros.size > 0 && !gravados.has('centro_custo'))) {
    erro(ctx, 'nomes do dia: gravação dos nomes falhou — o dia não foi marcado')
    return false
  }
  s.contas_bancarias = contas.size
  s.centros_custo = centros.size
  const rel = objeto(await rpc(ctx.db, 'monde_sb_nomes_operacao_relatorio'))
  s.operacoes = typeof rel?.recebidos === 'number' ? rel.recebidos : null
  await gravar(ctx.db, [{ chave: CT_NOMES_DIA, valor: ctx.hoje.data }])
  s.feito = true
  return true
}

/** Pendências {pessoa_id, conta_id}: só uuids; qualquer outra forma devolve null (formato inesperado). */
function lerPessoasPendentes(v: unknown): { pessoa_id: string; conta_id: string }[] | null {
  if (!Array.isArray(v)) return null
  const out: { pessoa_id: string; conta_id: string }[] = []
  for (const x of v) {
    const o = objeto(x)
    if (!o || typeof o.pessoa_id !== 'string' || typeof o.conta_id !== 'string' || !RE_UUID.test(o.pessoa_id) || !RE_UUID.test(o.conta_id)) return null
    out.push({ pessoa_id: o.pessoa_id, conta_id: o.conta_id })
  }
  return out
}

/**
 * j. Pessoas (≤ `PESSOAS_MAX`/tick): lê o detalhe da conta que cita a pessoa e grava como a fila grava (mesmo transform,
 * mesma RPC de upsert) + nomes. Nada entra em `conta_fila`: item que falha sozinho na validação vira `erro` da PESSOA.
 * Pessoa cujo nome não veio ⇒ `sem_nome` (só se o upsert dos nomes do lote deu certo, senão fica pendente); 404 ⇒ `nao_encontrado`.
 */
async function passoPessoas(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  if (ctx.resumo.orcamento_esgotado || cliente.restaMs() <= RESERVA_SOMBRA_MS) return
  const r = objeto(await rpc(ctx.db, 'monde_sb_pessoas_pendentes', { p_limite: PESSOAS_MAX }))
  const itens = lerPessoasPendentes(r?.itens)
  // `pendentes`/`travados` vêm NULL (com `ocupada: true`) enquanto a sombra é regenerada: fila vazia neste tick, não erro.
  const contagem = (v: unknown) => (typeof v === 'number' ? v : v === null ? null : undefined)
  if (!r || itens === null || contagem(r.pendentes) === undefined || contagem(r.travados) === undefined) {
    erro(ctx, 'pessoas: monde_sb_pessoas_pendentes devolveu formato inesperado')
    return
  }
  const s = ctx.resumo.sombra.pessoas
  s.pendentes = contagem(r.pendentes) ?? null
  s.travadas = contagem(r.travados) ?? null

  const porConta = new Map<string, string[]>()
  for (const { pessoa_id, conta_id } of itens.slice(0, PESSOAS_MAX)) {
    const k = conta_id.toLowerCase()
    porConta.set(k, [...(porConta.get(k) ?? []), pessoa_id.toLowerCase()])
  }
  const falhas: Record<string, string[]> = { sem_nome: [], nao_encontrado: [], erro: [] }
  const falhar = (contaId: string, motivo: 'nao_encontrado' | 'erro') => {
    const ps = porConta.get(contaId) ?? []
    falhas[motivo].push(...ps)
    if (motivo === 'erro') s.erros += ps.length; else s.nao_encontradas += ps.length
  }
  const comFalha = new Set<string>()
  let lote: ContaDetalhePayload[] = []
  let nomes = novosNomes()
  let lidoAntes: string | null = null
  let abortar = false

  const descarregar = async () => {
    if (lote.length === 0) { lidoAntes = null; return }
    const [l, n, t] = [lote, nomes, lidoAntes]
    lote = []; nomes = novosNomes(); lidoAntes = null
    try {
      await gravarLote(ctx, l, [], t, async (id) => { comFalha.add(id.toLowerCase()); falhar(id.toLowerCase(), 'erro') })
    } catch (e) {
      // Erro que não é de validação do item (CONFLITO, conexão…): as pessoas do lote ganham tentativa (`erro`) — senão as
      // mesmas leituras voltariam a cada tick sem nunca travar — e o passo encerra sem relançar para fora do tick.
      for (const c of l) {
        const contaId = c.id.toLowerCase()
        if (comFalha.has(contaId)) continue
        comFalha.add(contaId)
        falhar(contaId, 'erro')
      }
      erro(ctx, `pessoas: ${textoErro(e)}`)
      abortar = true
      return
    }
    const gravados = await gravarNomes(ctx, n)
    for (const c of l) {
      const contaId = c.id.toLowerCase()
      if (comFalha.has(contaId)) continue
      for (const p of porConta.get(contaId) ?? []) {
        if (n.pessoa.has(p)) { if (gravados.has('pessoa')) s.lidas++ } // nome que não gravou: continua pendente
        else { falhas.sem_nome.push(p); s.sem_nome++ }
      }
    }
  }

  try {
    for (const contaId of porConta.keys()) {
      if (abortar || cliente.restaMs() <= RESERVA_SOMBRA_MS) break
      if (lidoAntes === null) lidoAntes = ctx.agora().toISOString()
      let corpo: Record<string, unknown> | null
      try {
        corpo = await cliente.detalheConta(contaId)
      } catch (e) {
        if (!erroDoItem(e)) throw e
        falhar(contaId, 'erro')
        continue
      }
      if (corpo === null) { falhar(contaId, 'nao_encontrado'); continue }
      try {
        lote.push(transformarDetalheConta(corpo))
        nomesDoDetalheConta(corpo, nomes)
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        falhar(contaId, 'erro')
        continue
      }
      if (lote.length >= FILA_LOTE) await descarregar()
    }
    await descarregar()
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      try { await descarregar() } catch (e2) { erro(ctx, `pessoas: ${textoErro(e2)}`) }
    }
    try { await marcarPendencias(ctx, 'pessoa_nome', falhas) } catch (e3) { erro(ctx, `pessoas: falhas não marcadas (${textoErro(e3)})`) }
    throw e
  }
  await marcarPendencias(ctx, 'pessoa_nome', falhas)
}

interface ItemVendaOperacao { sale_id: string; venda_numero: string; operacao_id: string | null }

/**
 * Item de `monde_sb_vendas_operacao_upsert` a partir do detalhe da venda: número (texto não vazio) e id da operação do
 * corpo CRU (`{id, name}` ou o id puro; ausente/null/`{id: null}` = venda sem operação ⇒ `operacao_id` null, que é dado).
 * O nome (se vier) vai para `nomes.operacao`. Forma inesperada = `ErroContas` (erro DESTA venda; a mensagem nunca cita valor).
 */
function itemVendaOperacao(saleId: string, numero: unknown, raw: unknown, nomes: NomesAcumulados): ItemVendaOperacao {
  const venda_numero = typeof numero === 'string' ? numero.trim() : ''
  if (venda_numero === '') throw new ErroContas('FORMATO_INVALIDO', 'detalhe da venda: sale_number ausente [sale_number]')
  const corpo = objeto(raw)
  if (!corpo) throw new ErroContas('FORMATO_INVALIDO', 'detalhe da venda fora da forma esperada [(raiz)]')
  const op = corpo.operation
  const ref = objeto(op)
  let id = ref ? ref.id : op
  // Chave antiga `operation_id` (id puro): o mesmo fallback do SQL da 0322, com a mesma validação de uuid.
  if (id === null || id === undefined) id = corpo.operation_id
  if (id === null || id === undefined) return { sale_id: saleId, venda_numero, operacao_id: null }
  if (typeof id !== 'string' || !RE_UUID.test(id)) throw new ErroContas('FORMATO_INVALIDO', 'detalhe da venda: operation fora da forma esperada [operation]')
  const operacao_id = id.toLowerCase()
  if (ref && ref.id === id && typeof ref.name === 'string' && ref.name.trim() !== '') nomes.operacao.set(operacao_id, ref.name.trim())
  return { sale_id: saleId, venda_numero, operacao_id }
}

/** Fila de vendas ausentes {sale_id}: só uuids; qualquer outra forma devolve null (formato inesperado). */
function lerVendasAusentes(v: unknown): string[] | null {
  if (!Array.isArray(v)) return null
  const out: string[] = []
  for (const x of v) {
    const id = objeto(x)?.sale_id
    if (typeof id !== 'string' || !RE_UUID.test(id)) return null
    out.push(id)
  }
  return out
}

/**
 * j'. Vendas ausentes (≤ `VENDAS_AUSENTES_MAX`/tick): para cada venda que as contas citam e o espelho de vendas não tem, GET
 * do detalhe → `{sale_id, venda_numero, operacao_id}` em `monde_sb_vendas_operacao_upsert` (+ nome da operação em
 * `monde_sb_nomes_upsert`). 404 ⇒ `nao_encontrado`; erro do item (corpo fora da forma, 4xx persistente, recusa do banco) ⇒
 * `erro`. Venda lida neste tick ou foi gravada ou ganhou tentativa — a mesma garantia do passo de movimentos.
 */
async function passoVendasAusentes(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  if (ctx.resumo.orcamento_esgotado || cliente.restaMs() <= RESERVA_SOMBRA_MS) return
  const r = objeto(await rpc(ctx.db, 'monde_sb_vendas_ausentes_pendentes', { p_limite: VENDAS_AUSENTES_MAX }))
  const lista = lerVendasAusentes(r?.itens)
  // `pendentes`/`travados` NULL (fila vazia, banco ocupado) é tolerado como no passo de pessoas; outra forma não.
  const contagem = (v: unknown) => (typeof v === 'number' ? v : v === null ? null : undefined)
  if (!r || lista === null || contagem(r.pendentes) === undefined || contagem(r.travados) === undefined) {
    erro(ctx, 'vendas ausentes: monde_sb_vendas_ausentes_pendentes devolveu formato inesperado')
    return
  }
  const s = ctx.resumo.sombra.vendas
  s.pendentes = contagem(r.pendentes) ?? null
  s.travadas = contagem(r.travados) ?? null

  const falhas: Record<string, string[]> = { nao_encontrado: [], erro: [] }
  let lote: ItemVendaOperacao[] = []
  let nomes = novosNomes()
  let abortar = false
  const gravarVendas = (itens: ItemVendaOperacao[]) => rpc(ctx.db, 'monde_sb_vendas_operacao_upsert', { p_itens: itens })
  const gravada = (itens: ItemVendaOperacao[]) => {
    s.lidas += itens.length
    s.sem_operacao += itens.filter((i) => i.operacao_id === null).length
  }
  const falharVendas = (ids: string[], e: unknown) => {
    falhas.erro.push(...ids); s.erros += ids.length
    erro(ctx, `vendas ausentes: ${textoErro(e)}`)
  }
  /**
   * Grava o lote. NUNCA lança: venda lida neste tick ou foi gravada ou ganhou tentativa (`erro`). Lote recusado pela
   * validação do banco ⇒ item a item (só quem falha sozinho é `erro`); erro que não é de validação (CONFLITO, conexão) ⇒
   * `erro` para o que não foi gravado e o passo encerra.
   */
  const descarregar = async () => {
    if (lote.length === 0) return
    const [todas, n] = [lote, nomes]
    lote = []; nomes = novosNomes()
    // Nomes ANTES das vendas: venda gravada sai da fila; se o nome falhasse depois, ela nunca mais seria relida. Venda
    // cujo nome não foi gravado NÃO é gravada e ganha tentativa (`erro`): volta depois da espera.
    const nomesGravados = await gravarNomes(ctx, n) // nunca lança
    const semNome = n.operacao.size > 0 && !nomesGravados.has('operacao')
      ? todas.filter((i) => i.operacao_id !== null && n.operacao.has(i.operacao_id)) : []
    if (semNome.length > 0) {
      falharVendas(semNome.map((i) => i.sale_id), new Error('nome da operação não gravado'))
    }
    const l = todas.filter((i) => !semNome.includes(i))
    if (l.length === 0) return
    try {
      await gravarVendas(l)
      gravada(l)
    } catch (e) {
      if (!ehValidacaoDeItem(e)) { falharVendas(l.map((i) => i.sale_id), e); abortar = true; return }
      for (let i = 0; i < l.length; i++) {
        try {
          await gravarVendas([l[i]])
          gravada([l[i]])
        } catch (e2) {
          if (ehValidacaoDeItem(e2)) { falharVendas([l[i].sale_id], e2); continue }
          falharVendas(l.slice(i).map((x) => x.sale_id), e2); abortar = true
          break
        }
      }
    }
  }
  try {
    for (const id of new Set(lista.slice(0, VENDAS_AUSENTES_MAX))) {
      if (abortar || cliente.restaMs() <= RESERVA_SOMBRA_MS) break // o que sobrou fica para o próximo tick (não é "orçamento esgotado")
      let detalhe: Awaited<ReturnType<ClienteMonde['detalheVenda']>>
      try {
        detalhe = await cliente.detalheVenda(id)
      } catch (e) {
        if (e instanceof ErroMonde && e.status === 404) { falhas.nao_encontrado.push(id); s.nao_encontradas++; continue }
        if (!erroDoItem(e)) throw e
        falhas.erro.push(id); s.erros++
        continue
      }
      const nomesItem = novosNomes()
      try {
        lote.push(itemVendaOperacao(id, detalhe.detalhe.sale_number, detalhe.raw, nomesItem))
        nomes.operacao = new Map([...nomes.operacao, ...nomesItem.operacao])
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        falhas.erro.push(id); s.erros++
        continue
      }
      if (lote.length >= SOLTOS_LOTE) await descarregar()
    }
    await descarregar()
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      try { await descarregar() } catch (e2) { erro(ctx, `vendas ausentes: ${textoErro(e2)}`) }
    }
    try { await marcarPendencias(ctx, 'venda_operacao', falhas) } catch (e3) { erro(ctx, `vendas ausentes: falhas não marcadas (${textoErro(e3)})`) }
    throw e
  }
  await marcarPendencias(ctx, 'venda_operacao', falhas)
}

/** k. Detalhe dos movimentos ligados a conta (≤ `MOVIMENTOS_SOMBRA_MAX`/tick, com o saldo que sobrar): conta bancária + nomes. */
async function passoMovimentosSombra(ctx: Ctx): Promise<void> {
  const { cliente } = ctx
  if (ctx.resumo.orcamento_esgotado || cliente.restaMs() <= RESERVA_SOMBRA_MS) return
  const r = objeto(await rpc(ctx.db, 'monde_sb_movimentos_pendentes', { p_limite: MOVIMENTOS_SOMBRA_MAX }))
  const brutos: unknown = r?.itens
  const ids: unknown[] | null = Array.isArray(brutos) ? brutos.map((x: unknown) => objeto(x)?.id) : null
  const lista = ids !== null && ids.every((x): x is string => typeof x === 'string' && RE_UUID.test(x)) ? (ids as string[]) : null
  if (!r || lista === null || typeof r.pendentes !== 'number' || typeof r.travados !== 'number') {
    erro(ctx, 'movimentos da sombra: monde_sb_movimentos_pendentes devolveu formato inesperado')
    return
  }
  const s = ctx.resumo.sombra.movimentos
  s.pendentes = r.pendentes
  s.travados = r.travados

  const falhas: Record<string, string[]> = { nao_encontrado: [], erro: [] }
  let lote: ReturnType<typeof transformarMovimentacaoDetalhe>[] = []
  let nomes = novosNomes()
  let abortar = false
  const gravarMov = (itens: typeof lote) => rpc(ctx.db, 'monde_ct_movimentacoes_upsert', { p_itens: itens })
  const falharMov = (ids: string[], e: unknown) => {
    falhas.erro.push(...ids); s.erros += ids.length
    erro(ctx, `movimentos da sombra: ${textoErro(e)}`)
  }
  /**
   * Grava o lote. NUNCA lança: movimento lido neste tick ou foi gravado ou ganhou tentativa (`erro`) — senão voltaria
   * a cada tick sem nunca travar. Lote recusado pela validação do banco ⇒ item a item (só quem falha sozinho é `erro`);
   * erro que não é de validação (CONFLITO, conexão) ⇒ `erro` para todo o lote e o passo encerra.
   */
  const descarregar = async () => {
    if (lote.length === 0) return
    const [l, n] = [lote, nomes]
    lote = []; nomes = novosNomes()
    let gravados = l.length
    try {
      await gravarMov(l)
    } catch (e) {
      if (!ehValidacaoDeItem(e)) { falharMov(l.map((m) => m.id), e); abortar = true; return }
      gravados = 0
      for (let i = 0; i < l.length; i++) {
        try {
          await gravarMov([l[i]])
          gravados++
        } catch (e2) {
          if (ehValidacaoDeItem(e2)) { falharMov([l[i].id], e2); continue }
          falharMov(l.slice(i).map((m) => m.id), e2); abortar = true
          break
        }
      }
    }
    s.lidos += gravados
    ctx.resumo.movimentos += gravados
    await gravarNomes(ctx, n)
  }
  try {
    for (const id of lista.slice(0, MOVIMENTOS_SOMBRA_MAX)) {
      if (abortar || cliente.restaMs() <= RESERVA_SOMBRA_MS) break // o que sobrou fica para o próximo tick (não é "orçamento esgotado")
      let corpo: Record<string, unknown> | null
      try {
        corpo = await cliente.detalheMovimentacao(id)
      } catch (e) {
        if (!erroDoItem(e)) throw e
        falhas.erro.push(id); s.erros++
        continue
      }
      if (corpo === null) { falhas.nao_encontrado.push(id); s.nao_encontrados++; continue }
      try {
        lote.push(transformarMovimentacaoDetalhe(corpo))
        nomesDoDetalheMovimento(corpo, nomes)
      } catch (e) {
        if (!(e instanceof ErroContas)) throw e
        falhas.erro.push(id); s.erros++
        continue
      }
      if (lote.length >= SOLTOS_LOTE) await descarregar()
    }
    await descarregar()
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) {
      try { await descarregar() } catch (e2) { erro(ctx, `movimentos da sombra: ${textoErro(e2)}`) }
    }
    try { await marcarPendencias(ctx, 'movimento_detalhe', falhas) } catch (e3) { erro(ctx, `movimentos da sombra: falhas não marcadas (${textoErro(e3)})`) }
    throw e
  }
  await marcarPendencias(ctx, 'movimento_detalhe', falhas)
}

// ── h. poda ────────────────────────────────────────────────────────────────────────────────────
async function passoPoda(ctx: Ctx): Promise<void> {
  if ((await controle(ctx.db, CT_PODA_DIA)) === ctx.hoje.data) return
  await rpc(ctx.db, 'monde_ct_podar')
  await gravar(ctx.db, [{ chave: CT_PODA_DIA, valor: ctx.hoje.data }])
  ctx.resumo.podou = true
}

/** Um tick. NUNCA lança: tudo vira `resumo.erros` (a rota registra a execução). */
export async function executarCargaContas(op: OpcoesCargaContas): Promise<ResumoCargaContas> {
  const agora = op.agora ?? (() => new Date())
  const resumo = novoResumo()
  const ctx: Ctx = { op, db: op.db, cliente: op.cliente, agora, hoje: brasilia(agora()), resumo }

  try {
    await passo(ctx, 'categorias', () => passoCategorias(ctx))
    await passo(ctx, 'descoberta', () => passoDescoberta(ctx))
    await passo(ctx, 'movimentos de hoje', () => passoMovimentosHoje(ctx))
    await passo(ctx, 'pedido de movimentos', () => passoPedidoMovimentos(ctx))
    await passo(ctx, 'varredura', () => passoVarredura(ctx))
    await passo(ctx, 'histórico', () => passoHistorico(ctx))
    await passo(ctx, 'referências', () => passoReferencias(ctx))
    await passo(ctx, 'fila', () => passoFila(ctx))
    await passo(ctx, 'movimentos soltos', () => passoSoltos(ctx))
    // Sombra das bases financeiras (v6.6.3): só com o orçamento que sobrou; nunca antes da fila nem dos soltos.
    await passo(ctx, 'nomes do dia', () => passoNomesDoDia(ctx))
    await passo(ctx, 'pessoas', () => passoPessoas(ctx))
    await passo(ctx, 'vendas ausentes', () => passoVendasAusentes(ctx))
    await passo(ctx, 'movimentos da sombra', () => passoMovimentosSombra(ctx))
  } catch (e) {
    // Esgotar o orçamento NÃO é erro: o que faltou fica para o próximo tick (cursores já gravados).
    if (e instanceof OrcamentoEsgotado) resumo.orcamento_esgotado = true
    else erro(ctx, `API: ${textoErro(e)}`)
  }
  // A poda só fala com o banco: roda mesmo com o orçamento da API esgotado.
  await passo(ctx, 'poda', () => passoPoda(ctx)).catch((e) => erro(ctx, `poda: ${textoErro(e)}`))
  op.onLog?.(
    `contas: ${resumo.paginas_lista} pág. de lista, ${resumo.contas} conta(s) listadas, ${resumo.detalhes} detalhe(s), ` +
    `${resumo.excluidas} excluída(s), ${resumo.movimentos} movimento(s), ` +
    `referências: ${resumo.referencias.contas} conta(s), ${resumo.referencias.movimentos} movimento(s), ` +
    `${resumo.referencias.movimentos_404} 404, ausentes ${resumo.referencias.ausentes_contas ?? '?'}/${resumo.referencias.ausentes_movimentos ?? '?'}, ` +
    `sombra: nomes ${TIPOS_NOME.map((t) => `${t}=${resumo.sombra.nomes[t]}`).join(' ')} (${Object.values(resumo.sombra.erros_nome).reduce((a, b) => a + b, 0)} falha(s) de nome), ` +
    `pessoas ${resumo.sombra.pessoas.lidas}/${resumo.sombra.pessoas.sem_nome} sem nome, ` +
    `vendas ${resumo.sombra.vendas.lidas}/${resumo.sombra.vendas.sem_operacao} sem operação, movimentos ${resumo.sombra.movimentos.lidos}, ` +
    `${resumo.erros.length} erro(s)` +
    (resumo.orcamento_esgotado ? ' — orçamento esgotado (o resto fica para o próximo tick)' : ''),
  )
  return resumo
}
