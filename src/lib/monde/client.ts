import 'server-only'
import { z } from 'zod'
import {
  zPaginaVendas, zVendaDetalhe, zPessoa, zProdutoCatalogoDetalhe, zPaginaCatalogo, zCamposPersonalizados, zReembolsoDetalhe,
  zCidadeMonde,
  type PaginaVendas, type VendaDetalhe, type Pessoa, type CidadeMonde,
} from './schemas'

// Cliente HTTP da API OFICIAL do Monde, versão 3 (v6.2.0). SERVER-ONLY: a chave nunca pode chegar ao
// bundle do cliente (`import 'server-only'` falha o build se vazar). Até a v6.1.x o Janus lia a
// `monde-data`, uma intermediária do TTARS desligada em 02/10/2026 (HTTP 410 em toda chamada).
//
// Regras da v3 que moram AQUI (manual https://ttars.vercel.app/api-do-monde.html + sonda de 05/10):
//   • Auth: `Authorization: Basic <MONDE_V3_API_KEY>` — o segredo JÁ vem em base64; recodificar quebra.
//     `Content-Type: application/json` é obrigatório (sem ele o Monde recusa).
//   • Ritmo: no máximo UMA chamada a cada 1,3 s. Rajadas de 2–4/s levaram 429 nos testes do manual;
//     a 1,3 s, 80 chamadas seguidas em 05/10 não levaram nenhum. 429 ⇒ espera e repete.
//   • Lista: `size` até 50, paginação por CURSOR (`next_cursor` → `?cursor=`; medido: keyset, imune a
//     venda nova entrando no topo durante a varredura). Venda cancelada só vem pedindo os três status.
//
// O cliente também carrega o ORÇAMENTO de tempo da invocação: a rota tem `maxDuration=300` e, a uma
// chamada por 1,3 s, cabem ~180 chamadas. Antes de cada chamada o orçamento é checado; esgotado,
// lança `OrcamentoEsgotado`, que o chamador trata como "parar aqui e continuar no próximo tick" —
// nunca como falha.

export const BASE_URL_V3 = 'https://web.monde.com.br/api/v3'
/** Intervalo mínimo entre duas chamadas (ms). */
export const INTERVALO_MS = 1300
/** Tamanho de página máximo da v3 (pedir mais devolve 50 sem avisar). */
export const TAMANHO_PAGINA = 50
/**
 * Status pedidos na lista. ⚠️ Invariante de segurança da CURA: sem `canceled` a venda cancelada some
 * da lista, sai de `espelhaveis_ids` e a cura a REMOVE do espelho (havia 23 no espelho em 05/10).
 */
export const STATUS_LISTA = 'opened,closed,canceled'

/**
 * Status e situação de produto do RELATÓRIO `sales_by_products` (v6.6.0). Filtros SEMPRE explícitos: o
 * padrão da API já é este par, mas um padrão que mude sem aviso alteraria a base paralela em silêncio —
 * e o upload (contra o qual ela é conferida) exporta exatamente "ativos de vendas abertas/fechadas".
 */
export const STATUS_RELATORIO_VENDAS = 'opened,closed'
export const STATUS_PRODUTO_RELATORIO = 'active'
/**
 * v6.6.4 (Demonstrativo): o MESMO relatório, mas só vendas FECHADAS e com os produtos CANCELADOS junto — o
 * Demonstrativo do Monde reconhece o que foi cancelado depois de faturado. Constantes próprias: o espelho da
 * v6.6.0 (acima) fica intacto.
 */
export const STATUS_RELATORIO_DEMONSTRATIVO = 'closed'
export const STATUS_PRODUTO_DEMONSTRATIVO = 'active,canceled'

const RE_DATA = /^\d{4}-\d{2}-\d{2}$/
const RE_DATA_HORA = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/

const TIMEOUT_MS = 20_000
const MAX_TENTATIVAS_429 = 4
const ESPERA_429_MS = 5_000
const MAX_TENTATIVAS_REDE = 3

/** Orçamento esgotado: o chamador para de pedir e deixa o resto para a próxima invocação. */
export class OrcamentoEsgotado extends Error {
  constructor() {
    super('orçamento de tempo da invocação esgotado')
    this.name = 'OrcamentoEsgotado'
  }
}

/** Erro HTTP da API, com o status para o chamador decidir (404 de pessoa vira "sem nome"). */
export class ErroMonde extends Error {
  constructor(readonly status: number, contexto: string, mensagem?: string) {
    super(mensagem ?? `[monde:${contexto}] HTTP ${status} ao chamar a API Monde v3.`)
    this.name = 'ErroMonde'
  }
}

/**
 * Falha de INFRAESTRUTURA depois das repetições (429 persistente, 5xx, rede/timeout; `status` 0 = rede).
 * Não diz nada sobre a venda: o chamador para o tick em vez de marcar a venda como `erro` — marcar
 * zeraria o `lido_hash` de vendas corretas e bloquearia a cura por causa de um soluço da API
 * (MÉDIO do revisor, v6.2.0).
 */
export class ErroTransitorio extends ErroMonde {
  constructor(status: number, contexto: string, mensagem?: string) {
    super(status, contexto, mensagem)
    this.name = 'ErroTransitorio'
  }
}

/**
 * Corpo da resposta fora da forma esperada (validação Zod do envelope). Não é falha HTTP nem de infraestrutura:
 * o chamador que lê UM recurso por id pode tratá-lo como falha daquele recurso (v6.6.2). A mensagem é a de sempre.
 */
export class ErroFormato extends Error {
  constructor(mensagem: string) {
    super(mensagem)
    this.name = 'ErroFormato'
  }
}

/** Relógio de ritmo da API (instante da última chamada) que vários clientes da MESMA invocação podem compartilhar. */
export interface RitmoCompartilhado { ultima: number }

export interface OpcoesCliente {
  /** v6.6.4: ritmo compartilhado entre clientes com prazos diferentes. Default: um ritmo próprio. */
  ritmo?: RitmoCompartilhado
  /** Instante (epoch ms) a partir do qual nenhuma chamada nova começa. Default: sem limite. */
  prazo?: number
  intervaloMs?: number
  /** Injeção para teste. Default: `fetch` global. */
  fetchImpl?: typeof fetch
  /** Injeção para teste. Default: relógio real. */
  agora?: () => number
  dormir?: (ms: number) => Promise<void>
}

export interface ClienteMonde {
  listarVendas(cursor: string | null): Promise<PaginaVendas>
  /** v6.6.0: página de `/sales?updated_since=` (vendas alteradas; `desde` em Brasília, `AAAA-MM-DDTHH:MM:SS`). */
  listarAlteradasDesde(desde: string, cursor: string | null): Promise<PaginaVendas>
  /** v6.6.0: página de `/reports/sales_by_products` por data da venda (`de`/`ate` = `AAAA-MM-DD`, inclusivos). */
  relatorioVendasPorProduto(de: string, ate: string, cursor: string | null): Promise<PaginaRelatorioVendas>
  /** v6.6.4: o mesmo relatório com os status do Demonstrativo (vendas fechadas; produtos ativos E cancelados). */
  relatorioVendasDemonstrativo(de: string, ate: string, cursor: string | null): Promise<PaginaRelatorioVendas>
  /** v6.6.4: página de `/refunds` (sem filtro incremental; a passada completa é dividida entre os ticks). */
  reembolsos(cursor: string | null): Promise<PaginaLista>
  /** v6.6.5: `/refunds/{id}` (item solto, sem envelope); `null` em 404 (reembolso excluído). Itens validados no transform. */
  reembolso(id: string): Promise<Record<string, unknown> | null>
  /** v6.6.5: página de `/people` (passada diária de Pessoas; sem filtro). Itens validados na carga (`pessoas/carga.ts`). */
  listarPessoas(cursor: string | null): Promise<PaginaLista>
  /** v6.6.5: `/people/{id}` (item solto); `null` em 404 (pessoa excluída). Item validado na carga. */
  pessoaPorId(id: string): Promise<Record<string, unknown> | null>
  /** v6.6.5: `/cities/{id}`; `null` em 404. */
  cidade(id: string): Promise<CidadeMonde | null>
  detalheVenda(id: string): Promise<{ detalhe: VendaDetalhe; raw: unknown }>
  /** `null` quando o Monde não tem a pessoa (404). */
  pessoa(id: string): Promise<Pessoa | null>
  /** Nome do produto do catálogo; `null` em 404. */
  produto(id: string): Promise<{ id: string; nome: string | null; kind: string | null } | null>
  listarCatalogo(cursor: string | null): Promise<z.infer<typeof zPaginaCatalogo>>
  camposPersonalizados(): Promise<z.infer<typeof zCamposPersonalizados>>
  // ── v6.6.2: espelho de contas (ADR-0187) ──
  /** Página de `/bills` (cada PÁGINA gera 1 linha de exportação no Histórico do Monde). */
  listarContas(filtro: FiltroContas, cursor: string | null): Promise<PaginaLista>
  /** Detalhe de `/bills/{id}` (não gera exportação); `null` em 404 (conta excluída). Itens validados no transform. */
  detalheConta(id: string): Promise<Record<string, unknown> | null>
  /** Página de `/account_movements` por `movement_date` (`de`/`ate` = `AAAA-MM-DD`, inclusivos). */
  listarMovimentacoes(de: string, ate: string, cursor: string | null): Promise<PaginaLista>
  /** Detalhe de `/account_movements/{id}`; `null` em 404. */
  detalheMovimentacao(id: string): Promise<Record<string, unknown> | null>
  /** Página de `/categories` (não gera exportação). */
  listarCategorias(cursor: string | null): Promise<PaginaLista>
  /** Página de `/logs?resource_id=` (não gera exportação). */
  logsDoRegistro(resourceId: string, cursor: string | null): Promise<PaginaLista>
  // ── v6.6.3: nomes da sombra das bases financeiras (cada página gera 1 linha no Histórico do Monde) ──
  /** Página de `/accounts`. Os itens voltam PROJETADOS em `{id, description, kind, active}`: agência, número e pix nunca saem do cliente. */
  listarContasBancarias(cursor: string | null): Promise<PaginaLista>
  /** Página de `/cost_centers`, itens projetados em `{id, description}`. */
  listarCentrosCusto(cursor: string | null): Promise<PaginaLista>
  /** Páginas de LISTA (`/bills`, `/account_movements`, `/accounts`, `/cost_centers`) pedidas — o que cria linha no Histórico do Monde. */
  readonly paginasLista: number
  /** Chamadas HTTP feitas (inclui repetições por 429) e quantos 429 vieram. */
  readonly metricas: { chamadas: number; c429: number }
  /** Milissegundos que ainda restam no orçamento (Infinity sem prazo). */
  restaMs(): number
}

/** Chave da API. Ausência é erro de OPERAÇÃO (config faltando), não de dado — lança cedo. */
function chaveV3(): string {
  const key = process.env.MONDE_V3_API_KEY?.trim()
  if (!key) throw new Error('MONDE_V3_API_KEY ausente — configure o ambiente da integração Monde (.env / Vercel).')
  return key
}

/** Query string da lista. Montada à mão para a vírgula dos status ir literal (como o manual mostra). */
export function queryListaVendas(cursor: string | null): string {
  const base = `size=${TAMANHO_PAGINA}&status=${STATUS_LISTA}`
  return cursor ? `${base}&cursor=${encodeURIComponent(cursor)}` : `${base}&page=1`
}

/**
 * Query de `/sales?updated_since=` (v6.6.0): vendas ALTERADAS desde um instante, com os três status
 * (a venda cancelada tem de aparecer — é alteração). `desde` é relógio de parede de BRASÍLIA, sem fuso
 * (`AAAA-MM-DDTHH:MM:SS`); o formato é validado antes de ser interpolado na URL.
 */
export function queryAlteradasDesde(desde: string, cursor: string | null): string {
  if (!RE_DATA_HORA.test(desde)) throw new Error(`[monde:sales] updated_since inválido: "${desde}" (esperado AAAA-MM-DDTHH:MM:SS).`)
  const base = `updated_since=${desde}&status=${STATUS_LISTA}&size=${TAMANHO_PAGINA}`
  return cursor ? `${base}&cursor=${encodeURIComponent(cursor)}` : `${base}&page=1`
}

/**
 * Query de `/reports/sales_by_products` (v6.6.0): vendas por data da VENDA, `de`/`ate` inclusivos
 * (`AAAA-MM-DD`). Os filtros viajam também nas páginas com cursor.
 */
export function queryRelatorioVendasPorProduto(de: string, ate: string, cursor: string | null): string {
  if (!RE_DATA.test(de) || !RE_DATA.test(ate)) {
    throw new Error(`[monde:sales_by_products] intervalo inválido: "${de}" a "${ate}" (esperado AAAA-MM-DD).`)
  }
  const base = `date_field=sale_date&date_from=${de}&date_to=${ate}` +
    `&status=${STATUS_RELATORIO_VENDAS}&product_status=${STATUS_PRODUTO_RELATORIO}&size=${TAMANHO_PAGINA}`
  return cursor ? `${base}&cursor=${encodeURIComponent(cursor)}` : `${base}&page=1`
}

/** Query do relatório para o Demonstrativo (v6.6.4): mesma forma da de Vendas por produto, só os status mudam. */
export function queryRelatorioVendasDemonstrativo(de: string, ate: string, cursor: string | null): string {
  if (!RE_DATA.test(de) || !RE_DATA.test(ate)) {
    throw new Error(`[monde:sales_by_products] intervalo inválido: "${de}" a "${ate}" (esperado AAAA-MM-DD).`)
  }
  const base = `date_field=sale_date&date_from=${de}&date_to=${ate}` +
    `&status=${STATUS_RELATORIO_DEMONSTRATIVO}&product_status=${STATUS_PRODUTO_DEMONSTRATIVO}&size=${TAMANHO_PAGINA}`
  return cursor ? `${base}&cursor=${encodeURIComponent(cursor)}` : `${base}&page=1`
}

/**
 * Query de `/refunds` (v6.6.4). A lista NÃO tem filtro (sondagem M2): só `size` + paginação — `page=1` na 1ª
 * página, `cursor` nas demais.
 */
export function queryReembolsos(cursor: string | null): string {
  return cursor ? `size=${TAMANHO_PAGINA}&cursor=${encodeURIComponent(cursor)}` : `size=${TAMANHO_PAGINA}&page=1`
}

/**
 * Query de `/people` (v6.6.5). Tamanho é `size` (NÃO `page[size]`, que dá 400); `page=1` na 1ª página, `cursor` nas demais.
 * ⚠️ O cursor é o NOME da pessoa em base64: nunca vai a log, erro ou resumo.
 */
export function queryPessoas(cursor: string | null): string {
  return cursor ? `size=${TAMANHO_PAGINA}&cursor=${encodeURIComponent(cursor)}` : `size=${TAMANHO_PAGINA}&page=1`
}

/** Envelope da página do relatório. As linhas são validadas uma a uma no transform (`vendas-produto/transform.ts`). */
const zPaginaRelatorioVendas = z.object({
  data: z.array(z.record(z.string(), z.unknown())),
  pagination: z.object({
    has_next_page: z.boolean(),
    next_cursor: z.string().nullable().optional(),
  }).passthrough(),
}).passthrough()
export type PaginaRelatorioVendas = z.infer<typeof zPaginaRelatorioVendas>

// ── v6.6.2: contas, movimentações, categorias e logs ─────────────────────────────────────────
const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
export const STATUS_CONTAS = ['open', 'overdue', 'settled', 'canceled'] as const
export type StatusConta = (typeof STATUS_CONTAS)[number]
export type CampoDataConta = 'issue_date' | 'due_date' | 'settlement_date'

export interface FiltroContas {
  /** Número exato da conta (texto, ex.: `900001-2`); validado e codificado na URL. */
  number?: string
  /** Status pedidos (a API só traz o padrão sem eles; cancelada exige `canceled`). */
  status?: readonly StatusConta[]
  dateField?: CampoDataConta
  dateFrom?: string
  dateTo?: string
  transactionKind?: 'credit' | 'debit'
}

function paginaQuery(base: string[], cursor: string | null): string {
  const partes = [...base, `size=${TAMANHO_PAGINA}`]
  if (cursor) partes.push(`cursor=${encodeURIComponent(cursor)}`)
  return partes.join('&')
}

/**
 * Query de `/bills` (lista). Tudo que entra na URL é validado (datas `AAAA-MM-DD`, status da lista fechada).
 * Os filtros viajam também nas páginas com cursor. Sem `page=1` (a sonda de 04/12 pagina só por cursor).
 */
export function queryListaContas(filtro: FiltroContas, cursor: string | null): string {
  const partes: string[] = []
  if (filtro.number !== undefined) {
    if (!/^[0-9A-Za-z._/-]{1,60}$/.test(filtro.number)) throw new Error('[monde:bills] number inválido (1–60 caracteres alfanuméricos, . _ / -).')
    partes.push(`number=${encodeURIComponent(filtro.number)}`)
  }
  if (filtro.status && filtro.status.length > 0) {
    for (const s of filtro.status) {
      if (!(STATUS_CONTAS as readonly string[]).includes(s)) throw new Error(`[monde:bills] status inválido: "${s}".`)
    }
    partes.push(`status=${filtro.status.join(',')}`)
  }
  if (filtro.transactionKind) {
    if (filtro.transactionKind !== 'credit' && filtro.transactionKind !== 'debit') {
      throw new Error(`[monde:bills] transaction_kind inválido: "${String(filtro.transactionKind)}".`)
    }
    partes.push(`transaction_kind=${filtro.transactionKind}`)
  }
  if (filtro.dateField || filtro.dateFrom || filtro.dateTo) {
    const { dateField, dateFrom, dateTo } = filtro
    if (!dateField || !['issue_date', 'due_date', 'settlement_date'].includes(dateField)) {
      throw new Error(`[monde:bills] date_field inválido: "${String(dateField)}".`)
    }
    if (!dateFrom || !dateTo || !RE_DATA.test(dateFrom) || !RE_DATA.test(dateTo)) {
      throw new Error(`[monde:bills] intervalo inválido: "${String(dateFrom)}" a "${String(dateTo)}" (esperado AAAA-MM-DD).`)
    }
    partes.push(`date_field=${dateField}`, `date_from=${dateFrom}`, `date_to=${dateTo}`)
  }
  return paginaQuery(partes, cursor)
}

/** Query de `/account_movements` por `movement_date` (`de`/`ate` inclusivos). */
export function queryMovimentacoes(de: string, ate: string, cursor: string | null): string {
  if (!RE_DATA.test(de) || !RE_DATA.test(ate)) {
    throw new Error(`[monde:account_movements] intervalo inválido: "${de}" a "${ate}" (esperado AAAA-MM-DD).`)
  }
  return paginaQuery(['date_field=movement_date', `date_from=${de}`, `date_to=${ate}`], cursor)
}

export function queryCategorias(cursor: string | null): string {
  return paginaQuery([], cursor)
}

export function queryContasBancarias(cursor: string | null): string {
  return paginaQuery([], cursor)
}

export function queryCentrosCusto(cursor: string | null): string {
  return paginaQuery([], cursor)
}

/** Campos de `/accounts` que o Janus lê (NUNCA agência, número da conta nem pix) e de `/cost_centers`. */
export const CAMPOS_CONTA_BANCARIA = ['id', 'description', 'kind', 'active'] as const
export const CAMPOS_CENTRO_CUSTO = ['id', 'description'] as const

/** Mantém SÓ os campos permitidos de cada item da página (o resto do corpo é descartado já no cliente). */
function projetarPagina(pagina: z.infer<typeof zPaginaLista>, campos: readonly string[]): z.infer<typeof zPaginaLista> {
  return {
    ...pagina,
    data: pagina.data.map((item) => Object.fromEntries(campos.filter((c) => c in item).map((c) => [c, item[c]]))),
  }
}

/** Query de `/logs` de UM registro. O id é validado como uuid antes de entrar na URL. */
export function queryLogsRecurso(resourceId: string, cursor: string | null): string {
  if (!RE_UUID.test(resourceId)) throw new Error('[monde:logs] resource_id inválido (esperado uuid).')
  return paginaQuery([`resource_id=${resourceId}`], cursor)
}

/** Caminho de um recurso por id (validado como uuid). */
function caminhoPorId(base: string, id: string, contexto: string): string {
  if (!RE_UUID.test(id)) throw new Error(`[monde:${contexto}] id inválido (esperado uuid).`)
  return `${base}/${id}`
}

/** Envelope de uma lista da v3. Os itens são validados um a um no transform (`contas/transform.ts`). */
const zPaginaLista = z.object({
  data: z.array(z.record(z.string(), z.unknown())),
  pagination: z.object({
    has_next_page: z.boolean(),
    next_cursor: z.string().nullable().optional(),
  }).passthrough(),
}).passthrough()
export type PaginaLista = z.infer<typeof zPaginaLista>
const zObjeto = z.record(z.string(), z.unknown())

export function criarClienteMonde(opcoes: OpcoesCliente = {}): ClienteMonde {
  const key = chaveV3()
  const intervalo = opcoes.intervaloMs ?? INTERVALO_MS
  const fetchImpl = opcoes.fetchImpl ?? fetch
  const agora = opcoes.agora ?? (() => Date.now())
  const dormir = opcoes.dormir ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)))
  const prazo = opcoes.prazo ?? Number.POSITIVE_INFINITY
  const metricas = { chamadas: 0, c429: 0 }
  const ritmo = opcoes.ritmo ?? { ultima: Number.NEGATIVE_INFINITY }
  let paginasLista = 0

  async function aguardarVez(): Promise<void> {
    const espera = ritmo.ultima + intervalo - agora()
    if (espera > 0) await dormir(espera)
    if (agora() >= prazo) throw new OrcamentoEsgotado()
    ritmo.ultima = agora()
  }

  /**
   * Espera de repetição (429/5xx/rede) que NUNCA passa do prazo: um `Retry-After` longo, somado às
   * repetições, mataria a função no `maxDuration` sem rodar o `finally` — lock preso por 900 s e
   * execução eternamente "running" (MÉDIO do revisor). Não cabe ⇒ `OrcamentoEsgotado`.
   */
  async function esperarRepeticao(ms: number): Promise<void> {
    if (agora() + ms >= prazo) throw new OrcamentoEsgotado()
    await dormir(ms)
  }

  /** GET com ritmo, 429 com espera e retry de rede/5xx. Devolve o JSON ou `null` em 404. */
  async function get(caminho: string, contexto: string): Promise<unknown | null> {
    let tentativas429 = 0
    let tentativasRede = 0
    for (;;) {
      await aguardarVez()
      metricas.chamadas++
      const ctrl = new AbortController()
      const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS)
      let resp: Response
      try {
        resp = await fetchImpl(`${BASE_URL_V3}${caminho}`, {
          method: 'GET',
          headers: { Authorization: `Basic ${key}`, 'Content-Type': 'application/json', Accept: 'application/json' },
          signal: ctrl.signal,
          cache: 'no-store',
        })
      } catch (e) {
        clearTimeout(timer)
        tentativasRede++
        if (tentativasRede >= MAX_TENTATIVAS_REDE) {
          const abortado = e instanceof Error && e.name === 'AbortError'
          throw new ErroTransitorio(0, contexto,
            `[monde:${contexto}] ${abortado ? `tempo de resposta excedido (${TIMEOUT_MS}ms)` : 'falha de rede'} ao chamar a API Monde v3.`)
        }
        await esperarRepeticao(500 * tentativasRede)
        continue
      }
      clearTimeout(timer)

      if (resp.status === 429) {
        metricas.c429++
        tentativas429++
        if (tentativas429 > MAX_TENTATIVAS_429) throw new ErroTransitorio(429, contexto)
        const retryAfter = Number(resp.headers.get('retry-after'))
        await esperarRepeticao(Number.isFinite(retryAfter) && retryAfter > 0 ? retryAfter * 1000 : ESPERA_429_MS)
        continue
      }
      if (resp.status >= 500) {
        tentativasRede++
        if (tentativasRede >= MAX_TENTATIVAS_REDE) throw new ErroTransitorio(resp.status, contexto)
        await esperarRepeticao(500 * tentativasRede)
        continue
      }
      if (resp.status === 404) return null
      if (!resp.ok) throw new ErroMonde(resp.status, contexto) // 400/401/403: repetir não ajuda
      return (await resp.json()) as unknown
    }
  }

  function validar<T>(schema: z.ZodType<T>, json: unknown, contexto: string): T {
    const r = schema.safeParse(json)
    if (!r.success) throw new ErroFormato(`[monde:${contexto}] formato inesperado na resposta: ${r.error.message}`)
    return r.data
  }

  return {
    metricas,
    restaMs: () => prazo - agora(),

    async listarVendas(cursor) {
      const json = await get(`/sales?${queryListaVendas(cursor)}`, 'sales')
      if (json === null) throw new ErroMonde(404, 'sales')
      return validar(zPaginaVendas, json, 'sales')
    },

    async listarAlteradasDesde(desde, cursor) {
      const json = await get(`/sales?${queryAlteradasDesde(desde, cursor)}`, 'sales')
      if (json === null) throw new ErroMonde(404, 'sales')
      return validar(zPaginaVendas, json, 'sales')
    },

    async relatorioVendasPorProduto(de, ate, cursor) {
      const json = await get(`/reports/sales_by_products?${queryRelatorioVendasPorProduto(de, ate, cursor)}`, 'sales_by_products')
      if (json === null) throw new ErroMonde(404, 'sales_by_products')
      return validar(zPaginaRelatorioVendas, json, 'sales_by_products')
    },

    async relatorioVendasDemonstrativo(de, ate, cursor) {
      const json = await get(`/reports/sales_by_products?${queryRelatorioVendasDemonstrativo(de, ate, cursor)}`, 'sales_by_products')
      if (json === null) throw new ErroMonde(404, 'sales_by_products')
      return validar(zPaginaRelatorioVendas, json, 'sales_by_products')
    },

    async reembolsos(cursor) {
      const json = await get(`/refunds?${queryReembolsos(cursor)}`, 'refunds')
      if (json === null) throw new ErroMonde(404, 'refunds')
      return validar(zPaginaLista, json, 'refunds')
    },

    async reembolso(id) {
      const json = await get(`/refunds/${encodeURIComponent(id)}`, 'refunds')
      return json === null ? null : validar(zReembolsoDetalhe, json, 'refunds')
    },

    async listarPessoas(cursor) {
      const json = await get(`/people?${queryPessoas(cursor)}`, 'people')
      if (json === null) throw new ErroMonde(404, 'people')
      return validar(zPaginaLista, json, 'people')
    },

    async pessoaPorId(id) {
      const json = await get(caminhoPorId('/people', id, 'people'), 'people')
      return json === null ? null : validar(zObjeto, json, 'people')
    },

    async cidade(id) {
      const json = await get(caminhoPorId('/cities', id, 'cities'), 'cities')
      return json === null ? null : validar(zCidadeMonde, json, 'cities')
    },

    async detalheVenda(id) {
      const json = await get(`/sales/${encodeURIComponent(id)}`, 'sale')
      if (json === null) throw new ErroMonde(404, 'sale')
      return { detalhe: validar(zVendaDetalhe, json, `sale ${id}`), raw: json }
    },

    async pessoa(id) {
      const json = await get(`/people/${encodeURIComponent(id)}`, 'people')
      return json === null ? null : validar(zPessoa, json, 'people')
    },

    async produto(id) {
      const json = await get(`/products/${encodeURIComponent(id)}`, 'products')
      if (json === null) return null
      const p = validar(zProdutoCatalogoDetalhe, json, 'products')
      return { id: p.id, nome: p.name ?? null, kind: p.kind ?? null }
    },

    async listarCatalogo(cursor) {
      const q = cursor ? `size=${TAMANHO_PAGINA}&cursor=${encodeURIComponent(cursor)}` : `size=${TAMANHO_PAGINA}&page=1`
      const json = await get(`/products?${q}`, 'products')
      if (json === null) throw new ErroMonde(404, 'products')
      return validar(zPaginaCatalogo, json, 'products')
    },

    async camposPersonalizados() {
      const json = await get('/custom_fields?resource=sales', 'custom_fields')
      if (json === null) throw new ErroMonde(404, 'custom_fields')
      return validar(zCamposPersonalizados, json, 'custom_fields')
    },

    get paginasLista() { return paginasLista },

    async listarContas(filtro, cursor) {
      const json = await get(`/bills?${queryListaContas(filtro, cursor)}`, 'bills')
      if (json === null) throw new ErroMonde(404, 'bills')
      paginasLista++
      return validar(zPaginaLista, json, 'bills')
    },

    async detalheConta(id) {
      const json = await get(caminhoPorId('/bills', id, 'bill'), 'bill')
      return json === null ? null : validar(zObjeto, json, 'bill')
    },

    async listarMovimentacoes(de, ate, cursor) {
      const json = await get(`/account_movements?${queryMovimentacoes(de, ate, cursor)}`, 'account_movements')
      if (json === null) throw new ErroMonde(404, 'account_movements')
      paginasLista++
      return validar(zPaginaLista, json, 'account_movements')
    },

    async detalheMovimentacao(id) {
      const json = await get(caminhoPorId('/account_movements', id, 'account_movement'), 'account_movement')
      return json === null ? null : validar(zObjeto, json, 'account_movement')
    },

    async listarCategorias(cursor) {
      const json = await get(`/categories?${queryCategorias(cursor)}`, 'categories')
      if (json === null) throw new ErroMonde(404, 'categories')
      return validar(zPaginaLista, json, 'categories')
    },

    async listarContasBancarias(cursor) {
      const json = await get(`/accounts?${queryContasBancarias(cursor)}`, 'accounts')
      if (json === null) throw new ErroMonde(404, 'accounts')
      paginasLista++
      return projetarPagina(validar(zPaginaLista, json, 'accounts'), CAMPOS_CONTA_BANCARIA)
    },

    async listarCentrosCusto(cursor) {
      const json = await get(`/cost_centers?${queryCentrosCusto(cursor)}`, 'cost_centers')
      if (json === null) throw new ErroMonde(404, 'cost_centers')
      paginasLista++
      return projetarPagina(validar(zPaginaLista, json, 'cost_centers'), CAMPOS_CENTRO_CUSTO)
    },

    async logsDoRegistro(resourceId, cursor) {
      const json = await get(`/logs?${queryLogsRecurso(resourceId, cursor)}`, 'logs')
      if (json === null) throw new ErroMonde(404, 'logs')
      return validar(zPaginaLista, json, 'logs')
    },
  }
}
