import { createHash } from 'node:crypto'
import type { ZodType } from 'zod'
import { toCentavos, toNum, toStr } from '@/lib/carga/coercao'
import {
  zContaLista, zContaDetalhe, zMovimentacao, zCategoria, RE_UUID,
  type ContaListaApi, type ContaDetalheApi, type MovimentacaoApi,
} from './schemas'

// Transformações PURAS (sem I/O) do espelho de contas do Monde (v6.6.2, ADR-0187): item da API → payload das
// RPCs `public.monde_ct_*` (0313). Valores gravados COMO A API DEVOLVE — a regra de sinal (receita +, despesa −,
// pela natureza da categoria) mora na conferência do banco, não aqui.
//
// Privacidade: NENHUMA mensagem de erro daqui cita valor de campo — só posição, nome do campo e código. O `raw`
// da conta é por ALLOWLIST (escolhe o que entra; campo novo da API não entra por omissão) e nunca leva nome,
// descrição, documento, observação, boleto, cheque, cartão nem anexos; `custom_fields` só leva o campo 25.

export type CodigoErroContas =
  | 'FORMATO_INVALIDO' | 'NATUREZA_INVALIDA' | 'DATA_INVALIDA' | 'VALOR_INVALIDO' | 'REFERENCIA_AUSENTE' | 'RAW_INSEGURO'
  | 'DATA_FORA_DO_DIA' | 'ID_REPETIDO'

/** Item da API que quebra uma garantia da carga. A mensagem é SEGURA (sem conteúdo de campo). */
export class ErroContas extends Error {
  constructor(readonly codigo: CodigoErroContas, mensagem: string) {
    super(`[monde:contas] ${codigo}: ${mensagem}`)
    this.name = 'ErroContas'
  }
}

/** Campo personalizado de conta "Conferido" (medido na sonda: id 25). */
export const CAMPO_CONFERIDO = 25

/**
 * Instante do Monde em ms (NaN se inválido). A doc do webhook mostra `occurred_at` COM fuso, mas a mesma API manda
 * `created_at` SEM fuso, no relógio de Brasília. Sem fuso ⇒ trata como −03:00 (o servidor roda em UTC: o
 * `Date.parse` cru erraria 3 h, e essa hora decide o "em trânsito" da conferência).
 */
export function instanteMonde(texto: string): number {
  const t = texto.trim()
  const temFuso = /(Z|[+-]\d{2}:?\d{2})$/i.test(t)
  const comHora = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/.test(t)
  return Date.parse(comHora && !temFuso ? `${t}-03:00` : t)
}

// ── Coerção ─────────────────────────────────────────────────────────────────────────────────
function ler<T>(schema: ZodType<T>, valor: unknown, rotulo: string): T {
  const r = schema.safeParse(valor)
  if (r.success) return r.data
  const campos = [...new Set(r.error.issues.map((i) => i.path.join('.') || '(raiz)'))].slice(0, 6).join(', ')
  throw new ErroContas('FORMATO_INVALIDO', `${rotulo}: campo(s) fora da forma esperada [${campos}]`)
}

/** Reais com 2 casas (centavos exatos pela coerção canônica) ou null. */
function reais(v: unknown): number | null {
  const c = toCentavos(v)
  return c === null ? null : c / 100
}

/** `AAAA-MM-DD` (aceita data com hora e corta) ou null. */
function dia(v: unknown): string | null {
  return typeof v === 'string' && /^\d{4}-\d{2}-\d{2}/.test(v.trim()) ? v.trim().slice(0, 10) : null
}

function instanteISO(v: unknown): string | null {
  if (typeof v !== 'string' || v.trim() === '') return null
  const ms = instanteMonde(v)
  return Number.isNaN(ms) ? null : new Date(ms).toISOString()
}

function idDe(ref: { id: string } | null | undefined): string | null {
  return ref?.id ?? null
}

function naturezaConta(v: string, rotulo: string): 'credit' | 'debit' {
  if (v === 'credit' || v === 'debit') return v
  throw new ErroContas('NATUREZA_INVALIDA', `${rotulo}: transaction_kind fora de credit/debit`)
}

// ── Lista de contas ─────────────────────────────────────────────────────────────────────────
/** Campos de LISTA persistidos em `monde.conta` — a base do hash e do payload (as chaves aceitas pela RPC). */
export interface CamposListaConta {
  id: string
  numero: string | null
  natureza: 'credit' | 'debit'
  tipo: string
  moeda: string | null
  valor: number | null
  valor_final: number | null
  emissao: string | null
  vencimento: string | null
  liquidacao: string | null
  criada_monde_em: string | null
  cancelada: boolean
  conferida_monde: boolean | null
  fatura_fechada: boolean | null
  gerada_sistema: boolean | null
  descricao: string | null
}
export interface ContaListaPayload extends CamposListaConta { hash_lista: string }

/** Ordem FIXA do hash. Acrescentar campo muda todos os hashes (e re-enfileira tudo uma vez): decisão consciente. */
const ORDEM_HASH: readonly (keyof CamposListaConta)[] = [
  'id', 'numero', 'natureza', 'tipo', 'moeda', 'valor', 'valor_final', 'emissao', 'vencimento', 'liquidacao',
  'criada_monde_em', 'cancelada', 'conferida_monde', 'fatura_fechada', 'gerada_sistema', 'descricao',
]

/**
 * Campo do payload → chave da API (para o detalhe levar só os campos que a resposta TRAZ: chave ausente na
 * RPC = "não mexe"; chave com null = NULL).
 */
const ORIGEM_CAMPOS_LISTA: Record<Exclude<keyof CamposListaConta, 'id'>, string> = {
  numero: 'number', natureza: 'transaction_kind', tipo: 'kind', moeda: 'currency', valor: 'amount',
  valor_final: 'final_amount', emissao: 'issue_date', vencimento: 'due_date', liquidacao: 'settlement_date',
  criada_monde_em: 'created_at', cancelada: 'canceled', conferida_monde: 'checked', fatura_fechada: 'invoice_closed',
  gerada_sistema: 'system_generated', descricao: 'description',
}

function camposLista(c: ContaListaApi, rotulo: string): CamposListaConta {
  const numero = c.number === null || c.number === undefined ? null : String(c.number).trim() || null
  return {
    id: c.id,
    numero,
    natureza: naturezaConta(c.transaction_kind, rotulo),
    tipo: c.kind,
    moeda: toStr(c.currency),
    valor: reais(c.amount),
    valor_final: reais(c.final_amount),
    emissao: dia(c.issue_date),
    vencimento: dia(c.due_date),
    liquidacao: dia(c.settlement_date),
    criada_monde_em: instanteISO(c.created_at),
    cancelada: c.canceled === true,
    conferida_monde: c.checked ?? null,
    fatura_fechada: c.invoice_closed ?? null,
    gerada_sistema: c.system_generated ?? null,
    descricao: toStr(c.description),
  }
}

/**
 * sha256 (hex) dos campos de lista JÁ NORMALIZADOS, em ordem fixa. Mesmo item ⇒ mesmo hash; qualquer campo de
 * lista diferente ⇒ hash diferente. Nunca é calculado sobre o item cru (chave nova/ordem das chaves não oscila).
 */
export function hashLista(campos: CamposListaConta): string {
  return createHash('sha256').update(JSON.stringify(ORDEM_HASH.map((k) => campos[k] ?? null))).digest('hex')
}

/** Um item de `/bills` → payload de `monde_ct_contas_lista_upsert`. */
export function transformarContaLista(item: unknown, posicao: number): ContaListaPayload {
  const rotulo = `lista de contas posição ${posicao}`
  const c = camposLista(ler(zContaLista, item, rotulo), rotulo)
  return { ...c, hash_lista: hashLista(c) }
}

/** Uma página de `/bills`. Id repetido na MESMA página aborta (a RPC recusaria o lote inteiro). */
export function transformarListaContas(itens: readonly unknown[]): ContaListaPayload[] {
  const vistos = new Set<string>()
  return itens.map((it, i) => {
    const p = transformarContaLista(it, i + 1)
    if (vistos.has(p.id)) throw new ErroContas('ID_REPETIDO', `lista de contas posição ${i + 1} repete um id da mesma página`)
    vistos.add(p.id)
    return p
  })
}

// ── Nomes da sombra das bases financeiras (v6.6.3) ──────────────────────────────────────────
// Os detalhes trazem `{id, name}` nas referências. O `raw` continua sem nome (allowlist); os nomes saem por aqui,
// vão para `monde.sb_*` por `monde_sb_nomes_upsert` e NUNCA para erro, log, resumo ou resposta da rota.
export type TipoNome = 'conta_bancaria' | 'centro_custo' | 'operacao' | 'pessoa'
export const TIPOS_NOME: readonly TipoNome[] = ['conta_bancaria', 'centro_custo', 'operacao', 'pessoa']
export interface ItemNome { id: string; nome: string }
/** Nomes acumulados e deduplicados por tipo (id → nome; o último vence). */
export type NomesAcumulados = Record<TipoNome, Map<string, string>>

export function novosNomes(): NomesAcumulados {
  return { conta_bancaria: new Map(), centro_custo: new Map(), operacao: new Map(), pessoa: new Map() }
}

/** `{id, name}` só se o id é uuid e o nome é texto não vazio (depois do trim). Qualquer outra forma = null. */
function refComNome(v: unknown): { id: string; nome: string } | null {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return null
  const o = v as Record<string, unknown>
  if (typeof o.id !== 'string' || !RE_UUID.test(o.id)) return null
  if (typeof o.name !== 'string') return null
  const nome = o.name.trim()
  return nome === '' ? null : { id: o.id.toLowerCase(), nome }
}

function somar(acum: NomesAcumulados, tipo: TipoNome, v: unknown): void {
  const r = refComNome(v)
  if (r) acum[tipo].set(r.id, r.nome)
}

/** Nomes de um corpo de `/bills/{id}` (corpo CRU da API, antes do schema): pessoa, conta bancária, operação e centros de custo. */
export function nomesDoDetalheConta(corpo: unknown, acum: NomesAcumulados = novosNomes()): NomesAcumulados {
  if (typeof corpo !== 'object' || corpo === null) return acum
  const c = corpo as Record<string, unknown>
  somar(acum, 'pessoa', c.person)
  somar(acum, 'conta_bancaria', c.account)
  somar(acum, 'operacao', c.operation)
  const ap = c.apportionments
  const rateios = typeof ap === 'object' && ap !== null ? (ap as Record<string, unknown>).per_cost_center : null
  if (Array.isArray(rateios)) {
    for (const r of rateios) {
      if (typeof r === 'object' && r !== null) somar(acum, 'centro_custo', (r as Record<string, unknown>).cost_center)
    }
  }
  return acum
}

/** Nomes de um corpo de `/account_movements/{id}`: só a conta bancária. */
export function nomesDoDetalheMovimento(corpo: unknown, acum: NomesAcumulados = novosNomes()): NomesAcumulados {
  if (typeof corpo === 'object' && corpo !== null) somar(acum, 'conta_bancaria', (corpo as Record<string, unknown>).account)
  return acum
}

export interface ItemNomeConta { id: string; nome: string; extra: { tipo: string | null; ativa: boolean | null } }

/** Item de `/accounts` (já projetado em id/description/kind/active) → item de nome com `extra`; inválido = null. */
export function itemNomeContaBancaria(item: unknown): ItemNomeConta | null {
  const r = refComNome(typeof item === 'object' && item !== null ? { ...(item as Record<string, unknown>), name: (item as Record<string, unknown>).description } : null)
  if (!r) return null
  const o = item as Record<string, unknown>
  return { id: r.id, nome: r.nome, extra: { tipo: typeof o.kind === 'string' ? o.kind : null, ativa: typeof o.active === 'boolean' ? o.active : null } }
}

/** Item de `/cost_centers` (id/description) → `{id, nome}`; inválido = null. */
export function itemNomeCentroCusto(item: unknown): ItemNome | null {
  return refComNome(typeof item === 'object' && item !== null ? { ...(item as Record<string, unknown>), name: (item as Record<string, unknown>).description } : null)
}

// ── Detalhe de conta ────────────────────────────────────────────────────────────────────────
export interface ContaDetalhePayload extends Partial<Omit<CamposListaConta, 'id'>> {
  id: string
  venda_id: string | null
  pessoa_id: string | null
  empresa_id: string | null
  conta_bancaria_id: string | null
  forma_pagamento_id: string | null
  operacao_id: string | null
  regra_fatura_id: string | null
  conferido: string | null
  raw: Record<string, unknown>
  categorias: { categoria_id: string; valor: number }[]
  rateios: { tipo: 'empresa' | 'centro_custo'; alvo_id: string; percentual: number | null; valor: number | null }[]
  itens: { item_id: string; lado: string | null; tipo: string | null; valor: number | null; venda_id: string | null; venda_produto_id: string | null }[]
  cartao_itens: { data: string; valor: number; movimento_id: string | null; conta_id: string | null }[]
  movimentos: string[]
}

/** Chaves (em qualquer profundidade) que NUNCA podem estar no `raw` — o banco recusa as seis primeiras. */
const CHAVES_PROIBIDAS_NO_RAW = new Set([
  'document', 'observations', 'billet', 'check', 'card', 'attachments',
  'description', 'observation', 'name', 'nome', 'email', 'phone', 'person_name', 'customer',
])

function chavesProibidas(v: unknown, achadas: string[] = []): string[] {
  if (Array.isArray(v)) { for (const x of v) chavesProibidas(x, achadas); return achadas }
  if (typeof v === 'object' && v !== null) {
    for (const [k, x] of Object.entries(v)) {
      if (CHAVES_PROIBIDAS_NO_RAW.has(k)) achadas.push(k)
      chavesProibidas(x, achadas)
    }
  }
  return achadas
}

/** `raw` do detalhe por ALLOWLIST: escalares de lista, ids dos vínculos e filhos reduzidos a ids/valores. */
function montarRaw(d: ContaDetalheApi, conferido: string | null): Record<string, unknown> {
  const raw: Record<string, unknown> = {
    kind: d.kind,
    transaction_kind: d.transaction_kind,
    number: d.number === null || d.number === undefined ? null : String(d.number).trim() || null,
    currency: toStr(d.currency),
    amount: reais(d.amount),
    final_amount: reais(d.final_amount),
    issue_date: dia(d.issue_date),
    due_date: dia(d.due_date),
    settlement_date: dia(d.settlement_date),
    created_at: instanteISO(d.created_at),
    canceled: d.canceled === true,
    checked: d.checked ?? null,
    invoice_closed: d.invoice_closed ?? null,
    system_generated: d.system_generated ?? null,
    recurrence_status: toStr(d.recurrence_status),
    sale: idDe(d.sale), person: idDe(d.person), company: idDe(d.company), account: idDe(d.account),
    payment_method: idDe(d.payment_method), operation: idDe(d.operation), invoice_rule: idDe(d.invoice_rule),
    movements: (d.movements ?? []).map((m) => m.id),
    apportionments: {
      per_company: (d.apportionments?.per_company ?? []).map((r) => ({ id: idDe(r.company), percentage: toNum(r.percentage), amount: reais(r.amount) })),
      per_cost_center: (d.apportionments?.per_cost_center ?? []).map((r) => ({ id: idDe(r.cost_center), percentage: toNum(r.percentage), amount: reais(r.amount) })),
    },
    custom_fields: [{ id: CAMPO_CONFERIDO, value: conferido }],
    categories: (d.categories ?? []).map((c) => ({ id: idDe(c.category), amount: reais(c.amount) })),
    items: (d.items ?? []).map((i) => ({
      id: i.id, side: toStr(i.side), kind: toStr(i.kind), amount: reais(i.amount), sale: idDe(i.sale), sale_product: idDe(i.sale_product),
    })),
    credit_card_items: (d.credit_card_items ?? []).map((c) => ({
      date: dia(c.date), amount: reais(c.amount), movement: idDe(c.movement), bill: idDe(c.bill),
    })),
  }
  const proibidas = chavesProibidas(raw)
  if (proibidas.length > 0) {
    throw new ErroContas('RAW_INSEGURO', `raw montado com chave proibida [${[...new Set(proibidas)].join(', ')}]`)
  }
  return raw
}

/** `/bills/{id}` → payload de `monde_ct_contas_detalhe_upsert`: os 5 filhos SEMPRE presentes, os 7 ids e `conferido` sempre. */
export function transformarDetalheConta(json: unknown): ContaDetalhePayload {
  const d = ler(zContaDetalhe, json, 'detalhe de conta')
  const rotulo = 'detalhe de conta'
  const todos = camposLista(d, rotulo)
  // Campos de lista só os que a resposta TRAZ (o detalhe é mais fresco que a lista; ausente = a RPC não mexe).
  // `hash_lista` NUNCA vai daqui: o hash é da LISTA (o que a varredura compara); gravá-lo a partir do detalhe
  // re-enfileiraria a conta a cada varredura se os dois diferissem em qualquer detalhe de formato.
  const presentes: Partial<Omit<CamposListaConta, 'id'>> = {}
  const origem = json as Record<string, unknown>
  for (const [campo, chaveApi] of Object.entries(ORIGEM_CAMPOS_LISTA) as [Exclude<keyof CamposListaConta, 'id'>, string][]) {
    if (chaveApi in origem) (presentes as Record<string, unknown>)[campo] = todos[campo]
  }
  // natureza/tipo SEMPRE (conta que chegou primeiro pelo webhook exige os dois — CONTA_NOVA_SEM_CAMPO).
  presentes.natureza = todos.natureza
  presentes.tipo = todos.tipo

  const cf = (d.custom_fields ?? []).find((f) => Number(f.id) === CAMPO_CONFERIDO)
  const valorCf: unknown = cf?.value
  const conferido = typeof valorCf === 'string' || typeof valorCf === 'number' ? toStr(valorCf) : null

  const exigirId = (ref: { id: string } | null | undefined, onde: string): string => {
    const id = idDe(ref)
    if (id === null) throw new ErroContas('REFERENCIA_AUSENTE', `${rotulo}: ${onde} sem id`)
    return id
  }

  const categorias = (d.categories ?? []).map((c, i) => {
    const valor = reais(c.amount)
    if (valor === null) throw new ErroContas('VALOR_INVALIDO', `${rotulo}: categories[${i}].amount`)
    return { categoria_id: exigirId(c.category, `categories[${i}].category`), valor }
  })
  const rateios: ContaDetalhePayload['rateios'] = [
    ...(d.apportionments?.per_company ?? []).map((r, i) => ({
      tipo: 'empresa' as const, alvo_id: exigirId(r.company, `per_company[${i}].company`), percentual: toNum(r.percentage), valor: reais(r.amount),
    })),
    ...(d.apportionments?.per_cost_center ?? []).map((r, i) => ({
      tipo: 'centro_custo' as const, alvo_id: exigirId(r.cost_center, `per_cost_center[${i}].cost_center`), percentual: toNum(r.percentage), valor: reais(r.amount),
    })),
  ]
  const itens = (d.items ?? []).map((i) => ({
    item_id: i.id, lado: toStr(i.side), tipo: toStr(i.kind), valor: reais(i.amount), venda_id: idDe(i.sale), venda_produto_id: idDe(i.sale_product),
  }))
  const cartao_itens = (d.credit_card_items ?? []).map((c, i) => {
    const data = dia(c.date)
    const valor = reais(c.amount)
    if (data === null) throw new ErroContas('DATA_INVALIDA', `${rotulo}: credit_card_items[${i}].date`)
    if (valor === null) throw new ErroContas('VALOR_INVALIDO', `${rotulo}: credit_card_items[${i}].amount`)
    // valor com o SINAL CRU da API
    return { data, valor, movimento_id: idDe(c.movement), conta_id: idDe(c.bill) }
  })

  return {
    id: d.id,
    ...presentes,
    venda_id: idDe(d.sale), pessoa_id: idDe(d.person), empresa_id: idDe(d.company), conta_bancaria_id: idDe(d.account),
    forma_pagamento_id: idDe(d.payment_method), operacao_id: idDe(d.operation), regra_fatura_id: idDe(d.invoice_rule),
    conferido,
    raw: montarRaw(d, conferido),
    categorias, rateios, itens, cartao_itens,
    movimentos: (d.movements ?? []).map((m) => m.id),
  }
}

// ── Movimentações ───────────────────────────────────────────────────────────────────────────
export interface MovimentacaoListaPayload {
  id: string
  data: string
  valor: number
  natureza: 'credit' | 'debit'
  descricao: string | null
}
export interface MovimentacaoDetalhePayload extends MovimentacaoListaPayload {
  conta_bancaria_id: string | null
  conta_id: string | null
  fatura_id: string | null
  contrapartida_id: string | null
}

function camposMovimentacao(m: MovimentacaoApi, rotulo: string): MovimentacaoListaPayload {
  const data = dia(m.date)
  if (data === null) throw new ErroContas('DATA_INVALIDA', `${rotulo}: date`)
  const valor = reais(m.amount)
  if (valor === null) throw new ErroContas('VALOR_INVALIDO', `${rotulo}: amount`)
  return { id: m.id, data, valor, natureza: naturezaConta(m.transaction_kind, rotulo), descricao: toStr(m.description) }
}

/** Item de LISTA: nunca leva as 4 chaves de detalhe (carimbaria `detalhe_lido_em` e anularia vínculos). */
export function transformarMovimentacao(item: unknown, posicao: number): MovimentacaoListaPayload {
  const rotulo = `lista de movimentações posição ${posicao}`
  return camposMovimentacao(ler(zMovimentacao, item, rotulo), rotulo)
}

/** `/account_movements/{id}`: leva as 4 chaves SEMPRE (null é legítimo), senão o movimento nunca sai de "sem detalhe". */
export function transformarMovimentacaoDetalhe(json: unknown): MovimentacaoDetalhePayload {
  const rotulo = 'detalhe de movimentação'
  const m = ler(zMovimentacao, json, rotulo)
  return {
    ...camposMovimentacao(m, rotulo),
    conta_bancaria_id: idDe(m.account), conta_id: idDe(m.bill),
    fatura_id: idDe(m.credit_card_invoice), contrapartida_id: idDe(m.counterpart_account),
  }
}

/**
 * Todos os movimentos de UM dia (páginas já juntas). A data de cada um tem de ser o dia pedido (guarda contra
 * filtro ignorado: `p_dias_completos` MARCA COMO EXCLUÍDO o que não veio) e o id não pode repetir.
 */
export function transformarMovimentosDoDia(itens: readonly unknown[], diaPedido: string): MovimentacaoListaPayload[] {
  const vistos = new Set<string>()
  return itens.map((it, i) => {
    const p = transformarMovimentacao(it, i + 1)
    if (p.data !== diaPedido) throw new ErroContas('DATA_FORA_DO_DIA', `movimento posição ${i + 1} fora do dia pedido`)
    if (vistos.has(p.id)) throw new ErroContas('ID_REPETIDO', `movimento posição ${i + 1} repete um id do dia`)
    vistos.add(p.id)
    return p
  })
}

// ── Categorias ──────────────────────────────────────────────────────────────────────────────
export interface CategoriaPayload { id: string; natureza: 'revenue' | 'expense'; descricao: string | null; repasse: boolean }

export function transformarCategoria(item: unknown, posicao: number): CategoriaPayload {
  const rotulo = `categorias posição ${posicao}`
  const c = ler(zCategoria, item, rotulo)
  if (c.kind !== 'revenue' && c.kind !== 'expense') {
    throw new ErroContas('NATUREZA_INVALIDA', `${rotulo}: kind fora de revenue/expense`)
  }
  return { id: c.id, natureza: c.kind, descricao: toStr(c.description), repasse: c.pass_through === true }
}
