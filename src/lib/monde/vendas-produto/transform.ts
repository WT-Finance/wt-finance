import { toCentavos, toStr } from '@/lib/carga/coercao'
import { classificarSetorMacro, classificarSetorMicro } from '@/lib/ingestao/parsers/vendas-produto'

// Transformação PURA (sem I/O) de uma linha do relatório `GET /reports/sales_by_products` da API Monde v3
// numa linha de `monde.vendas_produto_linha` (v6.6.0) — a base PARALELA de Vendas, conferida todo dia
// venda a venda contra o upload "Vendas por produto".
//
// ── Por que o Setor sai pelas funções do UPLOAD ─────────────────────────────────────────────
// O predicado da view `monde.vendas_produto_para_fato` é o mesmo da view do upload e compara
// `setor_macro`. Se a base da API classificasse por outro mapa (o `sectors.ts` do espelho devolve `null`
// para setor que o upload classifica pelo fallback), a conferência acusaria divergência que é só de
// classificação. Por isso: `classificarSetorMacro/Micro` do parser do upload, com as MESMAS entradas
// (setor aparado, produto aparado). Welcome e venda sem setor NÃO são excluídos aqui — quem filtra é a view.
//
// ── Fatos medidos na sonda de 03/12/2026 (01/10/2026: 40 linhas, 29 vendas) ──────────────────
// • valores vêm como `number`; `commission` presente em toda linha (sem a permissão ela some);
// • Setor = `custom_fields.sale[]` com `id` = id do campo "Setor" e valor TEXTO (o id é resolvido por NOME
//   em `/custom_fields` — `carregarCampos` de `../nomes` — e chega aqui como parâmetro);
// • `departure_date` às vezes vem com hora; `product.name` às vezes com espaço no fim.
//
// ── Cada página do relatório vira uma exportação no Histórico do Monde e traz dados do pagante ──
// (e-mail, telefone, CPF/CNPJ). Nada disso é persistido: o `raw` é montado por ALLOWLIST de chaves
// (escolhe o que entra; nunca "apaga o que não pode" — campo novo da API não entra por omissão).

export type CodigoErroRelatorio = 'DATA_FORA_DO_INTERVALO' | 'SEM_COMMISSION' | 'ID_REPETIDO' | 'LINHA_INVALIDA' | 'SITUACAO_INESPERADA'

/** Linha do relatório que quebra uma garantia da carga (parâmetro ignorado, permissão perdida, id repetido…). */
export class ErroRelatorioVendas extends Error {
  constructor(readonly codigo: CodigoErroRelatorio, mensagem: string) {
    super(`[monde:sales_by_products] ${mensagem}`)
    this.name = 'ErroRelatorioVendas'
  }
}

/** As chaves são as colunas de `monde.vendas_produto_linha` que a carga grava (`mes` e `lido_em` o banco deriva). */
export interface LinhaVendaProduto {
  produto_venda_id: string
  venda_id: string
  venda_numero: string
  data_venda: string
  data_inicio: string | null
  situacao: 'Aberta' | 'Fechada'
  pagante: string | null
  vendedor: string | null
  intermediario: string | null
  setor: string | null
  setor_macro: string | null
  setor_micro: string | null
  passageiros: string | null
  produto: string | null
  fornecedor: string | null
  documento: string | null
  operacao_propria: string | null
  moeda: string | null
  empresa: string | null
  /** Reais com 2 casas (já arredondado pela coerção canônica — o que se envia é o que o Postgres grava). */
  valor_total: number
  receitas: number
  total_produtos_moeda_origem: number | null
  reembolso_cliente: number | null
  raw: Record<string, unknown>
}

export interface ContextoTransformacao {
  /** Intervalo PEDIDO, `AAAA-MM-DD` inclusivos — a data de toda linha tem de cair nele. */
  readonly de: string
  readonly ate: string
  /** Id do campo personalizado "Setor" (de `carregarCampos`). */
  readonly campoSetor: number
  /** `produto_venda_id` já vistos NESTA faixa (todas as páginas) — id repetido lança. */
  readonly vistos: Set<string>
}

type Obj = Record<string, unknown>

function obj(v: unknown): Obj | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Obj) : null
}

/** `{ chave: valor }` só com as chaves permitidas; `null` se a origem não é objeto. */
function pick(o: unknown, chaves: readonly string[]): Obj | null {
  const s = obj(o)
  if (!s) return null
  const out: Obj = {}
  for (const k of chaves) if (k in s) out[k] = s[k]
  return out
}

/** Só os valores primitivos de um objeto de valores (amounts/commission são números; nada aninhado entra). */
function primitivos(o: unknown): Obj | null {
  const s = obj(o)
  if (!s) return null
  const out: Obj = {}
  for (const [k, v] of Object.entries(s)) {
    if (v === null || typeof v === 'number' || typeof v === 'string' || typeof v === 'boolean') out[k] = v
  }
  return out
}

function nomeDe(v: unknown): string | null {
  return toStr(obj(v)?.name)
}

/** Parte de data (`AAAA-MM-DD`) de uma data ou data-hora. `toIsoDate` rejeita data-hora, daí o `slice`. */
function soData(v: unknown): string | null {
  const s = toStr(v)
  return s && /^\d{4}-\d{2}-\d{2}/.test(s) ? s.slice(0, 10) : null
}

/** Reais com 2 casas pela coerção canônica (meio-para-longe-de-zero), ou `null` se não numérico. */
function reais(v: unknown): number | null {
  const c = toCentavos(v)
  return c === null ? null : c / 100
}

function valorSetor(l: Obj, campoSetor: number): string | null {
  const lista = obj(l.custom_fields)?.sale
  if (!Array.isArray(lista)) return null
  for (const c of lista) {
    const o = obj(c)
    if (o && Number(o.id) === campoSetor) return toStr(o.value)
  }
  return null
}

function montarRaw(l: Obj): Obj {
  const passageiros = Array.isArray(l.passengers) ? l.passengers.map((p) => pick(p, ['id', 'name'])) : []
  const camposSale = obj(l.custom_fields)?.sale
  return {
    id: l.id,
    sale: pick(l.sale, ['id', 'number', 'date', 'status']),
    company: pick(l.company, ['id', 'name']),
    seller: pick(l.seller, ['id', 'name']),
    // O pagante só entra com id, nome e tipo — e-mail, telefones e CPF/CNPJ NUNCA.
    payer: pick(l.payer, ['id', 'name', 'person_kind']),
    own_operation: pick(l.own_operation, ['id', 'name']),
    intermediary: pick(l.intermediary, ['id', 'name']),
    product: pick(l.product, ['id', 'name']),
    supplier: pick(l.supplier, ['id', 'name']),
    status: l.status,
    departure_date: l.departure_date,
    arrival_date: l.arrival_date,
    canceled_at: l.canceled_at,
    document: l.document,
    passengers: passageiros,
    amounts: primitivos(l.amounts),
    origin_amounts: primitivos(l.origin_amounts),
    commission: primitivos(l.commission),
    // Só o campo da VENDA (Setor etc.); `custom_fields.person` é dado do pagante e fica de fora.
    custom_fields: { sale: Array.isArray(camposSale) ? camposSale.map((c) => pick(c, ['id', 'value'])) : [] },
  }
}

/** Uma linha do relatório → linha da base paralela. LANÇA `ErroRelatorioVendas` nas guardas. */
export function transformarLinha(l: Obj, ctx: ContextoTransformacao): LinhaVendaProduto {
  const id = toStr(l.id)
  if (!id) throw new ErroRelatorioVendas('LINHA_INVALIDA', 'linha sem id (id do produto na venda).')
  if (ctx.vistos.has(id)) {
    throw new ErroRelatorioVendas('ID_REPETIDO', `id de produto repetido na faixa ${ctx.de}..${ctx.ate} (${id}) — paginação inconsistente.`)
  }

  const sale = obj(l.sale)
  const vendaId = toStr(sale?.id)
  const numero = toStr(sale?.number)
  const data = toStr(sale?.date)
  if (!vendaId || !numero || !data || !/^\d{4}-\d{2}-\d{2}$/.test(data)) {
    throw new ErroRelatorioVendas('LINHA_INVALIDA', `linha ${id} sem sale.id/number/date válidos.`)
  }
  // Parâmetro ignorado em silêncio pela API (date_from/date_to) traria o histórico inteiro para uma
  // substituição de intervalo — e apagaria dias que não foram pedidos. Linha fora do pedido ABORTA a faixa.
  if (data < ctx.de || data > ctx.ate) {
    throw new ErroRelatorioVendas('DATA_FORA_DO_INTERVALO', `linha ${id} com sale.date ${data} fora do intervalo pedido ${ctx.de}..${ctx.ate}.`)
  }

  const status = toStr(sale?.status)
  const situacao = status === 'opened' ? 'Aberta' : status === 'closed' ? 'Fechada' : null
  if (situacao === null) {
    throw new ErroRelatorioVendas('SITUACAO_INESPERADA', `linha ${id} com sale.status "${status ?? ''}" (pedido: opened,closed).`)
  }

  const comissao = obj(l.commission)
  const receitas = comissao ? reais(comissao.revenue) : null
  if (receitas === null) {
    throw new ErroRelatorioVendas('SEM_COMMISSION', `linha ${id} sem commission.revenue — a permissão de comissão pode ter sido perdida.`)
  }

  const amounts = obj(l.amounts)
  const valorTotal = reais(amounts?.total_amount)
  if (valorTotal === null) throw new ErroRelatorioVendas('LINHA_INVALIDA', `linha ${id} sem amounts.total_amount.`)

  const produto = nomeDe(l.product)
  const setor = valorSetor(l, ctx.campoSetor)
  const passageiros = Array.isArray(l.passengers)
    ? l.passengers.map(nomeDe).filter((n): n is string => n !== null).join(', ')
    : ''

  ctx.vistos.add(id)
  return {
    produto_venda_id: id,
    venda_id: vendaId,
    venda_numero: numero,
    data_venda: data,
    data_inicio: soData(l.departure_date),
    situacao,
    pagante: nomeDe(l.payer),
    vendedor: nomeDe(l.seller),
    intermediario: nomeDe(l.intermediary),
    setor,
    setor_macro: classificarSetorMacro(setor),
    setor_micro: classificarSetorMicro(setor, produto),
    passageiros: passageiros || null,
    produto,
    fornecedor: nomeDe(l.supplier),
    documento: toStr(l.document),
    operacao_propria: nomeDe(l.own_operation),
    moeda: toStr(amounts?.currency),
    empresa: nomeDe(l.company),
    valor_total: valorTotal,
    receitas,
    total_produtos_moeda_origem: reais(obj(l.origin_amounts)?.total_products),
    reembolso_cliente: reais(amounts?.customer_refund),
    raw: montarRaw(l),
  }
}

/** Uma página inteira. Compartilhe `ctx.vistos` entre as páginas da MESMA faixa. */
export function transformarPagina(data: readonly Obj[], ctx: ContextoTransformacao): LinhaVendaProduto[] {
  return data.map((l) => transformarLinha(l, ctx))
}

/** Σ em CENTAVOS inteiros de uma coluna monetária (nunca somar reais em float). */
export function somaCentavos(linhas: readonly LinhaVendaProduto[], campo: 'valor_total' | 'receitas'): number {
  return linhas.reduce((s, l) => s + (toCentavos(l[campo]) ?? 0), 0)
}
