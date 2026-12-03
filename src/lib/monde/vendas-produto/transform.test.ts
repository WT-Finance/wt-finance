import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import {
  transformarLinha, transformarPagina, somaCentavos, ErroRelatorioVendas,
  type ContextoTransformacao,
} from './transform'

// Fixture REAL anonimizada (sonda de 03/12/2026): 01/10/2026, 1 página, 40 linhas, 29 vendas.
const fixture = JSON.parse(readFileSync(
  fileURLToPath(new URL('../__fixtures__/sales-by-products-2026-10-01.json', import.meta.url)), 'utf8',
)) as { data: Record<string, unknown>[] }

const CAMPO_SETOR = 7
function ctx(sobre: Partial<ContextoTransformacao> = {}): ContextoTransformacao {
  return { de: '2026-10-01', ate: '2026-10-01', campoSetor: CAMPO_SETOR, vistos: new Set(), ...sobre }
}
const clone = <T,>(v: T): T => JSON.parse(JSON.stringify(v)) as T
const primeira = () => clone(fixture.data[0])

describe('transformarPagina — a fixture real de 01/10/2026', () => {
  const linhas = transformarPagina(fixture.data, ctx())

  it('40 linhas, 29 vendas distintas, ids únicos', () => {
    expect(linhas).toHaveLength(40)
    expect(new Set(linhas.map((l) => l.venda_numero)).size).toBe(29)
    expect(new Set(linhas.map((l) => l.produto_venda_id)).size).toBe(40)
  })

  it('Σ valor_total = 147.466,73 e Σ receitas = 29.530,81 (em centavos, medido na fixture)', () => {
    expect(somaCentavos(linhas, 'valor_total')).toBe(14_746_673)
    expect(somaCentavos(linhas, 'receitas')).toBe(2_953_081)
  })

  it('todas no dia pedido, situação Fechada (sale.status closed), valores com 2 casas', () => {
    for (const l of linhas) {
      expect(l.data_venda).toBe('2026-10-01')
      expect(l.situacao).toBe('Fechada')
      expect(Math.round(l.valor_total * 100) / 100).toBe(l.valor_total)
    }
  })

  it('produto sai APARADO (a fixture tem nome com espaço no fim) e data_inicio só com a data', () => {
    const comEspaco = fixture.data.filter((d) => {
      const n = (d.product as { name: string }).name
      return n !== n.trim()
    })
    expect(comEspaco.length).toBeGreaterThan(0)
    for (const l of linhas) {
      expect(l.produto).toBe(l.produto?.trim())
      if (l.data_inicio !== null) expect(l.data_inicio).toMatch(/^\d{4}-\d{2}-\d{2}$/)
    }
    // a 1ª linha vem com hora (2026-10-27T09:20:00)
    expect(linhas[0].data_inicio).toBe('2026-10-27')
  })

  it('setor vem do custom_fields.sale pelo id do campo e é classificado como no upload', () => {
    expect(linhas[0].setor).toBe('Corporativo')
    expect(linhas[0].setor_macro).toBe('Corporativo')
    for (const l of linhas) expect(['Corporativo', 'Lazer', 'Weddings']).toContain(l.setor_macro)
    // Produção é Weddings no macro e permanece Produção no micro
    const prod = linhas.find((l) => l.setor === 'Produção')
    if (prod) { expect(prod.setor_macro).toBe('Weddings'); expect(prod.setor_micro).toBe('Produção') }
  })

  it('mapeia pagante, vendedor, intermediário, fornecedor, empresa, moeda e passageiros', () => {
    const l = linhas[1]
    expect(l.pagante).toBe('Pagante 6')
    expect(l.vendedor).toBe('Vendedor 5')
    expect(l.intermediario).toBe('Intermediario 7')
    expect(linhas[0].intermediario).toBeNull()
    expect(linhas[0].fornecedor).toBe('Fornecedor 3')
    expect(linhas[0].empresa).toBe('Welcome Trips Agencia de Viagens')
    expect(linhas[0].moeda).toBe('BRL')
    expect(linhas[0].passageiros).toBe('Passageiro 4')
    expect(linhas[0].documento).toBe('DOC-35d102')
  })
})

describe('transformarLinha — regras isoladas', () => {
  it('situação: opened → Aberta; closed → Fechada; outra LANÇA', () => {
    const a = primeira(); (a.sale as { status: string }).status = 'opened'
    expect(transformarLinha(a, ctx()).situacao).toBe('Aberta')
    const c = primeira(); (c.sale as { status: string }).status = 'canceled'
    expect(() => transformarLinha(c, ctx())).toThrowError(expect.objectContaining({ codigo: 'SITUACAO_INESPERADA' }))
  })

  it('passageiros: junta nomes com ", " e vazio vira null', () => {
    const l = primeira(); l.passengers = [{ id: 'a', name: 'Ana' }, { id: 'b', name: 'Bia' }]
    expect(transformarLinha(l, ctx()).passageiros).toBe('Ana, Bia')
    const v = primeira(); v.passengers = []
    expect(transformarLinha(v, ctx()).passageiros).toBeNull()
  })

  it('Weddings + produto de "extras" vira Extras no micro, mesmo com espaço no fim do produto', () => {
    const l = primeira()
    ;(l.product as { name: string }).name = 'Transporte Rodoviario '
    l.custom_fields = { sale: [{ id: 7, value: 'Weddings' }] }
    const t = transformarLinha(l, ctx())
    expect(t.produto).toBe('Transporte Rodoviario')
    expect(t.setor_macro).toBe('Weddings')
    expect(t.setor_micro).toBe('Extras')
  })

  it('Welcome e venda sem setor NÃO são excluídos aqui (quem filtra é a view)', () => {
    const w = primeira(); w.custom_fields = { sale: [{ id: 7, value: 'Welcome' }] }
    expect(transformarLinha(w, ctx()).setor_macro).toBe('Welcome')
    const s = primeira(); s.custom_fields = { sale: [] }
    const t = transformarLinha(s, ctx())
    expect(t.setor).toBeNull()
    expect(t.setor_macro).toBeNull()
    // campo de outro id não é o Setor
    const o = primeira(); o.custom_fields = { sale: [{ id: 99, value: 'Lazer' }] }
    expect(transformarLinha(o, ctx()).setor).toBeNull()
  })

  it('arredonda ao centavo pela coerção canônica (meio-para-longe-de-zero)', () => {
    const l = primeira()
    ;(l.amounts as Record<string, number>).total_amount = 188.615
    ;(l.amounts as Record<string, number>).customer_refund = -1.005
    ;(l.commission as Record<string, number>).revenue = 0.125
    const t = transformarLinha(l, ctx())
    expect(t.valor_total).toBe(188.62)
    expect(t.reembolso_cliente).toBe(-1.01)
    expect(t.receitas).toBe(0.13)
  })

  it('operação própria vem de own_operation.name', () => {
    const l = primeira(); l.own_operation = { id: 'x', name: 'Operação X' }
    expect(transformarLinha(l, ctx()).operacao_propria).toBe('Operação X')
    expect(transformarLinha(primeira(), ctx()).operacao_propria).toBeNull()
  })
})

describe('guardas que LANÇAM', () => {
  it('sale.date fora do intervalo pedido (parâmetro ignorado em silêncio pela API)', () => {
    const l = primeira(); (l.sale as { date: string }).date = '2026-09-30'
    expect(() => transformarLinha(l, ctx())).toThrow(ErroRelatorioVendas)
    expect(() => transformarLinha(l, ctx())).toThrowError(expect.objectContaining({ codigo: 'DATA_FORA_DO_INTERVALO' }))
    const depois = primeira(); (depois.sale as { date: string }).date = '2026-10-02'
    expect(() => transformarLinha(depois, ctx())).toThrowError(expect.objectContaining({ codigo: 'DATA_FORA_DO_INTERVALO' }))
  })

  it('as bordas do intervalo são inclusivas', () => {
    const c = ctx({ de: '2026-09-30', ate: '2026-10-01' })
    const a = primeira(); (a.sale as { date: string }).date = '2026-09-30'
    expect(transformarLinha(a, c).data_venda).toBe('2026-09-30')
  })

  it('linha sem commission (permissão perdida) — ausente, nula ou sem revenue', () => {
    const a = primeira(); delete a.commission
    expect(() => transformarLinha(a, ctx())).toThrowError(expect.objectContaining({ codigo: 'SEM_COMMISSION' }))
    const b = primeira(); b.commission = null
    expect(() => transformarLinha(b, ctx())).toThrowError(expect.objectContaining({ codigo: 'SEM_COMMISSION' }))
    const c = primeira(); delete (c.commission as Record<string, unknown>).revenue
    expect(() => transformarLinha(c, ctx())).toThrowError(expect.objectContaining({ codigo: 'SEM_COMMISSION' }))
  })

  it('id repetido na MESMA faixa (também entre páginas, pelo conjunto compartilhado)', () => {
    const c = ctx()
    transformarPagina([primeira()], c)
    expect(() => transformarPagina([primeira()], c)).toThrowError(expect.objectContaining({ codigo: 'ID_REPETIDO' }))
    expect(() => transformarPagina([primeira(), primeira()], ctx())).toThrowError(expect.objectContaining({ codigo: 'ID_REPETIDO' }))
  })

  it('linha sem id, sem número da venda ou sem valor total', () => {
    const a = primeira(); delete a.id
    expect(() => transformarLinha(a, ctx())).toThrowError(expect.objectContaining({ codigo: 'LINHA_INVALIDA' }))
    const b = primeira(); (b.sale as Record<string, unknown>).number = null
    expect(() => transformarLinha(b, ctx())).toThrowError(expect.objectContaining({ codigo: 'LINHA_INVALIDA' }))
    const c = primeira(); delete (c.amounts as Record<string, unknown>).total_amount
    expect(() => transformarLinha(c, ctx())).toThrowError(expect.objectContaining({ codigo: 'LINHA_INVALIDA' }))
  })
})

describe('raw por ALLOWLIST — nenhum dado de contato do pagante', () => {
  // A fixture é anonimizada e NÃO traz esses campos: o teste os INJETA, senão passaria no vazio.
  const EMAIL = 'ana.pagante@exemplo.com.br'
  const FONE = '+55 11 91234-5678'
  const CPF = '123.456.789-09'
  function suja() {
    const l = primeira()
    Object.assign(l.payer as object, {
      email: EMAIL, phone_number: FONE, mobile_number: FONE, cpf_cnpj: CPF, document: CPF,
    })
    ;(l.custom_fields as Record<string, unknown>).person = [{ id: 3, value: CPF }, { id: 4, value: EMAIL }]
    ;(l as Record<string, unknown>).campo_novo_da_api = EMAIL
    return l
  }

  it('e-mail, telefones, CPF/CNPJ e custom_fields.person não aparecem em lugar nenhum do raw', () => {
    const t = transformarLinha(suja(), ctx())
    const texto = JSON.stringify(t.raw)
    for (const segredo of [EMAIL, FONE, CPF]) expect(texto).not.toContain(segredo)
    const raw = t.raw as { payer: Record<string, unknown>; custom_fields: Record<string, unknown> }
    expect(Object.keys(raw.payer).sort()).toEqual(['id', 'name', 'person_kind'])
    expect(raw.custom_fields).toEqual({ sale: [{ id: 7, value: 'Corporativo' }] })
    expect(raw).not.toHaveProperty('campo_novo_da_api')
  })

  it('nem as colunas tipadas carregam o dado de contato', () => {
    const { raw, ...colunas } = transformarLinha(suja(), ctx())
    void raw
    const texto = JSON.stringify(colunas)
    for (const segredo of [EMAIL, FONE, CPF]) expect(texto).not.toContain(segredo)
  })

  it('o raw guarda o que a conferência precisa (valores, comissão, ids)', () => {
    const t = transformarLinha(primeira(), ctx())
    const raw = t.raw as Record<string, Record<string, unknown>>
    expect(raw.amounts.total_amount).toBe(100)
    expect(raw.commission.revenue).toBe(0)
    expect(raw.sale.number).toBe(75382)
    expect(t.raw.id).toBe(t.produto_venda_id)
  })
})
