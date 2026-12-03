import { describe, it, expect, vi } from 'vitest'

// carga.ts importa `client` (server-only) e `nomes` — mock vazio, como em client.test.ts.
vi.mock('server-only', () => ({}))

import { OrcamentoEsgotado, ErroTransitorio, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import {
  executarCargaVendasProduto, brasilia, recuarMinutos, instanteDeBrasilia,
  CONTROLE_COBERTURA, CONTROLE_CHECKPOINT, CONTROLE_RELEITURA_MENSAL, COBERTURA_PADRAO,
  type OpcoesCargaVendasProduto,
} from './carga'

// 03/12/2026 14:30:00 em Brasília (17:30:00Z).
const AGORA = new Date('2026-12-03T17:30:00Z')
const agora = () => AGORA
const ESTADO_NORMAL = { [CONTROLE_COBERTURA]: '2023-01-01', [CONTROLE_RELEITURA_MENSAL]: '2026-12', [CONTROLE_CHECKPOINT]: '2026-12-03T10:00:00' }

type Pagina = { data: unknown[]; pagination: { has_next_page: boolean; next_cursor: string | null } }
const pag = (data: unknown[], proximo: string | null = null): Pagina => ({ data, pagination: { has_next_page: proximo !== null, next_cursor: proximo } })

function cabecalho(id: string, numero: string, data = '2026-12-02', status = 'closed') {
  return { id, sale_number: numero, sale_date: data, created_at: '2026-12-02T10:00:00', status, totals: {} }
}

/** Linha mínima e VÁLIDA do relatório. */
function linha(id: string, data: string, valor = 100, receita = 10) {
  return {
    id,
    sale: { id: `v-${id}`, number: Number(id.replace(/\D/g, '')) + 1000, date: data, status: 'closed' },
    company: { id: 'c', name: 'Welcome' }, seller: { id: 's', name: 'Vendedor' },
    payer: { id: 'p', name: 'Pagante', person_kind: 'company' }, own_operation: null, intermediary: null,
    product: { id: 'x', name: 'Hotel ' }, supplier: { id: 'f', name: 'Fornecedor' },
    status: 'active', departure_date: '2026-12-10T08:00:00', document: 'D', passengers: [],
    amounts: { currency: 'BRL', total_amount: valor, customer_refund: 0 },
    origin_amounts: { total_products: valor },
    commission: { revenue: receita },
    custom_fields: { sale: [{ id: 7, value: 'Lazer' }] },
  }
}

type Handler = (args: Record<string, unknown>) => unknown

function criarDb(inicial: Record<string, string> = {}, handlers: Record<string, Handler> = {}) {
  const controle = new Map(Object.entries(inicial))
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      if (handlers[fn]) {
        const r = handlers[fn](args)
        return r instanceof Error ? { data: null, error: { message: r.message } } : { data: r, error: null }
      }
      switch (fn) {
        case 'monde_ingest_control_get': return { data: controle.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ingest_control_set': controle.set(String(args.p_chave), String(args.p_valor)); return { data: null, error: null }
        case 'monde_vp_marcar_dias': return { data: 1, error: null }
        case 'monde_vp_pendencias': return { data: [], error: null }
        case 'monde_vp_registrar_alteracoes': return { data: { vendas: (args.p_vendas as unknown[]).length, dias_marcados: 2 }, error: null }
        case 'monde_vp_substituir_intervalo': {
          const ls = args.p_linhas as { valor_total: number; receitas: number }[]
          const cents = (k: 'valor_total' | 'receitas') => ls.reduce((s, l) => s + Math.round(l[k] * 100), 0) / 100
          return { data: { removidas: 0, inseridas: ls.length, soma_valor_total: cents('valor_total'), soma_receitas: cents('receitas') }, error: null }
        }
        default: return { data: null, error: { message: `rpc inesperada ${fn}` } }
      }
    },
  }
  const de = (fn: string) => chamadas.filter((c) => c.fn === fn)
  const ordem = () => chamadas.map((c) => (c.fn === 'monde_ingest_control_set' ? `set:${String(c.args.p_chave)}` : c.fn))
  return { db, controle, chamadas, de, ordem }
}

interface ClienteFalso {
  alteradas?: (desde: string, cursor: string | null) => Pagina | Error
  relatorio?: (de: string, ate: string, cursor: string | null) => Pagina | Error
  resta?: () => number
}
function criarCliente(f: ClienteFalso = {}) {
  const listar = vi.fn(async (desde: string, cursor: string | null) => {
    const r = (f.alteradas ?? (() => pag([])))(desde, cursor)
    if (r instanceof Error) throw r
    return r
  })
  const relatorio = vi.fn(async (de: string, ate: string, cursor: string | null) => {
    const r = (f.relatorio ?? (() => pag([])))(de, ate, cursor)
    if (r instanceof Error) throw r
    return r
  })
  const cliente = {
    listarAlteradasDesde: listar,
    relatorioVendasPorProduto: relatorio,
    camposPersonalizados: async () => ({ data: [{ id: 7, name: 'Setor' }] }),
    restaMs: f.resta ?? (() => 120_000),
  } as unknown as ClienteMonde
  return { cliente, listar, relatorio }
}

function rodar(db: MondeDb, cliente: ClienteMonde, extra: Partial<OpcoesCargaVendasProduto> = {}) {
  return executarCargaVendasProduto({ db, cliente, agora, campoSetor: 7, ...extra })
}

const FAIXAS = [
  { de: '2026-12-01', ate: '2026-12-03', dias: 3 },
  { de: '2026-11-10', ate: '2026-11-12', dias: 3 },
]

describe('tempo em Brasília', () => {
  it('"hoje" e o mês saem de America/Sao_Paulo, não de UTC', () => {
    expect(brasilia(new Date('2027-01-01T01:00:00Z'))).toEqual({ data: '2026-12-31', dataHora: '2026-12-31T22:00:00', mes: '2026-12' })
    expect(brasilia(AGORA).dataHora).toBe('2026-12-03T14:30:00')
  })
  it('recuarMinutos atravessa a virada do ano e instanteDeBrasilia soma as 3 h', () => {
    expect(recuarMinutos('2026-01-01T00:02:00', 5)).toBe('2025-12-31T23:57:00')
    expect(instanteDeBrasilia('2026-12-03T09:55:00').toISOString()).toBe('2026-12-03T12:55:00.000Z')
  })
})

describe('a/b — cobertura e releitura mensal', () => {
  it('sem cobertura: grava a cobertura, marca [2023-01-01, hoje] como inicial e grava a releitura do mês por ÚLTIMO', async () => {
    const { db, de, ordem, controle } = criarDb()
    const { cliente } = criarCliente()
    const r = await rodar(db, cliente)
    expect(de('monde_vp_marcar_dias')).toHaveLength(1)
    expect(de('monde_vp_marcar_dias')[0].args).toEqual({ p_de: COBERTURA_PADRAO, p_ate: '2026-12-03', p_motivo: 'inicial' })
    const o = ordem()
    expect(o.indexOf(`set:${CONTROLE_COBERTURA}`)).toBeLessThan(o.indexOf('monde_vp_marcar_dias'))
    expect(o.indexOf('monde_vp_marcar_dias')).toBeLessThan(o.indexOf(`set:${CONTROLE_RELEITURA_MENSAL}`))
    expect(controle.get(CONTROLE_COBERTURA)).toBe('2023-01-01')
    expect(controle.get(CONTROLE_RELEITURA_MENSAL)).toBe('2026-12')
    expect(r.cobertura_inicial).toBe(true)
    expect(r.releitura_mensal).toBe(false) // a carga inicial JÁ É a releitura do mês: não marca duas vezes
  })

  it('mês novo: marca [cobertura, hoje] como mensal e só depois grava o mês', async () => {
    const { db, de, ordem, controle } = criarDb({ ...ESTADO_NORMAL, [CONTROLE_RELEITURA_MENSAL]: '2026-11' })
    const r = await rodar(db, criarCliente().cliente)
    expect(de('monde_vp_marcar_dias')[0].args).toEqual({ p_de: '2023-01-01', p_ate: '2026-12-03', p_motivo: 'mensal' })
    const o = ordem()
    expect(o.indexOf('monde_vp_marcar_dias')).toBeLessThan(o.indexOf(`set:${CONTROLE_RELEITURA_MENSAL}`))
    expect(controle.get(CONTROLE_RELEITURA_MENSAL)).toBe('2026-12')
    expect(r.releitura_mensal).toBe(true)
    expect(r.cobertura_inicial).toBe(false)
  })

  it('mesmo mês: não marca nada', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL)
    await rodar(db, criarCliente().cliente)
    expect(de('monde_vp_marcar_dias')).toHaveLength(0)
  })

  it('releitura ausente (queda entre os dois sets) conta como diferente do mês corrente', async () => {
    const { db, de } = criarDb({ [CONTROLE_COBERTURA]: '2023-01-01', [CONTROLE_CHECKPOINT]: '2026-12-03T10:00:00' })
    await rodar(db, criarCliente().cliente)
    expect(de('monde_vp_marcar_dias')[0].args.p_motivo).toBe('mensal')
  })
})

describe('c — descoberta por updated_since', () => {
  it('lê por cursor com folga de 5 min, registra tudo de uma vez e só então avança o checkpoint', async () => {
    const { db, de, ordem, controle } = criarDb(ESTADO_NORMAL)
    const { cliente, listar } = criarCliente({
      alteradas: (_d, cursor) => cursor === null
        ? pag([cabecalho('a', '101'), cabecalho('b', '102', '2026-12-01', 'canceled')], 'c1')
        : pag([cabecalho('b', '102', '2026-12-01', 'canceled'), cabecalho('c', '103')]),
    })
    const r = await rodar(db, cliente)

    expect(listar.mock.calls.map((c) => [c[0], c[1]])).toEqual([
      ['2026-12-03T09:55:00', null], // checkpoint 10:00:00 − 5 min
      ['2026-12-03T09:55:00', 'c1'],
    ])
    const reg = de('monde_vp_registrar_alteracoes')
    expect(reg).toHaveLength(1)
    // venda repetida entre páginas entra UMA vez (o upsert em lote não aceita a mesma chave duas vezes);
    // a cancelada entra (é alteração).
    expect(reg[0].args.p_vendas).toEqual([
      { sale_id: 'a', venda_numero: '101', sale_date: '2026-12-02', status: 'closed' },
      { sale_id: 'b', venda_numero: '102', sale_date: '2026-12-01', status: 'canceled' },
      { sale_id: 'c', venda_numero: '103', sale_date: '2026-12-02', status: 'closed' },
    ])
    // o INÍCIO da listagem (14:30 de Brasília) viaja com fuso explícito (17:30Z): limite superior da alteração
    expect(reg[0].args.p_listagem_inicio).toBe('2026-12-03T17:30:00.000Z')

    const o = ordem()
    expect(o.indexOf('monde_vp_registrar_alteracoes')).toBeLessThan(o.lastIndexOf(`set:${CONTROLE_CHECKPOINT}`))
    // novo checkpoint = instante de INÍCIO (14:30:00 de Brasília), não o fim da leitura
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T14:30:00')
    expect(r.descoberta).toMatchObject({ completa: true, paginas: 2, vendas: 3, dias_marcados: 2, checkpoint: '2026-12-03T14:30:00' })
  })

  it('sem checkpoint: olha 7 dias para trás', async () => {
    const { db, de } = criarDb({ [CONTROLE_COBERTURA]: '2023-01-01', [CONTROLE_RELEITURA_MENSAL]: '2026-12' })
    const { cliente, listar } = criarCliente({ alteradas: () => pag([cabecalho('a', '101')]) })
    await rodar(db, cliente)
    expect(listar.mock.calls[0][0]).toBe('2026-11-26T14:30:00')
    expect(de('monde_vp_registrar_alteracoes')[0].args.p_listagem_inicio).toBe('2026-12-03T17:30:00.000Z')
  })

  it('listagem vazia: não chama o registro, mas avança o checkpoint', async () => {
    const { db, de, controle } = criarDb(ESTADO_NORMAL)
    await rodar(db, criarCliente().cliente)
    expect(de('monde_vp_registrar_alteracoes')).toHaveLength(0)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T14:30:00')
  })

  it('TETO de páginas: estourou ⇒ não registra, não avança o checkpoint e marca erro (as pendências seguem)', async () => {
    const { db, de, controle } = criarDb(ESTADO_NORMAL)
    const { cliente, listar } = criarCliente({ alteradas: (_d, c) => pag([cabecalho(`id${c ?? 0}`, '1')], `c${(c ?? '0') + 1}`) })
    const r = await rodar(db, cliente, { tetoPaginasDescoberta: 3 })
    expect(listar).toHaveBeenCalledTimes(3)
    expect(de('monde_vp_registrar_alteracoes')).toHaveLength(0)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T10:00:00')
    expect(r.descoberta.completa).toBe(false)
    expect(r.erros.join(' ')).toMatch(/mais de 3 páginas/)
    expect(de('monde_vp_pendencias')).toHaveLength(1)
  })

  it('orçamento esgotado no meio: nada registrado, checkpoint intacto, tick encerra sem erro nem pendências', async () => {
    const { db, de, controle } = criarDb(ESTADO_NORMAL)
    const { cliente } = criarCliente({ alteradas: (_d, c) => (c === null ? pag([cabecalho('a', '101')], 'c1') : new OrcamentoEsgotado()) })
    const r = await rodar(db, cliente)
    expect(de('monde_vp_registrar_alteracoes')).toHaveLength(0)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T10:00:00')
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
    expect(de('monde_vp_pendencias')).toHaveLength(0)
  })

  it('cabeçalho sem id ou sem data ABORTA a descoberta (pular perderia alteração) e não avança', async () => {
    const { db, de, controle } = criarDb(ESTADO_NORMAL)
    const ruim = { ...cabecalho('a', '101'), id: null }
    const { cliente } = criarCliente({ alteradas: () => pag([ruim]) })
    const r = await rodar(db, cliente)
    expect(r.erros.join(' ')).toMatch(/cabeçalho inválido/)
    expect(de('monde_vp_registrar_alteracoes')).toHaveLength(0)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T10:00:00')
    const semData = { ...cabecalho('b', '102'), sale_date: '' }
    const r2 = await rodar(criarDb(ESTADO_NORMAL).db, criarCliente({ alteradas: () => pag([semData]) }).cliente)
    expect(r2.erros.join(' ')).toMatch(/cabeçalho inválido/)
  })

  it('has_next_page sem next_cursor lança em vez de laço infinito', async () => {
    const { db } = criarDb(ESTADO_NORMAL)
    const { cliente } = criarCliente({ alteradas: () => ({ data: [], pagination: { has_next_page: true, next_cursor: null } }) })
    const r = await rodar(db, cliente)
    expect(r.erros.join(' ')).toMatch(/has_next_page sem next_cursor/)
    expect(r.descoberta.completa).toBe(false)
  })

  it('falha do registro no banco: checkpoint NÃO avança', async () => {
    const { db, controle } = criarDb(ESTADO_NORMAL, { monde_vp_registrar_alteracoes: () => new Error('boom') })
    const { cliente } = criarCliente({ alteradas: () => pag([cabecalho('a', '101')]) })
    const r = await rodar(db, cliente)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T10:00:00')
    expect(r.erros.join(' ')).toMatch(/monde_vp_registrar_alteracoes falhou/)
  })

  it('API fora do ar (ErroTransitorio) encerra o tick com erro, sem tocar no checkpoint', async () => {
    const { db, de, controle } = criarDb(ESTADO_NORMAL)
    const { cliente } = criarCliente({ alteradas: () => new ErroTransitorio(503, 'sales') })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(controle.get(CONTROLE_CHECKPOINT)).toBe('2026-12-03T10:00:00')
    expect(de('monde_vp_pendencias')).toHaveLength(0)
  })
})

describe('d — pendências', () => {
  const handlers = { monde_vp_pendencias: () => FAIXAS }

  it('lê cada faixa (mais recente primeiro), transforma e substitui o intervalo', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente, relatorio } = criarCliente({
      relatorio: (d) => pag(d === '2026-12-01' ? [linha('a1', '2026-12-01'), linha('a2', '2026-12-03', 250.5, 25)] : [linha('b1', '2026-11-11')]),
    })
    const r = await rodar(db, cliente)
    expect(relatorio.mock.calls.map((c) => [c[0], c[1], c[2]])).toEqual([
      ['2026-12-01', '2026-12-03', null], ['2026-11-10', '2026-11-12', null],
    ])
    const sub = de('monde_vp_substituir_intervalo')
    expect(sub).toHaveLength(2)
    expect(sub[0].args).toMatchObject({ p_de: '2026-12-01', p_ate: '2026-12-03' })
    const linhas = sub[0].args.p_linhas as { produto_venda_id: string; valor_total: number; produto: string; setor_macro: string }[]
    expect(linhas.map((l) => l.produto_venda_id)).toEqual(['a1', 'a2'])
    expect(linhas[1].valor_total).toBe(250.5)
    expect(linhas[0].produto).toBe('Hotel') // aparado
    expect(linhas[0].setor_macro).toBe('Lazer')
    // p_inicio_leitura: o instante ANTES da leitura, com fuso explícito (Z), sem recuo
    expect(sub[0].args.p_inicio_leitura).toBe('2026-12-03T17:30:00.000Z')
    expect(r).toMatchObject({ faixas_lidas: 2, faixas_pendentes: 0, linhas: 3, erros: [], orcamento_esgotado: false })
  })

  it('pagina a faixa por cursor e junta as páginas', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, { monde_vp_pendencias: () => [FAIXAS[0]] })
    const { cliente, relatorio } = criarCliente({
      relatorio: (_d, _a, c) => (c === null ? pag([linha('a1', '2026-12-01')], 'c1') : pag([linha('a2', '2026-12-02')])),
    })
    const r = await rodar(db, cliente)
    expect(relatorio.mock.calls.map((c) => c[2])).toEqual([null, 'c1'])
    expect((de('monde_vp_substituir_intervalo')[0].args.p_linhas as unknown[]).length).toBe(2)
    expect(r.paginas).toBe(3) // 1 da descoberta + 2 do relatório
  })

  it('faixa SEM linhas ainda substitui o intervalo (é assim que a venda cancelada sai e a pendência limpa)', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, { monde_vp_pendencias: () => [FAIXAS[0]] })
    const r = await rodar(db, criarCliente().cliente)
    const sub = de('monde_vp_substituir_intervalo')
    expect(sub).toHaveLength(1)
    expect(sub[0].args.p_linhas).toEqual([])
    expect(r.faixas_lidas).toBe(1)
  })

  it('ORÇAMENTO esgotado no meio da faixa: descarta a faixa, mantém a anterior e encerra SEM erro', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente } = criarCliente({
      relatorio: (d, _a, c) => {
        if (d === '2026-12-01') return pag([linha('a1', '2026-12-01')])
        return c === null ? pag([linha('b1', '2026-11-11')], 'c1') : new OrcamentoEsgotado()
      },
    })
    const r = await rodar(db, cliente)
    const sub = de('monde_vp_substituir_intervalo')
    expect(sub).toHaveLength(1)
    expect(sub[0].args.p_de).toBe('2026-12-01')
    expect(r).toMatchObject({ faixas_lidas: 1, faixas_pendentes: 1, orcamento_esgotado: true, erros: [] })
  })

  it('sem orçamento antes de começar a faixa: não lê', async () => {
    const { db } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente, relatorio } = criarCliente({ resta: () => 0 })
    const r = await rodar(db, cliente)
    expect(relatorio).not.toHaveBeenCalled()
    expect(r).toMatchObject({ orcamento_esgotado: true, faixas_lidas: 0, faixas_pendentes: 2 })
  })

  it('TETO de páginas por faixa: erro, nada gravado, a próxima faixa segue', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente } = criarCliente({
      relatorio: (d, _a, c) => (d === '2026-12-01'
        ? pag([linha(`x${c ?? 0}`, '2026-12-01')], `c${c ?? 0}x`)
        : pag([linha('b1', '2026-11-11')])),
    })
    const r = await rodar(db, cliente, { tetoPaginasFaixa: 2 })
    expect(r.erros.join(' ')).toMatch(/faixa 2026-12-01\.\.2026-12-03: mais de 2 páginas/)
    const sub = de('monde_vp_substituir_intervalo')
    expect(sub).toHaveLength(1)
    expect(sub[0].args.p_de).toBe('2026-11-10')
    expect(r).toMatchObject({ faixas_lidas: 1, faixas_pendentes: 1 })
  })

  it('guarda de data fora do intervalo: faixa abortada sem gravar; a próxima segue', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente } = criarCliente({
      relatorio: (d) => pag(d === '2026-12-01' ? [linha('a1', '2026-12-01'), linha('a2', '2026-05-05')] : [linha('b1', '2026-11-11')]),
    })
    const r = await rodar(db, cliente)
    expect(r.erros.join(' ')).toMatch(/fora do intervalo pedido/)
    expect(de('monde_vp_substituir_intervalo')).toHaveLength(1)
    expect(de('monde_vp_substituir_intervalo')[0].args.p_de).toBe('2026-11-10')
  })

  it('linha sem commission: faixa abortada (permissão perdida), nada gravado', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, { monde_vp_pendencias: () => [FAIXAS[0]] })
    const { commission, ...semComissao } = linha('a1', '2026-12-01')
    void commission
    const r = await rodar(db, criarCliente({ relatorio: () => pag([semComissao]) }).cliente)
    expect(r.erros.join(' ')).toMatch(/commission/)
    expect(de('monde_vp_substituir_intervalo')).toHaveLength(0)
  })

  it('id repetido entre páginas da faixa aborta', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, { monde_vp_pendencias: () => [FAIXAS[0]] })
    const { cliente } = criarCliente({
      relatorio: (_d, _a, c) => pag([linha('a1', '2026-12-01')], c === null ? 'c1' : null),
    })
    const r = await rodar(db, cliente)
    expect(r.erros.join(' ')).toMatch(/repetido/)
    expect(de('monde_vp_substituir_intervalo')).toHaveLength(0)
  })

  it('API fora do ar numa faixa encerra o tick (as outras repetiriam o mesmo erro)', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, handlers)
    const { cliente, relatorio } = criarCliente({ relatorio: () => new ErroTransitorio(502, 'sales_by_products') })
    const r = await rodar(db, cliente)
    expect(relatorio).toHaveBeenCalledTimes(1)
    expect(de('monde_vp_substituir_intervalo')).toHaveLength(0)
    expect(r.erros).toHaveLength(1)
  })

  it('o banco gravar diferente do que foi enviado vira erro (contagem e somas em centavos)', async () => {
    const { db } = criarDb(ESTADO_NORMAL, {
      monde_vp_pendencias: () => [FAIXAS[0]],
      monde_vp_substituir_intervalo: () => ({ removidas: 0, inseridas: 1, soma_valor_total: 99.99, soma_receitas: 10 }),
    })
    const { cliente } = criarCliente({ relatorio: () => pag([linha('a1', '2026-12-01')]) })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/soma_valor_total enviado 10000 centavos, gravado 9999/)
  })

  it('sem campoSetor injetado, resolve o id pelo nome em /custom_fields', async () => {
    const { db, de } = criarDb(ESTADO_NORMAL, { monde_vp_pendencias: () => [FAIXAS[0]] })
    const { cliente } = criarCliente({ relatorio: () => pag([linha('a1', '2026-12-01')]) })
    await executarCargaVendasProduto({ db, cliente, agora })
    const l = (de('monde_vp_substituir_intervalo')[0].args.p_linhas as { setor: string }[])[0]
    expect(l.setor).toBe('Lazer')
  })
})
