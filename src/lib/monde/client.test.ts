import { describe, it, expect, vi, beforeEach } from 'vitest'

// client.ts é `import 'server-only'`: fora do bundle Next o marker lança por design — mock vazio
// (mesmo padrão de ingest.test.ts).
vi.mock('server-only', () => ({}))

import {
  queryListaContas, queryMovimentacoes, queryCategorias, queryLogsRecurso, queryContasBancarias, queryCentrosCusto,
  criarClienteMonde, queryListaVendas, queryAlteradasDesde, queryRelatorioVendasPorProduto, queryRelatorioVendasDemonstrativo, queryReembolsos, OrcamentoEsgotado, ErroMonde, ErroTransitorio, STATUS_LISTA, INTERVALO_MS, BASE_URL_V3,
} from './client'

/** Relógio e `fetch` falsos: `dormir` avança o relógio, então o teste mede o RITMO sem esperar. */
function ambiente(respostas: Array<{ status: number; body?: unknown; headers?: Record<string, string> }>) {
  let t = 1_000_000
  const chamadas: { url: string; em: number; headers: Record<string, string> }[] = []
  const fila = [...respostas]
  const fetchImpl = vi.fn(async (url: string, init?: RequestInit) => {
    chamadas.push({ url, em: t, headers: init?.headers as Record<string, string> })
    const r = fila.shift() ?? { status: 200, body: {} }
    return new Response(r.body === undefined ? null : JSON.stringify(r.body), { status: r.status, headers: r.headers })
  }) as unknown as typeof fetch
  return {
    chamadas,
    agora: () => t,
    dormir: async (ms: number) => { t += ms },
    avancar: (ms: number) => { t += ms },
    fetchImpl,
  }
}

const PAGINA = { data: [], pagination: { has_next_page: false, next_cursor: null } }

beforeEach(() => {
  process.env.MONDE_V3_API_KEY = 'dXNlcjpzZW5oYQ==' // base64 sintético
})

describe('queryListaVendas', () => {
  // Invariante de segurança da CURA: sem `canceled` a venda cancelada some da lista, sai de
  // espelhaveis_ids e a cura a apaga do espelho.
  it('pede os TRÊS status, sempre — na 1ª página e com cursor', () => {
    expect(STATUS_LISTA).toBe('opened,closed,canceled')
    expect(queryListaVendas(null)).toContain('status=opened,closed,canceled')
    expect(queryListaVendas('abc')).toContain('status=opened,closed,canceled')
  })
  it('1ª página por page=1; depois por cursor codificado; size 50', () => {
    expect(queryListaVendas(null)).toBe('size=50&status=opened,closed,canceled&page=1')
    expect(queryListaVendas('eyJ--a=b')).toBe('size=50&status=opened,closed,canceled&cursor=eyJ--a%3Db')
  })
})

describe('criarClienteMonde', () => {
  it('manda a chave em Basic SEM recodificar e o Content-Type obrigatório', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.listarVendas(null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/sales?size=50&status=opened,closed,canceled&page=1`)
    expect(amb.chamadas[0].headers.Authorization).toBe('Basic dXNlcjpzZW5oYQ==')
    expect(amb.chamadas[0].headers['Content-Type']).toBe('application/json')
  })

  it('ritmo: duas chamadas seguidas ficam a ≥1,3 s uma da outra', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }, { status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.listarVendas(null)
    await c.listarVendas('x')
    expect(amb.chamadas[1].em - amb.chamadas[0].em).toBeGreaterThanOrEqual(INTERVALO_MS)
  })

  it('ritmo compartilhado (v6.6.4): o 2º cliente espera o intervalo a partir da última chamada do 1º', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }, { status: 200, body: PAGINA }])
    const ritmo = { ultima: Number.NEGATIVE_INFINITY }
    const c1 = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir, ritmo })
    const c2 = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir, ritmo })
    await c1.listarVendas(null)
    await c2.listarVendas('x')
    expect(amb.chamadas[1].em - amb.chamadas[0].em).toBeGreaterThanOrEqual(INTERVALO_MS)
    expect(ritmo.ultima).toBe(amb.chamadas[1].em)
  })

  it('sem `ritmo`, clientes distintos não se esperam', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }, { status: 200, body: PAGINA }])
    const c1 = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const c2 = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c1.listarVendas(null)
    await c2.listarVendas('x')
    expect(amb.chamadas[1].em - amb.chamadas[0].em).toBe(0)
  })

  it('429: espera (Retry-After) e repete; conta nas métricas', async () => {
    const amb = ambiente([{ status: 429, headers: { 'retry-after': '7' } }, { status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.listarVendas(null)
    expect(c.metricas).toEqual({ chamadas: 2, c429: 1 })
    expect(amb.chamadas[1].em - amb.chamadas[0].em).toBeGreaterThanOrEqual(7000)
  })

  it('429 persistente vira ErroMonde(429), não laço infinito', async () => {
    const amb = ambiente(Array.from({ length: 10 }, () => ({ status: 429 })))
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.listarVendas(null)).rejects.toBeInstanceOf(ErroMonde)
  })

  // Um Retry-After longo, somado às repetições, mataria a função no maxDuration sem rodar o `finally`
  // (lock preso, execução "running"). A espera nunca passa do prazo.
  it('429 com Retry-After maior que o orçamento restante ⇒ OrcamentoEsgotado, sem dormir além do prazo', async () => {
    const amb = ambiente([{ status: 429, headers: { 'retry-after': '120' } }, { status: 200, body: PAGINA }])
    const prazo = amb.agora() + 60_000
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir, prazo })
    await expect(c.listarVendas(null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(amb.agora()).toBeLessThan(prazo)
    expect(amb.chamadas).toHaveLength(1)
  })

  it('5xx persistente vira ErroTransitorio (é da API, não da venda)', async () => {
    const amb = ambiente([{ status: 502 }, { status: 503 }, { status: 500 }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.detalheVenda('x')).rejects.toBeInstanceOf(ErroTransitorio)
  })

  it('orçamento esgotado: lança OrcamentoEsgotado SEM chamar a API', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir, prazo: amb.agora() - 1 })
    await expect(c.listarVendas(null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(amb.chamadas).toHaveLength(0)
  })

  it('404 de pessoa é null (sem nome), 403 lança — repetir não ajuda', async () => {
    const amb = ambiente([{ status: 404 }, { status: 403 }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    expect(await c.pessoa('p1')).toBeNull()
    await expect(c.pessoa('p2')).rejects.toMatchObject({ status: 403 })
    expect(amb.chamadas).toHaveLength(2)
  })

  // A lista é ESTRITA: resposta malformada que virasse "página vazia sem próxima" encerraria a
  // varredura cedo e a cura apagaria o que não foi listado.
  it('lista malformada LANÇA em vez de virar página vazia', async () => {
    const amb = ambiente([{ status: 200, body: { data: 'oops' } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.listarVendas(null)).rejects.toThrow(/formato inesperado/)
  })

  it('sem MONDE_V3_API_KEY falha cedo, com mensagem de configuração', () => {
    delete process.env.MONDE_V3_API_KEY
    expect(() => criarClienteMonde()).toThrow(/MONDE_V3_API_KEY ausente/)
  })
})

// ── v6.6.2: contas, movimentações, categorias, logs ────────────────────────────────────────────
const UUID = '3f6c1a2b-4d5e-4f60-8a7b-9c0d1e2f3a4b'

describe('builders da v6.6.2', () => {
  it('queryListaContas: filtros na ordem, vírgula literal nos status, cursor codificado', () => {
    expect(queryListaContas({ status: ['settled'], dateField: 'settlement_date', dateFrom: '2026-12-04', dateTo: '2026-12-04' }, null))
      .toBe('status=settled&date_field=settlement_date&date_from=2026-12-04&date_to=2026-12-04&size=50')
    expect(queryListaContas({ status: ['open', 'overdue'] }, 'a=b')).toBe('status=open,overdue&size=50&cursor=a%3Db')
    expect(queryListaContas({ transactionKind: 'credit', dateField: 'due_date', dateFrom: '2026-01-01', dateTo: '2026-01-31', status: ['open', 'canceled'] }, null))
      .toBe('status=open,canceled&transaction_kind=credit&date_field=due_date&date_from=2026-01-01&date_to=2026-01-31&size=50')
  })
  it('queryListaContas recusa status, campo de data e datas inválidos (nada entra na URL sem validar)', () => {
    expect(() => queryListaContas({ status: ['open&x=1' as never] }, null)).toThrow(/status inválido/)
    expect(() => queryListaContas({ dateField: 'x' as never, dateFrom: '2026-01-01', dateTo: '2026-01-01' }, null)).toThrow(/date_field inválido/)
    expect(() => queryListaContas({ dateField: 'due_date', dateFrom: '01/01/2026', dateTo: '2026-01-01' }, null)).toThrow(/intervalo inválido/)
    expect(() => queryListaContas({ dateField: 'due_date', dateFrom: '2026-01-01' }, null)).toThrow(/intervalo inválido/)
    expect(() => queryListaContas({ transactionKind: 'x' as never }, null)).toThrow(/transaction_kind inválido/)
  })
  it('queryListaContas por número: validado e codificado', () => {
    expect(queryListaContas({ number: '900001-2', status: ['open', 'settled'] }, null)).toBe('number=900001-2&status=open,settled&size=50')
    expect(() => queryListaContas({ number: '1&status=x' }, null)).toThrow(/number inválido/)
    expect(() => queryListaContas({ number: '' }, null)).toThrow(/number inválido/)
  })
  it('queryMovimentacoes / queryCategorias / queryLogsRecurso', () => {
    expect(queryMovimentacoes('2026-12-04', '2026-12-04', null))
      .toBe('date_field=movement_date&date_from=2026-12-04&date_to=2026-12-04&size=50')
    expect(queryMovimentacoes('2026-12-04', '2026-12-05', 'c')).toContain('&cursor=c')
    expect(() => queryMovimentacoes('2026-12-04', '2026-12-04T00:00:00', null)).toThrow(/intervalo inválido/)
    expect(queryCategorias(null)).toBe('size=50')
    expect(queryCategorias('x')).toBe('size=50&cursor=x')
    expect(queryLogsRecurso(UUID, null)).toBe(`resource_id=${UUID}&size=50`)
    expect(() => queryLogsRecurso('1&x=2', null)).toThrow(/resource_id inválido/)
  })
})

describe('criarClienteMonde — métodos da v6.6.2', () => {
  const PAG_MAIS = { data: [{ id: 'a' }], pagination: { has_next_page: true, next_cursor: 'cur' } }

  it('listarContas chama /bills, devolve o cursor e conta a página de LISTA', async () => {
    const amb = ambiente([{ status: 200, body: PAG_MAIS }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const p = await c.listarContas({ status: ['open', 'overdue'] }, null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/bills?status=open,overdue&size=50`)
    expect(p.pagination.next_cursor).toBe('cur')
    expect(c.paginasLista).toBe(1)
  })

  it('só página de LISTA conta: detalhe, categorias e logs são grátis', async () => {
    const amb = ambiente([
      { status: 200, body: { id: UUID } }, { status: 200, body: PAGINA }, { status: 200, body: PAGINA },
      { status: 200, body: { id: UUID } }, { status: 200, body: PAGINA },
    ])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.detalheConta(UUID)
    await c.listarCategorias(null)
    await c.logsDoRegistro(UUID, null)
    await c.detalheMovimentacao(UUID)
    expect(c.paginasLista).toBe(0)
    await c.listarMovimentacoes('2026-12-04', '2026-12-04', null)
    expect(c.paginasLista).toBe(1)
    expect(c.metricas.chamadas).toBe(5)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/bills/${UUID}`)
    expect(amb.chamadas[3].url).toBe(`${BASE_URL_V3}/account_movements/${UUID}`)
  })

  it('detalhes: 404 ⇒ null; 403 lança; id que não é uuid nunca chega à rede', async () => {
    const amb = ambiente([{ status: 404 }, { status: 404 }, { status: 403 }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    expect(await c.detalheConta(UUID)).toBeNull()
    expect(await c.detalheMovimentacao(UUID)).toBeNull()
    await expect(c.detalheConta(UUID)).rejects.toMatchObject({ status: 403 })
    await expect(c.detalheConta('../x')).rejects.toThrow(/id inválido/)
    expect(amb.chamadas).toHaveLength(3)
  })

  it('lista com envelope malformado LANÇA; mesmo ritmo e orçamento dos demais', async () => {
    const amb = ambiente([{ status: 200, body: { data: 'oops' } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.listarContas({}, null)).rejects.toThrow(/formato inesperado/)
    const amb2 = ambiente([{ status: 200, body: PAGINA }])
    const c2 = criarClienteMonde({ fetchImpl: amb2.fetchImpl, agora: amb2.agora, dormir: amb2.dormir, prazo: amb2.agora() - 1 })
    await expect(c2.listarContas({}, null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    await expect(c2.detalheConta(UUID)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(amb2.chamadas).toHaveLength(0)
  })

  it('paginação por cursor: o filtro viaja junto do cursor', async () => {
    const amb = ambiente([{ status: 200, body: PAG_MAIS }, { status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const p1 = await c.listarMovimentacoes('2026-12-04', '2026-12-04', null)
    await c.listarMovimentacoes('2026-12-04', '2026-12-04', p1.pagination.next_cursor ?? null)
    expect(amb.chamadas[1].url).toBe(`${BASE_URL_V3}/account_movements?date_field=movement_date&date_from=2026-12-04&date_to=2026-12-04&size=50&cursor=cur`)
  })
})

// ── v6.6.3: nomes da sombra (/accounts e /cost_centers) ────────────────────────────────────────
describe('criarClienteMonde — nomes da v6.6.3', () => {
  const conta = (n: string) => ({
    id: `00000000-0000-4000-8000-00000000000${n}`, description: `Banco ${n}`, kind: 'checking', active: true,
    agency: 'AGENCIA-SECRETA', account_number: 'NUMERO-SECRETO', pix_key: 'PIX-SECRETO',
  })

  it('queries: só size e cursor', () => {
    expect(queryContasBancarias(null)).toBe('size=50')
    expect(queryContasBancarias('c')).toBe('size=50&cursor=c')
    expect(queryCentrosCusto(null)).toBe('size=50')
    expect(queryCentrosCusto('c')).toBe('size=50&cursor=c')
  })

  it('listarContasBancarias: /accounts paginado por cursor, conta a página de LISTA e devolve SÓ id/description/kind/active', async () => {
    const amb = ambiente([
      { status: 200, body: { data: [conta('1')], pagination: { has_next_page: true, next_cursor: 'cur' } } },
      { status: 200, body: { data: [conta('2')], pagination: { has_next_page: false, next_cursor: null } } },
    ])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const p1 = await c.listarContasBancarias(null)
    const p2 = await c.listarContasBancarias(p1.pagination.next_cursor ?? null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/accounts?size=50`)
    expect(amb.chamadas[1].url).toBe(`${BASE_URL_V3}/accounts?size=50&cursor=cur`)
    expect(p1.pagination.next_cursor).toBe('cur')
    expect(p1.data).toEqual([{ id: conta('1').id, description: 'Banco 1', kind: 'checking', active: true }])
    expect(JSON.stringify([p1, p2])).not.toContain('SECRET')
    expect(c.paginasLista).toBe(2)
  })

  it('listarCentrosCusto: /cost_centers, só id/description, conta a página de LISTA', async () => {
    const amb = ambiente([{ status: 200, body: { data: [{ id: 'a', description: 'Centro', color: 'x', extra: 'SECRETO' }], pagination: { has_next_page: false } } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const p = await c.listarCentrosCusto(null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/cost_centers?size=50`)
    expect(p.data).toEqual([{ id: 'a', description: 'Centro' }])
    expect(c.paginasLista).toBe(1)
  })

  it('404 e envelope malformado lançam; orçamento esgotado não chama a rede', async () => {
    const amb = ambiente([{ status: 404 }, { status: 200, body: { data: 'oops' } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.listarContasBancarias(null)).rejects.toMatchObject({ status: 404 })
    await expect(c.listarCentrosCusto(null)).rejects.toThrow(/formato inesperado/)
    const amb2 = ambiente([{ status: 200, body: PAGINA }])
    const c2 = criarClienteMonde({ fetchImpl: amb2.fetchImpl, agora: amb2.agora, dormir: amb2.dormir, prazo: amb2.agora() - 1 })
    await expect(c2.listarContasBancarias(null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(amb2.chamadas).toHaveLength(0)
  })
})

// ── v6.6.0: vendas alteradas (`updated_since`) e relatório `sales_by_products` ─────────────────
describe('queryAlteradasDesde', () => {
  it('1ª página por page=1 e depois por cursor codificado; três status; size 50', () => {
    expect(queryAlteradasDesde('2026-12-03T09:55:00', null))
      .toBe('updated_since=2026-12-03T09:55:00&status=opened,closed,canceled&size=50&page=1')
    expect(queryAlteradasDesde('2026-12-03T09:55:00', 'eyJ--a=b'))
      .toBe('updated_since=2026-12-03T09:55:00&status=opened,closed,canceled&size=50&cursor=eyJ--a%3Db')
  })
  it('recusa instante fora do formato (nada é interpolado na URL sem validar)', () => {
    expect(() => queryAlteradasDesde('2026-12-03', null)).toThrow(/updated_since inválido/)
    expect(() => queryAlteradasDesde('2026-12-03T09:55:00&status=x', null)).toThrow(/updated_since inválido/)
  })
})

describe('queryRelatorioVendasPorProduto', () => {
  it('filtros explícitos na 1ª página e TAMBÉM com cursor', () => {
    const base = 'date_field=sale_date&date_from=2026-10-01&date_to=2026-10-01&status=opened,closed&product_status=active&size=50'
    expect(queryRelatorioVendasPorProduto('2026-10-01', '2026-10-01', null)).toBe(`${base}&page=1`)
    expect(queryRelatorioVendasPorProduto('2026-10-01', '2026-10-01', 'c=1')).toBe(`${base}&cursor=c%3D1`)
  })
  it('recusa data fora do formato', () => {
    expect(() => queryRelatorioVendasPorProduto('01/10/2026', '2026-10-01', null)).toThrow(/intervalo inválido/)
    expect(() => queryRelatorioVendasPorProduto('2026-10-01', '2026-10-01T00:00:00', null)).toThrow(/intervalo inválido/)
  })
})

describe('queryRelatorioVendasDemonstrativo (v6.6.4)', () => {
  it('só vendas fechadas e produtos ativos E cancelados, na 1ª página e com cursor', () => {
    const base = 'date_field=sale_date&date_from=2026-10-01&date_to=2026-10-31&status=closed&product_status=active,canceled&size=50'
    expect(queryRelatorioVendasDemonstrativo('2026-10-01', '2026-10-31', null)).toBe(`${base}&page=1`)
    expect(queryRelatorioVendasDemonstrativo('2026-10-01', '2026-10-31', 'c=1')).toBe(`${base}&cursor=c%3D1`)
  })
  it('recusa data fora do formato e não muda a query do espelho da v6.6.0', () => {
    expect(() => queryRelatorioVendasDemonstrativo('01/10/2026', '2026-10-01', null)).toThrow(/intervalo inválido/)
    expect(queryRelatorioVendasPorProduto('2026-10-01', '2026-10-01', null)).toContain('status=opened,closed&product_status=active&')
  })
})

describe('queryReembolsos (v6.6.4)', () => {
  it('page=1 na 1ª página e só o cursor (codificado) nas demais', () => {
    expect(queryReembolsos(null)).toBe('size=50&page=1')
    expect(queryReembolsos('c=1')).toBe('size=50&cursor=c%3D1')
  })
  it('reembolsos(): chama /refunds e devolve o envelope com o cursor; envelope malformado lança', async () => {
    const amb = ambiente([{ status: 200, body: { data: [{ id: 'r1' }], pagination: { has_next_page: true, next_cursor: 'cur' } } }, { status: 200, body: { data: 'oops' } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const pagina = await c.reembolsos(null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/refunds?size=50&page=1`)
    expect(pagina.pagination.next_cursor).toBe('cur')
    await expect(c.reembolsos('cur')).rejects.toThrow(/formato inesperado/)
    expect(amb.chamadas[1].url).toBe(`${BASE_URL_V3}/refunds?size=50&cursor=cur`)
  })
  it('relatorioVendasDemonstrativo(): chama o relatório com os status do Demonstrativo', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.relatorioVendasDemonstrativo('2026-10-01', '2026-10-02', null)
    expect(amb.chamadas[0].url).toBe(
      `${BASE_URL_V3}/reports/sales_by_products?date_field=sale_date&date_from=2026-10-01&date_to=2026-10-02` +
      '&status=closed&product_status=active,canceled&size=50&page=1',
    )
  })
})

describe('criarClienteMonde — métodos da v6.6.0', () => {
  it('listarAlteradasDesde: chama /sales com updated_since e devolve a página com o cursor', async () => {
    const amb = ambiente([{ status: 200, body: { data: [], pagination: { has_next_page: true, next_cursor: 'cur' } } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const pagina = await c.listarAlteradasDesde('2026-12-03T09:55:00', null)
    expect(amb.chamadas[0].url).toBe(`${BASE_URL_V3}/sales?updated_since=2026-12-03T09:55:00&status=opened,closed,canceled&size=50&page=1`)
    expect(pagina.pagination.next_cursor).toBe('cur')
  })

  it('relatorioVendasPorProduto: chama o relatório com os filtros e valida o envelope', async () => {
    const amb = ambiente([{ status: 200, body: { data: [{ id: 'a' }], pagination: { has_next_page: false, next_cursor: null } } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    const pagina = await c.relatorioVendasPorProduto('2026-10-01', '2026-10-02', null)
    expect(amb.chamadas[0].url).toBe(
      `${BASE_URL_V3}/reports/sales_by_products?date_field=sale_date&date_from=2026-10-01&date_to=2026-10-02` +
      '&status=opened,closed&product_status=active&size=50&page=1',
    )
    expect(pagina.data).toHaveLength(1)
  })

  it('relatório com envelope malformado LANÇA (não vira página vazia)', async () => {
    const amb = ambiente([{ status: 200, body: { data: 'oops' } }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await expect(c.relatorioVendasPorProduto('2026-10-01', '2026-10-01', null)).rejects.toThrow(/formato inesperado/)
  })

  it('mesmo ritmo e mesmo orçamento do /sales: duas chamadas a ≥1,3 s e prazo vencido não chama a API', async () => {
    const amb = ambiente([{ status: 200, body: PAGINA }, { status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.relatorioVendasPorProduto('2026-10-01', '2026-10-01', null)
    await c.listarAlteradasDesde('2026-12-03T09:55:00', null)
    expect(amb.chamadas[1].em - amb.chamadas[0].em).toBeGreaterThanOrEqual(INTERVALO_MS)

    const amb2 = ambiente([{ status: 200, body: PAGINA }])
    const c2 = criarClienteMonde({ fetchImpl: amb2.fetchImpl, agora: amb2.agora, dormir: amb2.dormir, prazo: amb2.agora() - 1 })
    await expect(c2.relatorioVendasPorProduto('2026-10-01', '2026-10-01', null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    await expect(c2.listarAlteradasDesde('2026-12-03T09:55:00', null)).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(amb2.chamadas).toHaveLength(0)
  })

  it('429 e 5xx seguem o mesmo tratamento (espera/ErroTransitorio)', async () => {
    const amb = ambiente([{ status: 429, headers: { 'retry-after': '3' } }, { status: 200, body: PAGINA }])
    const c = criarClienteMonde({ fetchImpl: amb.fetchImpl, agora: amb.agora, dormir: amb.dormir })
    await c.relatorioVendasPorProduto('2026-10-01', '2026-10-01', null)
    expect(c.metricas.c429).toBe(1)
    const amb2 = ambiente([{ status: 502 }, { status: 503 }, { status: 500 }])
    const c2 = criarClienteMonde({ fetchImpl: amb2.fetchImpl, agora: amb2.agora, dormir: amb2.dormir })
    await expect(c2.listarAlteradasDesde('2026-12-03T09:55:00', null)).rejects.toBeInstanceOf(ErroTransitorio)
  })
})
