import { describe, it, expect, vi } from 'vitest'

// ingest.ts importa ./client (que é `import 'server-only'`): fora do bundle Next o marker lança por
// design — mock vazio, mesmo padrão dos testes de email/asaas.
vi.mock('server-only', () => ({}))

import {
  varrerCabecalhos, varrerAlteradas, sincronizar, CONTROLE_ALTERADAS, drenarFila, bloqueioDaApuracao, linhaDeCabecalho, corteDoDia,
  type MondeDb, type ResultadoVarredura,
} from './ingest'
import { OrcamentoEsgotado, ErroMonde, ErroTransitorio, type ClienteMonde } from './client'
import { CacheNomes } from './nomes'

// Tudo SINTÉTICO (ids e nomes inventados).

/** Banco falso: registra a ordem das chamadas e responde por função. */
function bancoFalso(respostas: Record<string, (args: Record<string, unknown> | undefined) => unknown> = {}) {
  const chamadas: { fn: string; args?: Record<string, unknown> }[] = []
  const db: MondeDb = {
    rpc: async (fn, args) => {
      chamadas.push({ fn, args })
      const r = respostas[fn]
      try {
        return { data: r ? r(args) : null, error: null }
      } catch (e) {
        return { data: null, error: { message: (e as Error).message } } // resposta que lança = erro do banco
      }
    },
  }
  return { db, chamadas, ordem: () => chamadas.map((c) => c.fn) }
}

function cab(n: number, criado: string, extra: Record<string, unknown> = {}) {
  return { id: `sale-${n}`, sale_number: String(n), sale_date: criado.slice(0, 10), created_at: criado, status: 'closed', totals: { final_amount: 1 }, ...extra }
}
function pagina(data: unknown[], next: string | null) {
  return { data, pagination: { has_next_page: next !== null, next_cursor: next } }
}

function detalhe(n: number) {
  const raw = {
    id: `sale-${n}`, sale_number: n, sale_date: '2026-10-01', status: 'closed',
    payer: { id: 'p1' }, seller: { id: 'p1' }, intermediary: null,
    custom_fields: [{ id: 7, value: 'Lazer' }],
    totals: { final_amount: 100, revenue: 10 },
    hotels: [{ id: `h${n}`, status: 'active', supplier: { id: 'p1' }, totals: { amount: 100 }, passengers: [] }],
  }
  return raw
}

const REGISTRAR = () => ({ registrados: 1, novos: 1, pendentes: 1, agora: '2026-10-05T12:00:00-03:00' })

describe('linhaDeCabecalho', () => {
  it('monta a linha do registrar a partir do cabeçalho da lista', () => {
    expect(linhaDeCabecalho(cab(10, '2026-10-01T09:00:00') as never)).toEqual({
      sale_id: 'sale-10', venda_numero: '10', data_venda: '2026-10-01', criado_monde: '2026-10-01T09:00:00',
      status: 'closed', totais: { final_amount: 1 },
    })
  })
  it('sem id, data ou criação ⇒ null (não registrável — conta como inválido)', () => {
    expect(linhaDeCabecalho(cab(10, '2026-10-01T09:00:00', { id: null }) as never)).toBeNull()
    expect(linhaDeCabecalho(cab(10, '2026-10-01T09:00:00', { sale_date: '' }) as never)).toBeNull()
    expect(linhaDeCabecalho(cab(10, '2026-10-01T09:00:00', { created_at: '' }) as never)).toBeNull()
  })
})

describe('varrerCabecalhos — corte por CRIAÇÃO (a lista da v3 vem desc por created_at)', () => {
  it('para na página cuja ÚLTIMA venda foi criada antes do corte; registra tudo; guarda o instante do banco', async () => {
    const { db, chamadas } = bancoFalso({ monde_cabecalho_registrar: REGISTRAR })
    const paginas = [
      pagina([cab(3, '2026-10-05T10:00:00'), cab(2, '2026-10-01T10:00:00')], 'c2'),
      // Data de venda ANTIGA, criada dentro da janela: o corte por sale_date a perderia (venda 74632).
      pagina([cab(1, '2026-09-30T10:00:00', { sale_date: '2026-08-01' }), cab(0, '2026-09-20T10:00:00')], 'c3'),
      pagina([cab(-1, '2026-09-10T10:00:00')], null),
    ]
    const cliente = { listarVendas: vi.fn(async () => paginas.shift()) } as unknown as ClienteMonde
    const r = await varrerCabecalhos(db, cliente, { corte: corteDoDia('2026-09-28') })
    expect(r.paginas).toBe(2)
    expect(r.chegou_no_corte).toBe(true)
    expect(r.inicio_banco).toBe('2026-10-05T12:00:00-03:00')
    const registrados = chamadas.flatMap((c) => (c.args?.p_cabecalhos as { venda_numero: string }[]) ?? [])
    expect(registrados.map((l) => l.venda_numero)).toEqual(['3', '2', '1', '0'])
  })

  it('linha sem id conta como INVÁLIDA (bloqueia a cura depois) e não é registrada', async () => {
    const { db } = bancoFalso({ monde_cabecalho_registrar: REGISTRAR })
    const cliente = { listarVendas: async () => pagina([cab(1, '2026-10-05T10:00:00', { id: null }), cab(2, '2026-09-01T10:00:00')], null) } as unknown as ClienteMonde
    const r = await varrerCabecalhos(db, cliente, { corte: corteDoDia('2026-09-28') })
    expect(r.invalidos).toBe(1)
  })

  it('orçamento acabou no meio: devolve o que leu, com chegou_no_corte=false e o cursor', async () => {
    const { db } = bancoFalso({ monde_cabecalho_registrar: REGISTRAR })
    let n = 0
    const cliente = {
      listarVendas: async () => { if (n++ === 0) return pagina([cab(5, '2026-10-05T10:00:00')], 'proximo'); throw new OrcamentoEsgotado() },
    } as unknown as ClienteMonde
    const r = await varrerCabecalhos(db, cliente, { corte: corteDoDia('2026-01-01') })
    expect(r).toMatchObject({ paginas: 1, chegou_no_corte: false, cursor_final: 'proximo' })
  })
})

describe('varrerAlteradas — incremental por updated_since (v6.6.0)', () => {
  // 2026-10-05T15:00:00Z = 12:00:00 em Brasília (UTC-3)
  const AGORA = () => new Date('2026-10-05T15:00:00Z')
  const base = (extra: Record<string, (a: Record<string, unknown> | undefined) => unknown> = {}) =>
    bancoFalso({ monde_ingest_control_get: () => null, monde_cabecalho_registrar: REGISTRAR, monde_cabecalho_invalidar: () => 1, ...extra })
  const clienteCom = (fn: (desde: string, cursor: string | null) => Promise<unknown>) =>
    ({ listarAlteradasDesde: vi.fn(fn) }) as unknown as ClienteMonde & { listarAlteradasDesde: ReturnType<typeof vi.fn> }

  it('sem checkpoint: desde = agora − 7 dias; lista até has_next_page=false, registra, invalida por número e avança o checkpoint', async () => {
    const { db, chamadas, ordem } = base()
    const paginas = [pagina([cab(1, '2026-10-01T09:00:00')], 'c2'), pagina([cab(2, '2026-10-02T09:00:00')], null)]
    const cliente = clienteCom(async () => paginas.shift())
    const r = await varrerAlteradas(db, cliente, { agora: AGORA })
    expect(cliente.listarAlteradasDesde.mock.calls[0]).toEqual(['2026-09-28T12:00:00', null])
    expect(cliente.listarAlteradasDesde.mock.calls[1]).toEqual(['2026-09-28T12:00:00', 'c2'])
    expect(r).toMatchObject({ paginas: 2, alteradas: 2, chegou_no_corte: true, checkpoint: '2026-10-05T12:00:00' })
    const invalidar = chamadas.find((c) => c.fn === 'monde_cabecalho_invalidar')!
    expect(invalidar.args).toEqual({ p_numeros: ['1', '2'] })
    const set = chamadas.find((c) => c.fn === 'monde_ingest_control_set')!
    expect(set.args).toEqual({ p_chave: CONTROLE_ALTERADAS, p_valor: '2026-10-05T12:00:00' })
    // checkpoint por ÚLTIMO: depois de registrar e invalidar
    expect(ordem().indexOf('monde_ingest_control_set')).toBeGreaterThan(ordem().indexOf('monde_cabecalho_invalidar'))
  })

  it('com checkpoint: recomeça 5 min ANTES dele', async () => {
    const { db } = base({ monde_ingest_control_get: () => '2026-10-05T11:45:00' })
    const cliente = clienteCom(async () => pagina([], null))
    const r = await varrerAlteradas(db, cliente, { agora: AGORA })
    expect(cliente.listarAlteradasDesde.mock.calls[0][0]).toBe('2026-10-05T11:40:00')
    expect(r.checkpoint).toBe('2026-10-05T12:00:00') // lista vazia também avança: a listagem terminou
  })

  it('TETO de páginas: erro, nada registrado/invalidado e checkpoint intacto', async () => {
    const { db, ordem } = base()
    const cliente = clienteCom(async () => pagina([cab(1, '2026-10-01T09:00:00')], 'mais'))
    await expect(varrerAlteradas(db, cliente, { agora: AGORA, tetoPaginas: 3 })).rejects.toThrow(/mais de 3 páginas/)
    expect(ordem()).not.toContain('monde_cabecalho_registrar')
    expect(ordem()).not.toContain('monde_cabecalho_invalidar')
    expect(ordem()).not.toContain('monde_ingest_control_set')
  })

  it('orçamento esgotado no meio: não registra, não invalida, não avança', async () => {
    const { db, ordem } = base()
    let n = 0
    const cliente = clienteCom(async () => { if (n++ === 0) return pagina([cab(1, '2026-10-01T09:00:00')], 'c2'); throw new OrcamentoEsgotado() })
    const r = await varrerAlteradas(db, cliente, { agora: AGORA })
    expect(r).toMatchObject({ chegou_no_corte: false, checkpoint: null, paginas: 1 })
    expect(ordem()).not.toContain('monde_cabecalho_registrar')
    expect(ordem()).not.toContain('monde_ingest_control_set')
  })

  it('linha sem id: registra as válidas mas NÃO avança o checkpoint', async () => {
    const { db, ordem } = base()
    const cliente = clienteCom(async () => pagina([cab(1, '2026-10-01T09:00:00'), cab(2, '2026-10-01T09:00:00', { id: null })], null))
    const logs: string[] = []
    const r = await varrerAlteradas(db, cliente, { agora: AGORA, onLog: (m) => logs.push(m) })
    expect(r).toMatchObject({ invalidos: 1, alteradas: 1, chegou_no_corte: false, checkpoint: null })
    expect(ordem()).not.toContain('monde_ingest_control_set')
    // o aviso identifica a linha recusada (o operador precisa achar a venda no Monde)
    expect(logs.find((m) => m.startsWith('ATENÇÃO'))).toMatch(/id=\? nº=2 /)
  })

  it('sincronizar com porAlteracao: venda de cabeçalho igual entra na fila (invalidada) e o varrerCabecalhos não é usado', async () => {
    const banco = bancoFalso({
      monde_ingest_control_get: () => null, monde_cabecalho_registrar: REGISTRAR, monde_cabecalho_invalidar: () => 1,
      monde_catalogo_obter: () => ({ k: { nome: 'x' } }),
      monde_cabecalho_fila: () => [],
    })
    const cliente = {
      listarAlteradasDesde: vi.fn(async () => pagina([cab(7, '2026-10-01T09:00:00')], null)),
      listarVendas: vi.fn(),
      camposPersonalizados: async () => ({ data: [{ id: 7, name: 'Setor' }] }),
      metricas: { chamadas: 0, c429: 0 },
    } as unknown as ClienteMonde
    const r = await sincronizar(banco.db, cliente, { corte: '2026-01-01T00:00:00', revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z', porAlteracao: { agora: AGORA } })
    expect((cliente.listarVendas as unknown as ReturnType<typeof vi.fn>)).not.toHaveBeenCalled()
    expect(r.varredura.chegou_no_corte).toBe(true)
    expect(banco.ordem()).toContain('monde_cabecalho_invalidar')
    expect(banco.ordem().indexOf('monde_cabecalho_invalidar')).toBeLessThan(banco.ordem().indexOf('monde_cabecalho_fila'))
  })
})

describe('drenarFila', () => {
  const CAMPOS = { campoSetor: 7, campoVendedorWeddings: 11 }
  const fila = [1, 2, 3].map((n) => ({ sale_id: `sale-${n}`, venda_numero: String(n), cabecalho_hash: `h${n}`, motivo: 'pendente' }))

  function montar(
    detalheVenda: (id: string) => Promise<unknown>,
    pessoa: () => Promise<unknown> = async () => ({ id: 'p1', name: 'Fulano' }),
    lote: (a: Record<string, unknown> | undefined) => unknown = () => null,
  ) {
    const banco = bancoFalso({
      monde_cabecalho_fila: () => fila,
      monde_pessoa_obter: () => ({}),
      monde_ingest_lote: lote,
      monde_ingest_promover: () => ({ ok: true, inseridas: 1, atualizadas: 0, ignoradas: 0, itens: 1 }),
      monde_cabecalho_marcar: (a) => (a?.p_resultados as unknown[]).length,
    })
    const cliente = {
      detalheVenda: vi.fn(async (id: string) => {
        const raw = await detalheVenda(id)
        const { zVendaDetalhe } = await import('./schemas')
        return { detalhe: zVendaDetalhe.parse(raw), raw }
      }),
      pessoa: vi.fn(pessoa),
      produto: vi.fn(async () => null),
    } as unknown as ClienteMonde
    return { ...banco, cliente, nomes: new CacheNomes(banco.db, cliente) }
  }

  it('promove ANTES de marcar; erro de detalhe vira classificação "erro" com o hash da fila', async () => {
    const m = montar(async (id) => { if (id === 'sale-2') throw new ErroMonde(404, 'sale'); return detalhe(Number(id.split('-')[1])) })
    const r = await drenarFila(m.db, m.cliente, m.nomes, CAMPOS, { limite: 10, revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z' })
    expect(r).toMatchObject({ lidas: 2, espelhadas: 2, erros: 1, parada: null })
    const ordem = m.ordem()
    expect(ordem.indexOf('monde_ingest_promover')).toBeLessThan(ordem.indexOf('monde_cabecalho_marcar'))
    const marcados = m.chamadas.find((c) => c.fn === 'monde_cabecalho_marcar')!.args!.p_resultados as { sale_id: string; classificacao: string; lido_hash: string }[]
    expect(marcados.find((x) => x.sale_id === 'sale-2')).toMatchObject({ classificacao: 'erro', lido_hash: 'h2' })
    expect(marcados.filter((x) => x.classificacao === 'espelhada').map((x) => x.lido_hash)).toEqual(['h1', 'h3'])
  })

  it('orçamento acaba resolvendo um nome NOVO: o bloco inteiro volta para a fila (nada promovido nem marcado)', async () => {
    const m = montar(async (id) => detalhe(Number(id.split('-')[1])), async () => { throw new OrcamentoEsgotado() })
    const r = await drenarFila(m.db, m.cliente, m.nomes, CAMPOS, { limite: 10, revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z' })
    expect(r.parada).toBe('orcamento')
    expect(m.ordem()).not.toContain('monde_ingest_promover')
    expect(m.ordem()).not.toContain('monde_cabecalho_marcar')
  })

  // 429/5xx/rede persistentes são da API: param o tick sem marcar nada como erro (marcar zeraria o
  // lido_hash de vendas corretas e bloquearia a cura por um soluço da API).
  it('instabilidade da API no detalhe PARA o tick: só o que já foi lido é gravado; nada vira "erro"', async () => {
    const m = montar(async (id) => { if (id === 'sale-2') throw new ErroTransitorio(503, 'sale'); return detalhe(Number(id.split('-')[1])) })
    const r = await drenarFila(m.db, m.cliente, m.nomes, CAMPOS, { limite: 10, revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z' })
    expect(r).toMatchObject({ parada: 'instabilidade', erros: 0, lidas: 1 })
    const marcados = m.chamadas.find((c) => c.fn === 'monde_cabecalho_marcar')!.args!.p_resultados as { sale_id: string; classificacao: string }[]
    expect(marcados).toEqual([expect.objectContaining({ sale_id: 'sale-1', classificacao: 'espelhada' })])
  })

  // Venda que o banco recusa voltaria na frente da fila a cada tick e travaria a ingestão inteira.
  it('lote recusado pelo banco é BISSECCIONADO: só a venda ofensora vira "erro", as outras são gravadas', async () => {
    const m = montar(
      async (id) => detalhe(Number(id.split('-')[1])),
      undefined,
      (a) => { if ((a?.p_vendas as { venda_numero: string }[]).some((v) => v.venda_numero === '2')) throw new Error('cast falhou'); return null },
    )
    const r = await drenarFila(m.db, m.cliente, m.nomes, CAMPOS, { limite: 10, revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z' })
    expect(r).toMatchObject({ erros: 1, espelhadas: 2, parada: null })
    const marcados = m.chamadas.find((c) => c.fn === 'monde_cabecalho_marcar')!.args!.p_resultados as { sale_id: string; classificacao: string }[]
    expect(Object.fromEntries(marcados.map((x) => [x.sale_id, x.classificacao]))).toEqual({ 'sale-1': 'espelhada', 'sale-2': 'erro', 'sale-3': 'espelhada' })
    expect(marcados.every((x) => !('venda_numero' in x))).toBe(true) // o campo auxiliar não vai para a RPC
  })

  it('marcar que grava menos do que o enviado LANÇA (cabeçalho sumiu)', async () => {
    const m = montar(async (id) => detalhe(Number(id.split('-')[1])))
    m.db.rpc = (async (fn: string, args?: Record<string, unknown>) => {
      if (fn === 'monde_cabecalho_fila') return { data: fila, error: null }
      if (fn === 'monde_pessoa_obter') return { data: {}, error: null }
      if (fn === 'monde_ingest_promover') return { data: { ok: true, inseridas: 3, atualizadas: 0, ignoradas: 0, itens: 3 }, error: null }
      if (fn === 'monde_cabecalho_marcar') return { data: 1, error: null }
      return { data: args ? null : null, error: null }
    }) as MondeDb['rpc']
    await expect(drenarFila(m.db, m.cliente, m.nomes, CAMPOS, { limite: 10, revisitaDesde: '2026-08-01', revisitaAntes: '2026-10-05T00:00:00Z' }))
      .rejects.toThrow(/gravou 1 de 3/)
  })
})

describe('bloqueioDaApuracao — o que só a v3 precisa checar antes de curar', () => {
  const v: ResultadoVarredura = { paginas: 50, registrados: 2500, novos: 3, pendentes: 0, invalidos: 0, chegou_no_corte: true, cursor_final: null, inicio_banco: '2026-10-05T06:05:00-03:00' }
  const a = { api: 700, espelhaveis: 690, welcome: 10, sem_setor: 0, erros: 0, pendentes: 0, espelhaveis_ids: [] }
  it('íntegra ⇒ null', () => expect(bloqueioDaApuracao(v, a)).toBeNull())
  it('varredura que não chegou ao corte bloqueia', () => expect(bloqueioDaApuracao({ ...v, chegou_no_corte: false }, a)).toMatch(/corte/))
  it('linha inválida na lista bloqueia', () => expect(bloqueioDaApuracao({ ...v, invalidos: 1 }, a)).toMatch(/sem id/))
  it('venda do mês ainda na fila bloqueia (pendente NÃO é "sem sale_id")', () => expect(bloqueioDaApuracao(v, { ...a, pendentes: 4 })).toMatch(/fila/))
  it('sem nenhum cabeçalho registrado bloqueia', () => expect(bloqueioDaApuracao({ ...v, inicio_banco: null }, a)).toMatch(/nenhum/))
})
