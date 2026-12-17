import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import {
  transformarLinhaVendaDemonstrativo, transformarPaginaVendasDemonstrativo, somaCentavosDem,
  transformarPaginaReembolsos, ErroDemonstrativo, type ContextoDemVenda,
} from './transform'

// Fixture REAL anonimizada (sonda de 03/12/2026): 01/10/2026, 40 linhas, todas de venda `closed` e produto `active`.
const fixture = JSON.parse(readFileSync(
  fileURLToPath(new URL('../__fixtures__/sales-by-products-2026-10-01.json', import.meta.url)), 'utf8',
)) as { data: Record<string, unknown>[] }

function ctx(sobre: Partial<ContextoDemVenda> = {}): ContextoDemVenda {
  return { de: '2026-10-01', ate: '2026-10-01', vistos: new Set(), ...sobre }
}
const clone = <T,>(v: T): T => JSON.parse(JSON.stringify(v)) as T
// Só o que os testes mexem (type alias, não interface: precisa ser atribuível a Record<string, unknown>).
type Bruta = {
  id?: string
  status: string
  sale: Record<string, unknown>
  product: { id: string }
  amounts: Record<string, unknown>
  commission?: Record<string, unknown>
}
const primeira = () => clone(fixture.data[0]) as unknown as Bruta

/** Soma em centavos lida DIRETO da fixture (independente do transform). */
const somaFixture = (leitor: (l: Bruta) => unknown): number =>
  (fixture.data as unknown as Bruta[]).reduce((s, l) => s + Math.round(Number(leitor(l)) * 100), 0)

function falha(fn: () => unknown): ErroDemonstrativo {
  try { fn() } catch (e) { if (e instanceof ErroDemonstrativo) return e; throw e }
  throw new Error('esperava ErroDemonstrativo')
}

describe('transformarPaginaVendasDemonstrativo — a fixture real de 01/10/2026', () => {
  const linhas = transformarPaginaVendasDemonstrativo(fixture.data, ctx())

  it('40 linhas, ids únicos, todas ativas e no dia pedido', () => {
    expect(linhas).toHaveLength(40)
    expect(new Set(linhas.map((l) => l.produto_venda_id)).size).toBe(40)
    for (const l of linhas) {
      expect(l.data_venda).toBe('2026-10-01')
      expect(l.produto_situacao).toBe('active')
    }
  })

  it('Σ valor_total e Σ comissão batem, em centavos, com a soma lida da própria fixture', () => {
    expect(somaCentavosDem(linhas, 'valor_total')).toBe(somaFixture((l) => l.amounts.total_amount))
    expect(somaCentavosDem(linhas, 'comissao')).toBe(somaFixture((l) => l.commission?.commission_amount))
    expect(somaCentavosDem(linhas, 'valor_total')).toBe(14_746_673) // mesmo total medido na v6.6.0
  })

  it('mapeia comissão, over, taxas, desconto e taxa de serviço (agency_fee + agency_service_fee)', () => {
    const l = primeira()
    l.commission = { commission_amount: 12.34, over_amount: 5.5 }
    l.amounts.du_fee = 1.1
    l.amounts.rav_fee = 2.2
    l.amounts.cc_du_fee = 3.3
    l.amounts.cc_rav_fee = 4.4
    l.amounts.discount = 7.7
    l.amounts.total_amount = 999.99
    l.amounts.agency_fee = 0.1
    l.amounts.agency_service_fee = 0.2
    const r = transformarLinhaVendaDemonstrativo(l, ctx())
    expect(r).toMatchObject({
      comissao: 12.34, over_valor: 5.5, taxa_du: 1.1, taxa_rav: 2.2, taxa_cc_du: 3.3, taxa_cc_rav: 4.4,
      desconto: 7.7, valor_total: 999.99, taxa_servico: 0.3, // 0,1 + 0,2 em centavos, sem 0,30000000000000004
      produto_venda_id: l.id, venda_id: l.sale.id, venda_numero: 75382, data_venda: '2026-10-01', produto_id: l.product.id,
    })
  })

  it('só as chaves do payload da RPC — nada de nome, pagante, e-mail ou documento', () => {
    expect(Object.keys(linhas[0]).sort()).toEqual([
      'comissao', 'data_venda', 'desconto', 'over_valor', 'produto_id', 'produto_situacao', 'produto_venda_id',
      'taxa_cc_du', 'taxa_cc_rav', 'taxa_du', 'taxa_rav', 'taxa_servico', 'valor_total', 'venda_id', 'venda_numero',
    ])
  })
})

describe('transformarLinhaVendaDemonstrativo — produto cancelado e guardas', () => {
  it('produto canceled entra (é o ponto do relatório) e valores string/null não quebram', () => {
    const l = primeira()
    l.status = 'canceled'
    l.amounts.total_amount = '250.50'
    l.amounts.discount = null
    delete l.amounts.rav_fee
    const r = transformarLinhaVendaDemonstrativo(l, ctx())
    expect(r.produto_situacao).toBe('canceled')
    expect(r.valor_total).toBe(250.5)
    expect(r.desconto).toBe(0)
    expect(r.taxa_rav).toBe(0)
  })

  it('cancelado sem `commission` passa com comissão 0; ativo sem `commission` ABORTA (permissão perdida)', () => {
    const c = primeira(); c.status = 'canceled'; delete c.commission
    expect(transformarLinhaVendaDemonstrativo(c, ctx()).comissao).toBe(0)
    const a = primeira(); delete a.commission
    expect(falha(() => transformarLinhaVendaDemonstrativo(a, ctx())).codigo).toBe('LINHA_INVALIDA')
  })

  it('ID_REPETIDO: o mesmo id na mesma faixa (inclusive entre páginas)', () => {
    const c = ctx()
    transformarPaginaVendasDemonstrativo([primeira()], c)
    expect(falha(() => transformarPaginaVendasDemonstrativo([primeira()], c)).codigo).toBe('ID_REPETIDO')
  })

  it('LINHA_INVALIDA: sem id, sem sale.date ou sem amounts.total_amount', () => {
    const semId = primeira(); delete semId.id
    expect(falha(() => transformarLinhaVendaDemonstrativo(semId, ctx())).codigo).toBe('LINHA_INVALIDA')
    const semData = primeira(); semData.sale.date = 'x'
    expect(falha(() => transformarLinhaVendaDemonstrativo(semData, ctx())).codigo).toBe('LINHA_INVALIDA')
    const semTotal = primeira(); semTotal.amounts.total_amount = null
    expect(falha(() => transformarLinhaVendaDemonstrativo(semTotal, ctx())).codigo).toBe('LINHA_INVALIDA')
  })

  it('DATA_FORA_DO_INTERVALO: filtro ignorado pela API aborta a faixa', () => {
    expect(falha(() => transformarLinhaVendaDemonstrativo(primeira(), ctx({ de: '2026-10-02', ate: '2026-10-05' }))).codigo)
      .toBe('DATA_FORA_DO_INTERVALO')
  })

  it('SITUACAO_INESPERADA (venda ≠ closed) e PRODUTO_SITUACAO_INESPERADA (≠ active/canceled)', () => {
    const aberta = primeira(); aberta.sale.status = 'opened'
    expect(falha(() => transformarLinhaVendaDemonstrativo(aberta, ctx())).codigo).toBe('SITUACAO_INESPERADA')
    const estranho = primeira(); estranho.status = 'pending'
    expect(falha(() => transformarLinhaVendaDemonstrativo(estranho, ctx())).codigo).toBe('PRODUTO_SITUACAO_INESPERADA')
  })
})

describe('transformarPaginaReembolsos', () => {
  const item = (id: string, extra: Record<string, unknown> = {}) => ({
    id, refund_type: 'customer', amount: 100.1, description: 'NOME DE PESSOA', issue_date: '2026-11-03', due_date: '2026-11-30', ...extra,
  })

  it('mapeia id/tipo/valor/emissão/vencimento e DESCARTA a description (pode trazer nome)', () => {
    const [r] = transformarPaginaReembolsos([item('r1')], new Set())
    expect(r).toEqual({ id: 'r1', tipo: 'customer', valor: 100.1, emissao: '2026-11-03', vencimento: '2026-11-30' })
    expect(JSON.stringify(r)).not.toMatch(/NOME/)
  })

  it('valor string/negativo e vencimento ausente; data-hora é cortada para a data', () => {
    const r = transformarPaginaReembolsos([item('r2', { amount: '-35.55', due_date: null, issue_date: '2026-11-03T10:00:00' })], new Set())
    expect(r[0]).toMatchObject({ valor: -35.55, vencimento: null, emissao: '2026-11-03' })
  })

  it('ID_REPETIDO e LINHA_INVALIDA', () => {
    const vistos = new Set<string>()
    transformarPaginaReembolsos([item('r1')], vistos)
    expect(falha(() => transformarPaginaReembolsos([item('r1')], vistos)).codigo).toBe('ID_REPETIDO')
    expect(falha(() => transformarPaginaReembolsos([item('r3', { amount: null })], new Set())).codigo).toBe('LINHA_INVALIDA')
    expect(falha(() => transformarPaginaReembolsos([item('r4', { issue_date: null })], new Set())).codigo).toBe('LINHA_INVALIDA')
    expect(falha(() => transformarPaginaReembolsos([{ amount: 1 }], new Set())).codigo).toBe('LINHA_INVALIDA')
  })
})
