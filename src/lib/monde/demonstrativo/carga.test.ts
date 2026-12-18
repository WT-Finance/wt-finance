import { describe, it, expect, vi } from 'vitest'

// carga.ts importa `client` (server-only) — mock vazio, como em vendas-produto/carga.test.ts.
vi.mock('server-only', () => ({}))

import { OrcamentoEsgotado, ErroMonde, ErroTransitorio, ErroFormato, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import {
  executarLeiturasDemonstrativo, CONTROLE_REEMB_PASSADA, CONTROLE_REEMB_CURSOR, CONTROLE_REEMB_PAGINAS,
} from './carga'

const AGORA = new Date('2026-12-17T17:30:00Z')
const RESERVA = 120_000

type Pagina = { data: unknown[]; pagination: { has_next_page: boolean; next_cursor: string | null } }
const pag = (data: unknown[], proximo: string | null = null): Pagina => ({ data, pagination: { has_next_page: proximo !== null, next_cursor: proximo } })

/** Linha mínima e VÁLIDA do relatório (venda fechada, produto ativo). */
function linha(id: string, data: string, total = 100, comissao = 10) {
  return {
    id, status: 'active',
    sale: { id: `v-${id}`, number: 1000, date: data, status: 'closed' },
    product: { id: 'p1', name: 'Hotel' },
    amounts: { total_amount: total },
    commission: { commission_amount: comissao, over_amount: 0 },
  }
}
const reembolso = (id: string) => ({ id, refund_type: 'customer', amount: 50, description: 'x', issue_date: '2026-11-03', due_date: null })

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
        case 'monde_dem_venda_pendencias': return { data: [], error: null }
        case 'monde_dem_venda_substituir': {
          const ls = args.p_linhas as { comissao: number; valor_total: number }[]
          const cents = (k: 'comissao' | 'valor_total') => ls.reduce((s, l) => s + Math.round(l[k] * 100), 0)
          return { data: { removidas: 2, inseridas: ls.length, centavos_comissao: cents('comissao'), centavos_valor_total: cents('valor_total') }, error: null }
        }
        case 'monde_dem_reembolso_gravar': {
          const n = (args.p_itens as unknown[]).length
          return { data: { gravados: n, novos: n, mudados: 0 }, error: null }
        }
        case 'monde_dem_reembolso_fechar_passada': return { data: { situacao: 'ok', removidos: 0, vistos: 3, total: 3 }, error: null }
        default: return { data: null, error: { message: `rpc inesperada ${fn}` } }
      }
    },
  }
  const de = (fn: string) => chamadas.filter((c) => c.fn === fn)
  return { db, controle, chamadas, de }
}

interface ClienteFalso {
  relatorio?: (de: string, ate: string, cursor: string | null) => Pagina | Error
  reembolsos?: (cursor: string | null) => Pagina | Error
  resta?: () => number
}
function criarCliente(f: ClienteFalso = {}) {
  const relatorio = vi.fn(async (de: string, ate: string, cursor: string | null) => {
    const r = (f.relatorio ?? (() => pag([])))(de, ate, cursor)
    if (r instanceof Error) throw r
    return r
  })
  const reembolsos = vi.fn(async (cursor: string | null) => {
    const r = (f.reembolsos ?? (() => pag([])))(cursor)
    if (r instanceof Error) throw r
    return r
  })
  const cliente = {
    relatorioVendasDemonstrativo: relatorio,
    reembolsos,
    restaMs: f.resta ?? (() => 200_000),
  } as unknown as ClienteMonde
  return { cliente, relatorio, reembolsos }
}

const rodar = (db: MondeDb, cliente: ClienteMonde) =>
  executarLeiturasDemonstrativo({ db, cliente, reservaMs: RESERVA, agora: () => AGORA })

const FAIXAS = [
  { de: '2026-12-01', ate: '2026-12-03', dias: 3 },
  { de: '2026-11-10', ate: '2026-11-12', dias: 3 },
]

describe('passo 1 — faixas de vendas', () => {
  it('lê todas as páginas da faixa, substitui o intervalo com o início da leitura e confere o retorno', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => [FAIXAS[0]] })
    const { cliente, relatorio } = criarCliente({
      relatorio: (_d, _a, cursor) => cursor === null
        ? pag([linha('a', '2026-12-01', 100.5, 10), linha('b', '2026-12-02', 200, 20)], 'c1')
        : pag([linha('c', '2026-12-03', 50, 5)]),
    })
    const r = await rodar(db, cliente)
    expect(relatorio).toHaveBeenCalledTimes(2)
    expect(relatorio.mock.calls[1]).toEqual(['2026-12-01', '2026-12-03', 'c1'])
    const s = de('monde_dem_venda_substituir')
    expect(s).toHaveLength(1)
    expect(s[0].args).toMatchObject({ p_de: '2026-12-01', p_ate: '2026-12-03', p_inicio_leitura: AGORA.toISOString() })
    expect((s[0].args.p_linhas as unknown[])).toHaveLength(3)
    expect(r.vendas).toEqual({ faixas: 1, paginas: 2, inseridas: 3, removidas: 2 })
    expect(r.erros).toEqual([])
    expect(r.orcamento_esgotado).toBe(false)
  })

  it('faixa vazia também substitui (é assim que o item cancelado/removido sai)', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => [FAIXAS[0]] })
    const r = await rodar(db, criarCliente().cliente)
    expect((de('monde_dem_venda_substituir')[0].args.p_linhas as unknown[])).toEqual([])
    expect(r.vendas.faixas).toBe(1)
  })

  it('banco inseriu menos do que o enviado ⇒ erro (e o tick segue)', async () => {
    const { db } = criarDb({}, {
      monde_dem_venda_pendencias: () => [FAIXAS[0]],
      monde_dem_venda_substituir: () => ({ removidas: 0, inseridas: 0, centavos_comissao: 0, centavos_valor_total: 0 }),
    })
    const { cliente } = criarCliente({ relatorio: () => pag([linha('a', '2026-12-01')]) })
    const r = await rodar(db, cliente)
    expect(r.erros.some((e) => /inseriu 0/.test(e))).toBe(true)
    expect(r.erros.some((e) => /centavos_valor_total/.test(e))).toBe(true)
  })

  it('guarda de conteúdo numa faixa vai para erros e a próxima faixa é lida', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente } = criarCliente({
      relatorio: (d) => d === '2026-12-01' ? pag([linha('a', '2026-10-01')]) : pag([linha('b', '2026-11-11')]), // 1ª fora do intervalo
    })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/DATA|fora do intervalo/)
    expect(de('monde_dem_venda_substituir')).toHaveLength(1)
    expect(de('monde_dem_venda_substituir')[0].args.p_de).toBe('2026-11-10')
  })

  it('ErroFormato (envelope fora da forma) é erro DE FAIXA: a próxima faixa é lida e os reembolsos rodam', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, reembolsos } = criarCliente({
      relatorio: (d) => d === '2026-12-01' ? new ErroFormato('[monde:sales_by_products] formato inesperado') : pag([linha('b', '2026-11-11')]),
    })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/formato inesperado/)
    expect(de('monde_dem_venda_substituir')).toHaveLength(1)
    expect(de('monde_dem_venda_substituir')[0].args.p_de).toBe('2026-11-10')
    expect(reembolsos).toHaveBeenCalled()
  })

  it('has_next_page sem next_cursor é erro DE FAIXA (CURSOR_AUSENTE): segue para a próxima faixa e os reembolsos rodam', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, reembolsos } = criarCliente({
      relatorio: (d) => d === '2026-12-01'
        ? { data: [linha('a', '2026-12-01')], pagination: { has_next_page: true, next_cursor: null } }
        : pag([linha('b', '2026-11-11')]),
    })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/has_next_page sem next_cursor/)
    expect(de('monde_dem_venda_substituir')).toHaveLength(1)
    expect(de('monde_dem_venda_substituir')[0].args.p_de).toBe('2026-11-10')
    expect(reembolsos).toHaveBeenCalled()
  })

  it('teto de páginas estourado numa faixa é erro DE FAIXA: nada gravado dela, próxima faixa e reembolsos seguem', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, reembolsos } = criarCliente({
      relatorio: (d) => d === '2026-12-01' ? pag([linha(`x${Math.random()}`, '2026-12-01')], 'sempre') : pag([linha('b', '2026-11-11')]),
    })
    const r = await executarLeiturasDemonstrativo({ db, cliente, reservaMs: RESERVA, agora: () => AGORA, tetoPaginasFaixa: 2 })
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/mais de 2 páginas/)
    expect(de('monde_dem_venda_substituir')).toHaveLength(1)
    expect(de('monde_dem_venda_substituir')[0].args.p_de).toBe('2026-11-10')
    expect(reembolsos).toHaveBeenCalled()
  })

  it('falha de infraestrutura encerra o passo de vendas e NÃO segue para os reembolsos', async () => {
    const { db } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, reembolsos } = criarCliente({ relatorio: () => new ErroTransitorio(503, 'sales_by_products') })
    const r = await rodar(db, cliente)
    expect(r.erros).toHaveLength(1)
    expect(reembolsos).not.toHaveBeenCalled()
  })
})

describe('orçamento', () => {
  it('sem orçamento (restaMs ≤ reserva) não lê nada e marca orcamento_esgotado', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, relatorio, reembolsos } = criarCliente({ resta: () => RESERVA })
    const r = await rodar(db, cliente)
    expect(relatorio).not.toHaveBeenCalled()
    expect(reembolsos).not.toHaveBeenCalled()
    expect(de('monde_dem_venda_substituir')).toHaveLength(0)
    expect(r.orcamento_esgotado).toBe(true)
  })

  it('OrcamentoEsgotado no meio da faixa descarta a faixa (nada substituído) e para limpo', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => FAIXAS })
    const { cliente, reembolsos } = criarCliente({
      relatorio: (_d, _a, cursor) => cursor === null ? pag([linha('a', '2026-12-01')], 'c1') : (new OrcamentoEsgotado() as unknown as Pagina),
    })
    const r = await rodar(db, cliente)
    expect(de('monde_dem_venda_substituir')).toHaveLength(0)
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
    expect(reembolsos).not.toHaveBeenCalled()
  })

  it('a reserva vale também ENTRE as páginas da faixa: cruzou no meio ⇒ descarta e para', async () => {
    const { db, de } = criarDb({}, { monde_dem_venda_pendencias: () => [FAIXAS[0]] })
    let chamadas = 0
    const { cliente, relatorio } = criarCliente({
      resta: () => (chamadas++ === 0 ? 200_000 : 100_000), // 1ª checagem (faixa) ok; as seguintes já abaixo da reserva
      relatorio: () => pag([linha('a', '2026-12-01')], 'c1'),
    })
    const r = await rodar(db, cliente)
    expect(relatorio).toHaveBeenCalledTimes(1)
    expect(de('monde_dem_venda_substituir')).toHaveLength(0)
    expect(r.orcamento_esgotado).toBe(true)
  })
})

describe('passo 2 — reembolsos em ticks', () => {
  it('1º tick: lê a 1ª página, grava os itens ANTES do controle e deixa cursor/páginas guardados; passada não fecha', async () => {
    const { db, controle, chamadas } = criarDb()
    // Orçamento para UMA página: a 1ª checagem passa, a 2ª já não deixa continuar.
    let n = 0
    const { cliente, reembolsos } = criarCliente({
      reembolsos: () => pag([reembolso('r1'), reembolso('r2')], 'k1'),
      resta: () => (n++ < 1 ? 200_000 : 0),
    })
    const r = await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
    expect(reembolsos.mock.calls[0][0]).toBeNull()
    expect(controle.get(CONTROLE_REEMB_CURSOR)).toBe('k1')
    expect(controle.get(CONTROLE_REEMB_PAGINAS)).toBe('1')
    const ordem = chamadas.map((c) => (c.fn === 'monde_ingest_control_set' ? `set:${String(c.args.p_chave)}` : c.fn))
    expect(ordem.indexOf('monde_dem_reembolso_gravar')).toBeLessThan(ordem.indexOf(`set:${CONTROLE_REEMB_CURSOR}`))
    expect(r.reembolsos).toMatchObject({ paginas: 1, itens: 2, passada: 1, passada_concluida: null })
    expect(r.orcamento_esgotado).toBe(true)
  })

  it('2º tick: retoma do cursor, lê a última página e FECHA a passada (passada+1, cursor e páginas zerados)', async () => {
    const { db, controle, de } = criarDb({ [CONTROLE_REEMB_PASSADA]: '1', [CONTROLE_REEMB_CURSOR]: 'k1', [CONTROLE_REEMB_PAGINAS]: '1' })
    const { cliente, reembolsos } = criarCliente({ reembolsos: () => pag([reembolso('r3')]) })
    const r = await rodar(db, cliente)
    expect(reembolsos.mock.calls[0][0]).toBe('k1')
    expect(de('monde_dem_reembolso_gravar')[0].args.p_passada).toBe(1)
    expect(de('monde_dem_reembolso_fechar_passada')[0].args).toEqual({ p_passada: 1, p_paginas: 2 })
    expect(controle.get(CONTROLE_REEMB_PASSADA)).toBe('2')
    expect(controle.get(CONTROLE_REEMB_CURSOR)).toBe('')
    expect(controle.get(CONTROLE_REEMB_PAGINAS)).toBe('0')
    expect(r.reembolsos).toMatchObject({ passada: 2, passada_concluida: 1, fechamento: { situacao: 'ok' } })
    expect(r.erros).toEqual([])
  })

  it('reembolso repetido (na página e entre páginas) não trava a passada: vale o último, `duplicados` conta', async () => {
    const { db, de } = criarDb()
    const { cliente } = criarCliente({
      reembolsos: (cursor) => cursor === null
        ? pag([reembolso('r1'), reembolso('r2'), reembolso('r1')], 'k1')
        : pag([reembolso('r2'), reembolso('r3')]),
    })
    const r = await rodar(db, cliente)
    const gravados = de('monde_dem_reembolso_gravar').map((c) => (c.args.p_itens as { id: string }[]).map((i) => i.id))
    expect(gravados).toEqual([['r1', 'r2'], ['r2', 'r3']]) // 1ª página sem o repetido; r2 reenviado na 2ª (versão mais nova)
    expect(r.reembolsos).toMatchObject({ paginas: 2, duplicados: 2, passada_concluida: 1 })
    expect(r.erros).toEqual([])
  })

  it('fechamento "encolheu" registra erro mas a passada segue (a guarda é do banco)', async () => {
    const { db, controle } = criarDb({}, { monde_dem_reembolso_fechar_passada: () => ({ situacao: 'encolheu', vistos: 1, total: 100 }) })
    const { cliente } = criarCliente({ reembolsos: () => pag([reembolso('r1')]) })
    const r = await rodar(db, cliente)
    expect(r.erros.some((e) => /encolheu/.test(e))).toBe(true)
    expect(controle.get(CONTROLE_REEMB_PASSADA)).toBe('2')
  })

  it('cursor recusado (4xx no meio da passada): zera cursor e páginas, mantém o nº da passada, registra erro', async () => {
    const { db, controle } = criarDb({ [CONTROLE_REEMB_PASSADA]: '3', [CONTROLE_REEMB_CURSOR]: 'velho', [CONTROLE_REEMB_PAGINAS]: '40' })
    const { cliente, reembolsos } = criarCliente({ reembolsos: () => new ErroMonde(400, 'refunds') })
    const r = await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
    expect(controle.get(CONTROLE_REEMB_CURSOR)).toBe('')
    expect(controle.get(CONTROLE_REEMB_PAGINAS)).toBe('0')
    expect(controle.get(CONTROLE_REEMB_PASSADA)).toBe('3')
    expect(r.erros[0]).toMatch(/cursor recusado.*HTTP 400.*passada 3/)
  })

  it('4xx SEM cursor (1ª página) e falha transitória NÃO zeram nada: só erro', async () => {
    const a = criarDb()
    const ra = await rodar(a.db, criarCliente({ reembolsos: () => new ErroMonde(403, 'refunds') }).cliente)
    expect(ra.erros[0]).toMatch(/HTTP 403/)
    expect(a.chamadas.some((c) => c.fn === 'monde_ingest_control_set')).toBe(false)

    const b = criarDb({ [CONTROLE_REEMB_CURSOR]: 'k' })
    const rb = await rodar(b.db, criarCliente({ reembolsos: () => new ErroTransitorio(429, 'refunds') }).cliente)
    expect(rb.erros).toHaveLength(1)
    expect(b.controle.get(CONTROLE_REEMB_CURSOR)).toBe('k')
  })

  it('OrcamentoEsgotado da API na página: para limpo, sem erro, página não gravada', async () => {
    const { db, de } = criarDb()
    const { cliente } = criarCliente({ reembolsos: () => new OrcamentoEsgotado() as unknown as Pagina })
    const r = await rodar(db, cliente)
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
    expect(de('monde_dem_reembolso_gravar')).toHaveLength(0)
  })

  it('nunca lança: erro de RPC vira erros[]', async () => {
    const { db } = criarDb({}, { monde_dem_venda_pendencias: () => new Error('banco fora') })
    const r = await rodar(db, criarCliente().cliente)
    expect(r.erros[0]).toMatch(/monde_dem_venda_pendencias falhou/)
  })
})
