import { toCentavos, toStr } from '@/lib/carga/coercao'

// Transformação PURA (sem I/O) das leituras do Demonstrativo pela API (v6.6.4, spec M4–M6 §1):
//   • uma linha de `/reports/sales_by_products` (vendas FECHADAS, produtos ativos e CANCELADOS) → uma linha de
//     `monde.dem_venda_produto` (payload de `monde_dem_venda_substituir`);
//   • um item de `/refunds` → uma linha de `monde.dem_reembolso` (payload de `monde_dem_reembolso_gravar`).
//
// Privacidade: só ids, datas e valores. Nome de pagante/passageiro/vendedor, e-mail, documento e a `description`
// livre do reembolso (pode trazer nome) NUNCA são lidos aqui — o objeto de saída é montado por allowlist.

export type CodigoErroDemonstrativo =
  | 'ID_REPETIDO' | 'LINHA_INVALIDA' | 'DATA_FORA_DO_INTERVALO' | 'SITUACAO_INESPERADA' | 'PRODUTO_SITUACAO_INESPERADA'
  | 'CURSOR_AUSENTE'

/** Linha que quebra uma garantia da carga (parâmetro ignorado, id repetido, forma inesperada…). */
export class ErroDemonstrativo extends Error {
  constructor(readonly codigo: CodigoErroDemonstrativo, mensagem: string) {
    super(`[monde:demonstrativo] ${mensagem}`)
    this.name = 'ErroDemonstrativo'
  }
}

/** As chaves são exatamente as de `monde_dem_venda_substituir` (lista fechada; `lido_em` o banco preenche). */
export interface LinhaDemVenda {
  produto_venda_id: string
  venda_id: string
  venda_numero: number | null
  data_venda: string
  produto_id: string | null
  produto_situacao: 'active' | 'canceled'
  /** Reais com 2 casas (coerção canônica — o que se envia é o que o Postgres grava). */
  comissao: number
  over_valor: number
  taxa_du: number
  taxa_rav: number
  taxa_cc_du: number
  taxa_cc_rav: number
  desconto: number
  valor_total: number
  taxa_servico: number
}

export interface ContextoDemVenda {
  /** Intervalo PEDIDO, `AAAA-MM-DD` inclusivos — a data de toda linha tem de cair nele. */
  readonly de: string
  readonly ate: string
  /** `produto_venda_id` já vistos NESTA faixa (todas as páginas) — id repetido lança. */
  readonly vistos: Set<string>
}

/** Item de `monde.dem_reembolso` (sem `description`; `passada`/`lido_em`/`mudou_em` são do banco/RPC). */
export interface LinhaDemReembolso {
  id: string
  tipo: string
  valor: number
  emissao: string
  vencimento: string | null
}

type Obj = Record<string, unknown>

const RE_DATA = /^\d{4}-\d{2}-\d{2}$/

function obj(v: unknown): Obj | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Obj) : null
}

/** Centavos inteiros ou `null` se não numérico (mesma coerção canônica do upload e da v6.6.0). */
function centavos(v: unknown): number | null {
  return toCentavos(v)
}

/** Reais com 2 casas, ou `null` se não numérico. */
function reais(v: unknown): number | null {
  const c = centavos(v)
  return c === null ? null : c / 100
}

/**
 * Campo monetário opcional, em centavos: AUSENTE ou `null` = 0 (as colunas são NOT NULL DEFAULT 0). PRESENTE e não
 * numérico (texto lixo, objeto, booleano) LANÇA — gravar 0 em silêncio esconderia um valor que o Monde mudou de forma.
 * A mensagem cita só o produto (id) e o NOME do campo, nunca o valor.
 */
function centavosOuZero(v: unknown, campo: string, id: string): number {
  if (v === undefined || v === null) return 0
  const c = centavos(v)
  if (c === null) throw new ErroDemonstrativo('LINHA_INVALIDA', `linha ${id}: campo ${campo} presente e não numérico.`)
  return c
}

function reaisOuZero(v: unknown, campo: string, id: string): number {
  return centavosOuZero(v, campo, id) / 100
}

/** Data `AAAA-MM-DD` (aceita data-hora, corta a hora), ou `null`. */
function soData(v: unknown): string | null {
  const s = toStr(v)
  return s && RE_DATA.test(s.slice(0, 10)) ? s.slice(0, 10) : null
}

/** Uma linha do relatório → linha de `dem_venda_produto`. LANÇA `ErroDemonstrativo` nas guardas. */
export function transformarLinhaVendaDemonstrativo(l: Obj, ctx: ContextoDemVenda): LinhaDemVenda {
  const id = toStr(l.id)
  if (!id) throw new ErroDemonstrativo('LINHA_INVALIDA', 'linha sem id (id do produto na venda).')
  if (ctx.vistos.has(id)) {
    throw new ErroDemonstrativo('ID_REPETIDO', `id de produto repetido na faixa ${ctx.de}..${ctx.ate} (${id}) — paginação inconsistente.`)
  }

  const sale = obj(l.sale)
  const vendaId = toStr(sale?.id)
  const data = toStr(sale?.date)
  if (!vendaId || !data || !RE_DATA.test(data)) {
    throw new ErroDemonstrativo('LINHA_INVALIDA', `linha ${id} sem sale.id/date válidos.`)
  }
  // Parâmetro ignorado em silêncio (date_from/date_to) traria o histórico inteiro para uma substituição de
  // intervalo — e apagaria dias que não foram pedidos. Linha fora do pedido ABORTA a faixa.
  if (data < ctx.de || data > ctx.ate) {
    throw new ErroDemonstrativo('DATA_FORA_DO_INTERVALO', `linha ${id} com sale.date ${data} fora do intervalo pedido ${ctx.de}..${ctx.ate}.`)
  }
  const statusVenda = toStr(sale?.status)
  if (statusVenda !== 'closed') {
    throw new ErroDemonstrativo('SITUACAO_INESPERADA', `linha ${id} com sale.status "${statusVenda ?? ''}" (pedido: closed).`)
  }
  const statusProduto = toStr(l.status)
  if (statusProduto !== 'active' && statusProduto !== 'canceled') {
    throw new ErroDemonstrativo('PRODUTO_SITUACAO_INESPERADA', `linha ${id} com status de produto "${statusProduto ?? ''}" (pedido: active,canceled).`)
  }

  const amounts = obj(l.amounts)
  const valorTotal = reais(amounts?.total_amount)
  if (amounts === null || valorTotal === null) throw new ErroDemonstrativo('LINHA_INVALIDA', `linha ${id} sem amounts.total_amount.`)
  // Sem o objeto `commission` em produto ATIVO a permissão de comissão pode ter sido perdida: gravar zero em
  // silêncio mudaria o Demonstrativo. No cancelado ele pode legitimamente faltar.
  const comissao = obj(l.commission)
  if (comissao === null && statusProduto === 'active') {
    throw new ErroDemonstrativo('LINHA_INVALIDA', `linha ${id} sem commission — a permissão de comissão pode ter sido perdida.`)
  }
  // Idem para o VALOR da comissão: em produto ativo ele vem numérico em 100% das linhas reais; ausente/nulo = permissão perdida.
  if (statusProduto === 'active' && (comissao?.commission_amount === undefined || comissao?.commission_amount === null)) {
    throw new ErroDemonstrativo('LINHA_INVALIDA', `linha ${id} sem commission.commission_amount — a permissão de comissão pode ter sido perdida.`)
  }

  const numero = toStr(sale?.number)
  ctx.vistos.add(id)
  return {
    produto_venda_id: id,
    venda_id: vendaId,
    venda_numero: numero !== null && /^\d{1,9}$/.test(numero) ? Number(numero) : null,
    data_venda: data,
    produto_id: toStr(obj(l.product)?.id),
    produto_situacao: statusProduto,
    comissao: reaisOuZero(comissao?.commission_amount, 'commission.commission_amount', id),
    over_valor: reaisOuZero(comissao?.over_amount, 'commission.over_amount', id),
    taxa_du: reaisOuZero(amounts.du_fee, 'amounts.du_fee', id),
    taxa_rav: reaisOuZero(amounts.rav_fee, 'amounts.rav_fee', id),
    taxa_cc_du: reaisOuZero(amounts.cc_du_fee, 'amounts.cc_du_fee', id),
    taxa_cc_rav: reaisOuZero(amounts.cc_rav_fee, 'amounts.cc_rav_fee', id),
    desconto: reaisOuZero(amounts.discount, 'amounts.discount', id),
    valor_total: valorTotal,
    // Soma em centavos (nunca em float de reais).
    taxa_servico: (centavosOuZero(amounts.agency_fee, 'amounts.agency_fee', id)
      + centavosOuZero(amounts.agency_service_fee, 'amounts.agency_service_fee', id)) / 100,
  }
}

/** Uma página inteira. Compartilhe `ctx.vistos` entre as páginas da MESMA faixa. */
export function transformarPaginaVendasDemonstrativo(data: readonly Obj[], ctx: ContextoDemVenda): LinhaDemVenda[] {
  return data.map((l) => transformarLinhaVendaDemonstrativo(l, ctx))
}

/** Σ em CENTAVOS inteiros de uma coluna monetária (nunca somar reais em float). */
export function somaCentavosDem(linhas: readonly LinhaDemVenda[], campo: 'comissao' | 'valor_total'): number {
  return linhas.reduce((s, l) => s + (toCentavos(l[campo]) ?? 0), 0)
}

/**
 * Um item de `/refunds` → linha de `dem_reembolso`, ou `null` quando o item NÃO tem data de emissão (`issue_date`
 * ausente, `null`, vazia ou só espaços). Medido na M7 (17/12): 89 de 10.388 reembolsos vêm sem emissão (88 de cliente),
 * e o Demonstrativo não os conta — excluí-los dá 107/108 mês × linha contra o upload; pelo vencimento, 92/108. Sem mês
 * de competência, não entram na sombra (a regeneração já filtra por `emissao`), então nem são gravados (a coluna é NOT
 * NULL). A emissão é olhada ANTES de tipo e valor (revisor): o item que nunca conta não pode travar a passada; a detecção
 * de mudança de formato segue valendo nos itens que contam. LANÇA `ErroDemonstrativo`: sem id; com emissão, sem
 * `refund_type`, `amount` inválido ou `issue_date` com conteúdo malformado (repetição é tratada na página).
 */
export function transformarReembolso(r: Obj): LinhaDemReembolso | null {
  const id = toStr(r.id)
  if (!id) throw new ErroDemonstrativo('LINHA_INVALIDA', 'reembolso sem id.')
  if (toStr(r.issue_date) === null) return null
  const tipo = toStr(r.refund_type)
  const valor = reais(r.amount)
  if (!tipo || valor === null) {
    throw new ErroDemonstrativo('LINHA_INVALIDA', `reembolso ${id} sem refund_type/amount válidos.`)
  }
  const emissao = soData(r.issue_date)
  if (!emissao) throw new ErroDemonstrativo('LINHA_INVALIDA', `reembolso ${id} com issue_date inválida.`)
  return { id, tipo, valor, emissao, vencimento: soData(r.due_date) }
}

/**
 * Uma página de reembolsos. `vistos` vale para as páginas lidas no mesmo tick. Id repetido NÃO lança: o SQL
 * (`monde_dem_reembolso_gravar`) aceita e vale o ÚLTIMO — a lista sem filtro pode repetir um item que mudou de
 * posição durante a passada. Na página fica só a última ocorrência; entre páginas a repetição é enviada de novo
 * (é a versão mais recente) e só conta. `duplicados` = ocorrências descartadas ou reenviadas.
 */
export function transformarPaginaReembolsos(
  data: readonly Obj[], vistos: Set<string>,
): { itens: LinhaDemReembolso[]; duplicados: number; semEmissao: number } {
  const porId = new Map<string, LinhaDemReembolso>()
  let duplicados = 0
  let semEmissao = 0
  for (const r of data) {
    const item = transformarReembolso(r)
    if (item === null) {
      // sem emissão: fica fora; se o mesmo id veio antes NESTA página com emissão, vale o último (sai também).
      // Entre páginas a versão anterior já foi enviada e sai pela regra das duas passadas.
      semEmissao++
      const idSem = toStr(r.id)   // nunca null aqui: sem id, transformarReembolso já lançou
      if (idSem) porId.delete(idSem)
      continue
    }
    if (porId.has(item.id) || vistos.has(item.id)) duplicados++
    porId.set(item.id, item)   // Map mantém a posição da 1ª ocorrência e o valor da última
  }
  for (const id of porId.keys()) vistos.add(id)
  return { itens: [...porId.values()], duplicados, semEmissao }
}
