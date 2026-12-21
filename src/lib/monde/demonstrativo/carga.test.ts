import { describe, it, expect, vi } from 'vitest'

// carga.ts importa `client` (server-only) — mock vazio, como em vendas-produto/carga.test.ts.
vi.mock('server-only', () => ({}))

import { OrcamentoEsgotado, ErroMonde, ErroTransitorio, ErroFormato, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import {
  executarLeiturasDemonstrativo, CONTROLE_REEMB_PASSADA, CONTROLE_REEMB_CURSOR, CONTROLE_REEMB_PAGINAS,
  CONTROLE_REEMB_WEBHOOK_DESDE, CONTROLE_REEMB_PASSADA_COMPLETA_EM,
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
          return { data: { gravados: n, novos: n, mudados: 0, inalterados: 0 }, error: null }
        }
        case 'monde_dem_reembolso_pendencias': return { data: { ids: [], total: 0 }, error: null }
        case 'monde_dem_reembolso_aplicar': {
          const n = (args.p_itens as unknown[]).length
          const x = (args.p_excluidos as unknown[]).length
          return { data: { novos: n, mudados: 0, inalterados: 0, removidos: x, pendencias_limpas: n + x }, error: null }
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
  /** `GET /refunds/{id}`: objeto = 200, `null` = 404, Error = falha. */
  reembolso?: (id: string) => Record<string, unknown> | null | Error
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
  const reembolsoPorId = vi.fn(async (id: string) => {
    const r = (f.reembolso ?? (() => null))(id)
    if (r instanceof Error) throw r
    return r
  })
  const cliente = {
    relatorioVendasDemonstrativo: relatorio,
    reembolsos,
    reembolso: reembolsoPorId,
    restaMs: f.resta ?? (() => 200_000),
  } as unknown as ClienteMonde
  return { cliente, relatorio, reembolsos, reembolsoPorId }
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

describe('passo 2 — reembolsos pelo webhook (v6.6.5)', () => {
  const ID_A = '11111111-1111-4111-8111-111111111111'
  const ID_B = '22222222-2222-4222-8222-222222222222'
  const ID_C = '33333333-3333-4333-8333-333333333333'
  const ID_D = '44444444-4444-4444-8444-444444444444'
  const pendentes = (ids: string[], total = ids.length) => ({ monde_dem_reembolso_pendencias: () => ({ ids, total }) })

  it('200 vira item, 404 e item sem issue_date viram excluídos; aplica UMA vez com o início capturado ANTES das leituras', async () => {
    const { db, de, chamadas } = criarDb({}, pendentes([ID_A, ID_B, ID_C], 7))
    const ordem: string[] = []
    const { cliente, reembolsoPorId } = criarCliente({
      reembolso: (id) => {
        ordem.push(`ler:${id}`)
        if (id === ID_A) return reembolso(id)
        if (id === ID_B) return null
        return { ...reembolso(id), issue_date: null }
      },
    })
    const r = await executarLeiturasDemonstrativo({
      db, cliente, reservaMs: RESERVA, agora: () => { ordem.push('agora'); return AGORA },
    })
    expect(reembolsoPorId).toHaveBeenCalledTimes(3)
    expect(ordem.indexOf('agora')).toBeLessThan(ordem.indexOf(`ler:${ID_A}`))
    const ap = de('monde_dem_reembolso_aplicar')
    expect(ap).toHaveLength(1)
    expect(ap[0].args.p_inicio_leitura).toBe(AGORA.toISOString())
    expect((ap[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([ID_A])
    expect(ap[0].args.p_excluidos).toEqual([ID_B, ID_C])
    const fns = chamadas.map((c) => c.fn)
    expect(fns.indexOf('monde_dem_reembolso_pendencias')).toBeLessThan(fns.indexOf('monde_dem_reembolso_aplicar'))
    expect(r.reembolsos.webhook).toEqual({ pendentes: 7, lidos: 1, excluidos: 2 })
    expect(r.erros).toEqual([])
  })

  it('ErroDemonstrativo num id não impede os outros; a mensagem leva só o id e o tipo', async () => {
    const { db, de } = criarDb({}, pendentes([ID_A, ID_B, ID_C]))
    const { cliente } = criarCliente({
      reembolso: (id) => id === ID_B ? { ...reembolso(id), refund_type: null, description: 'SEGREDO' } : reembolso(id),
    })
    const r = await rodar(db, cliente)
    expect((de('monde_dem_reembolso_aplicar')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([ID_A, ID_C])
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toContain(ID_B)
    expect(r.erros[0]).not.toContain('SEGREDO')
    expect(r.reembolsos.webhook.lidos).toBe(2)
  })

  it('API fora (transitório) para a leitura, aplica o que já leu e encerra o passo (sem passada)', async () => {
    const { db, de } = criarDb({}, pendentes([ID_A, ID_B, ID_C]))
    const { cliente, reembolsoPorId, reembolsos } = criarCliente({
      reembolso: (id) => id === ID_B ? new ErroTransitorio(503, 'refunds') : reembolso(id),
    })
    const r = await rodar(db, cliente)
    expect(reembolsoPorId).toHaveBeenCalledTimes(2)
    expect(reembolsos).not.toHaveBeenCalled()
    expect((de('monde_dem_reembolso_aplicar')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([ID_A])
    expect(r.erros[0]).toContain(ID_B)
  })

  it('OrcamentoEsgotado no meio: aplica o lido, marca orcamento_esgotado e não começa a passada', async () => {
    const { db, de } = criarDb({}, pendentes([ID_A, ID_B]))
    const { cliente, reembolsos } = criarCliente({
      reembolso: (id) => id === ID_B ? new OrcamentoEsgotado() : reembolso(id),
    })
    const r = await rodar(db, cliente)
    expect(de('monde_dem_reembolso_aplicar')).toHaveLength(1)
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
    expect(reembolsos).not.toHaveBeenCalled()
  })

  it('sem pendências não chama aplicar nem lê por id', async () => {
    const { db, de } = criarDb()
    const { cliente, reembolsoPorId } = criarCliente()
    await rodar(db, cliente)
    expect(reembolsoPorId).not.toHaveBeenCalled()
    expect(de('monde_dem_reembolso_aplicar')).toHaveLength(0)
  })

  it('pendência não lida por falta de id válido (só erros) não chama aplicar', async () => {
    const { db, de } = criarDb({}, pendentes([ID_D]))
    const { cliente } = criarCliente({ reembolso: () => ({ refund_type: 'x' }) }) // sem id
    const r = await rodar(db, cliente)
    expect(de('monde_dem_reembolso_aplicar')).toHaveLength(0)
    expect(r.erros).toHaveLength(1)
  })
})

describe('passo 2 — cadência da passada com o webhook ativo (v6.6.5)', () => {
  const WEBHOOK = { [CONTROLE_REEMB_WEBHOOK_DESDE]: '2026-12-10 09:00:00.123456-03' }
  const HA_2H = '2026-12-17 12:30:00.123456-03'   // AGORA = 17:30Z = 14:30 em -03 ⇒ 2 h antes
  const HA_30H = '2026-12-16 08:30:00.5-03'       // 30 h antes

  it('webhook ativo + passada completa há 2 h + cursor vazio ⇒ NÃO lê /refunds (passada_adiada)', async () => {
    const { db } = criarDb({ ...WEBHOOK, [CONTROLE_REEMB_PASSADA_COMPLETA_EM]: HA_2H })
    const { cliente, reembolsos } = criarCliente()
    const r = await rodar(db, cliente)
    expect(reembolsos).not.toHaveBeenCalled()
    expect(r.reembolsos.passada_adiada).toBe(true)
    expect(r.erros).toEqual([])
  })

  it('webhook ativo + passada completa há 30 h ⇒ lê a passada', async () => {
    const { db } = criarDb({ ...WEBHOOK, [CONTROLE_REEMB_PASSADA_COMPLETA_EM]: HA_30H })
    const { cliente, reembolsos } = criarCliente()
    const r = await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
    expect(r.reembolsos.passada_adiada).toBe(false)
  })

  it('sem a chave do webhook ⇒ lê como hoje, mesmo com passada completa recente', async () => {
    const { db } = criarDb({ [CONTROLE_REEMB_PASSADA_COMPLETA_EM]: HA_2H })
    const { cliente, reembolsos } = criarCliente()
    const r = await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
    expect(r.reembolsos.passada_adiada).toBe(false)
  })

  it('passada em curso (cursor preenchido) continua mesmo com webhook e passada completa recente', async () => {
    const { db } = criarDb({ ...WEBHOOK, [CONTROLE_REEMB_PASSADA_COMPLETA_EM]: HA_2H, [CONTROLE_REEMB_CURSOR]: 'k1', [CONTROLE_REEMB_PASSADA]: '4' })
    const { cliente, reembolsos } = criarCliente()
    const r = await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
    expect(reembolsos.mock.calls[0][0]).toBe('k1')
    expect(r.reembolsos.passada_adiada).toBe(false)
  })

  it('data de passada completa ilegível ⇒ trata como "sem passada recente" e lê', async () => {
    const { db } = criarDb({ ...WEBHOOK, [CONTROLE_REEMB_PASSADA_COMPLETA_EM]: 'ontem' })
    const { cliente, reembolsos } = criarCliente()
    await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
  })

  it('webhook ativo sem nenhuma passada completa registrada ⇒ lê', async () => {
    const { db } = criarDb({ ...WEBHOOK })
    const { cliente, reembolsos } = criarCliente()
    await rodar(db, cliente)
    expect(reembolsos).toHaveBeenCalledTimes(1)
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
