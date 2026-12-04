import { describe, it, expect, vi } from 'vitest'
// api-conferencia.ts importa `client`/`carga` (server-only) — mock vazio, como em carga.test.ts.
vi.mock('server-only', () => ({}))
import { OrcamentoEsgotado, ErroMonde, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import { criarApiConferencia, PAGINAS_LOGS_MAX } from './api-conferencia'

const CONTA = '11111111-1111-4111-8111-111111111111'

type Pagina = { data: Record<string, unknown>[]; pagination: { has_next_page: boolean; next_cursor?: string | null } }

function cliente(paginas: (Pagina | Error)[], restaMs = 60_000): { c: ClienteMonde; cursores: (string | null)[] } {
  const cursores: (string | null)[] = []
  let i = 0
  const c = {
    async logsDoRegistro(id: string, cursor: string | null) {
      expect(id).toBe(CONTA)
      cursores.push(cursor)
      const p = paginas[i++]
      if (p instanceof Error) throw p
      return p
    },
    restaMs: () => restaMs,
  } as unknown as ClienteMonde
  return { c, cursores }
}

const dbNulo: MondeDb = { rpc: async () => ({ data: null, error: null }) }

describe('criarApiConferencia — instantesDeLogs', () => {
  it('só os tipos que alteram a conta, em ISO UTC (hora sem fuso = Brasília), atravessando páginas', async () => {
    const { c, cursores } = cliente([
      {
        data: [
          { kind: 'insertion', created_at: '2026-12-01T10:00:00-03:00' },
          { kind: 'export', created_at: '2026-12-04T10:00:00-03:00' },
          { kind: 'email', created_at: '2026-12-04T11:00:00-03:00' },
        ],
        pagination: { has_next_page: true, next_cursor: 'c2' },
      },
      {
        data: [
          { kind: 'edition', created_at: '2026-12-02T09:30:00' },
          { kind: 'custom', created_at: '2026-12-03T12:00:00Z' },
          { kind: 'deletion', created_at: 'lixo' },
          { kind: 'tipo-novo', created_at: '2026-12-04T12:00:00Z' },
          { created_at: '2026-12-04T12:00:00Z' },
        ],
        pagination: { has_next_page: false, next_cursor: null },
      },
    ])
    const api = criarApiConferencia({ db: dbNulo, cliente: c })
    expect(await api.instantesDeLogs(CONTA)).toEqual([
      '2026-12-01T13:00:00.000Z',
      '2026-12-02T12:30:00.000Z',
      '2026-12-03T12:00:00.000Z',
    ])
    expect(cursores).toEqual([null, 'c2'])
  })

  it(`mais de ${PAGINAS_LOGS_MAX} páginas ⇒ null (sem prova), nunca a lista cortada`, async () => {
    const cheia: Pagina = { data: [{ kind: 'edition', created_at: '2026-12-04T10:00:00Z' }], pagination: { has_next_page: true, next_cursor: 'x' } }
    const { c } = cliente(Array.from({ length: PAGINAS_LOGS_MAX + 1 }, () => cheia))
    expect(await criarApiConferencia({ db: dbNulo, cliente: c }).instantesDeLogs(CONTA)).toBeNull()
  })

  it('orçamento esgotado ou erro da API ⇒ null; erro de programação propaga', async () => {
    expect(await criarApiConferencia({ db: dbNulo, cliente: cliente([new OrcamentoEsgotado()]).c }).instantesDeLogs(CONTA)).toBeNull()
    expect(await criarApiConferencia({ db: dbNulo, cliente: cliente([new ErroMonde(404, 'logs')]).c }).instantesDeLogs(CONTA)).toBeNull()
    await expect(criarApiConferencia({ db: dbNulo, cliente: cliente([new TypeError('bug')]).c }).instantesDeLogs(CONTA)).rejects.toThrow('bug')
  })

  it('lista vazia ⇒ [] (lido, sem alteração — é prova de "nada mudou", diferente de null)', async () => {
    const { c } = cliente([{ data: [], pagination: { has_next_page: false } }])
    expect(await criarApiConferencia({ db: dbNulo, cliente: c }).instantesDeLogs(CONTA)).toEqual([])
  })
})

describe('criarApiConferencia — relerDetalhes', () => {
  it('orçamento esgotado antes de ler ⇒ todas como falha (a base segue, sem prova), com log', async () => {
    const logs: string[] = []
    const { c } = cliente([], 0)
    const api = criarApiConferencia({ db: dbNulo, cliente: c, onLog: (m) => logs.push(m) })
    expect(await api.relerDetalhes([CONTA, '22222222-2222-4222-8222-222222222222'])).toEqual({ lidas: 0, excluidas: 0, falhas: 2 })
    expect(logs.some((l) => l.includes('releitura interrompida'))).toBe(true)
  })
})
