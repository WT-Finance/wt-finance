import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { createHmac } from 'node:crypto'

// Receptor do webhook do Monde (v6.6.2/M5): o que a rota DECIDE — status por camada de defesa e os
// argumentos da RPC —, com o HMAC e o `compararHashConstante` REAIS e o cliente service_role falso.
vi.mock('server-only', () => ({}))

const { rpcMock } = vi.hoisted(() => ({ rpcMock: vi.fn() }))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => ({ rpc: rpcMock }) }))

import { POST } from './route'

const SEGREDO = 'segredo-de-teste'
const ID1 = '3f6c1a2b-4d5e-4f60-8a7b-9c0d1e2f3a4b'
const ID2 = '11111111-2222-4333-8444-555555555555'
const OCORRIDA = '2026-12-04T12:00:00.000Z'

const AGORA = new Date('2026-12-04T12:00:00Z')
const AGORA_S = Math.floor(AGORA.getTime() / 1000)

function aviso(extra: Record<string, unknown> = {}) {
  return {
    id: 'evt-1',
    event: 'bills.changed',
    resource: 'bills',
    occurred_at: OCORRIDA,
    data: [{ id: ID1, company_id: 'c1' }, { id: ID2, company_id: 'c1' }],
    ...extra,
  }
}

function assinar(ts: string, corpo: string, segredo = SEGREDO): string {
  return `sha256=${createHmac('sha256', segredo).update(`${ts}.${corpo}`).digest('hex')}`
}

interface Opcoes {
  ts?: string
  corpo?: string
  assinatura?: string | null
  entrega?: string | null
  contentLength?: string
}

async function chamar(o: Opcoes = {}) {
  const ts = o.ts ?? String(AGORA_S)
  const corpo = o.corpo ?? JSON.stringify(aviso())
  const headers: Record<string, string> = { 'content-type': 'application/json', 'x-monde-timestamp': ts }
  const assinatura = o.assinatura === undefined ? assinar(ts, corpo) : o.assinatura
  if (assinatura !== null) headers['x-monde-signature'] = assinatura
  if (o.entrega !== null) headers['x-monde-delivery'] = o.entrega ?? 'entrega-1'
  if (o.contentLength) headers['content-length'] = o.contentLength
  const resp = await POST(new Request('http://localhost/api/monde/webhook', { method: 'POST', headers, body: corpo }))
  return { resp, status: resp.status }
}

beforeEach(() => {
  vi.clearAllMocks()
  vi.useFakeTimers()
  vi.setSystemTime(AGORA)
  process.env.MONDE_WEBHOOK_SECRET = SEGREDO
  delete process.env.MONDE_WEBHOOK_TOLERANCIA_S
  vi.spyOn(console, 'error').mockImplementation(() => {})
  rpcMock.mockResolvedValue({ data: { duplicada: false, enfileiradas: 2 }, error: null })
})

afterEach(() => {
  vi.useRealTimers()
  delete process.env.MONDE_WEBHOOK_SECRET
  delete process.env.MONDE_WEBHOOK_TOLERANCIA_S
})

describe('POST /api/monde/webhook — portas de entrada', () => {
  it('sem MONDE_WEBHOOK_SECRET ⇒ 503 e nada é processado', async () => {
    delete process.env.MONDE_WEBHOOK_SECRET
    const { status } = await chamar()
    expect(status).toBe(503)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('corpo grande ⇒ 413 (content-length e texto lido)', async () => {
    expect((await chamar({ contentLength: '9999999' })).status).toBe(413)
    const grande = JSON.stringify(aviso({ lixo: 'x'.repeat(300_000) }))
    expect((await chamar({ corpo: grande })).status).toBe(413)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('assinatura ausente ⇒ 401', async () => {
    expect((await chamar({ assinatura: null })).status).toBe(401)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('assinatura em formato errado ⇒ 401', async () => {
    const ts = String(AGORA_S)
    const corpo = JSON.stringify(aviso())
    const hex = assinar(ts, corpo).slice('sha256='.length)
    expect((await chamar({ ts, corpo, assinatura: hex })).status).toBe(401) // sem prefixo
    expect((await chamar({ ts, corpo, assinatura: `sha1=${hex}` })).status).toBe(401)
    expect((await chamar({ ts, corpo, assinatura: 'sha256=zzzz' })).status).toBe(401)
    expect((await chamar({ ts, corpo, assinatura: `sha256=${hex.slice(2)}` })).status).toBe(401) // curta
  })

  it('assinatura com segredo errado ⇒ 401', async () => {
    const ts = String(AGORA_S)
    const corpo = JSON.stringify(aviso())
    expect((await chamar({ ts, corpo, assinatura: assinar(ts, corpo, 'outro-segredo') })).status).toBe(401)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('a assinatura é sobre o corpo CRU: re-serializado com outros espaços falha', async () => {
    const ts = String(AGORA_S)
    const compacto = JSON.stringify(aviso())
    const reserializado = JSON.stringify(aviso(), null, 2)
    expect((await chamar({ ts, corpo: compacto, assinatura: assinar(ts, compacto) })).status).toBe(200)
    expect((await chamar({ ts, corpo: reserializado, assinatura: assinar(ts, compacto) })).status).toBe(401)
  })

  it('a assinatura cobre o timestamp: trocar o ts mantendo a assinatura falha', async () => {
    const corpo = JSON.stringify(aviso())
    const assinatura = assinar(String(AGORA_S), corpo)
    expect((await chamar({ ts: String(AGORA_S + 1), corpo, assinatura })).status).toBe(401)
  })
})

describe('POST /api/monde/webhook — timestamp', () => {
  it('velho demais ⇒ 401; futuro além da tolerância ⇒ 401', async () => {
    expect((await chamar({ ts: String(AGORA_S - 10_801) })).status).toBe(401)
    expect((await chamar({ ts: String(AGORA_S + 10_801) })).status).toBe(401)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('dentro da tolerância padrão de 3 h (re-tentativa de ~2 h) ⇒ aceito', async () => {
    expect((await chamar({ ts: String(AGORA_S - 7_200) })).status).toBe(200)
  })

  it('MONDE_WEBHOOK_TOLERANCIA_S configura a tolerância', async () => {
    process.env.MONDE_WEBHOOK_TOLERANCIA_S = '60'
    expect((await chamar({ ts: String(AGORA_S - 120) })).status).toBe(401)
    expect((await chamar({ ts: String(AGORA_S - 30) })).status).toBe(200)
  })

  it('aceita epoch em segundos, epoch em ms e ISO-8601', async () => {
    expect((await chamar({ ts: String(AGORA_S) })).status).toBe(200)
    expect((await chamar({ ts: String(AGORA_S * 1000) })).status).toBe(200)
    expect((await chamar({ ts: AGORA.toISOString() })).status).toBe(200)
  })

  it('formato desconhecido ⇒ 401 (mesmo com assinatura válida sobre ele)', async () => {
    expect((await chamar({ ts: 'ontem' })).status).toBe(401)
    expect((await chamar({ ts: '' })).status).toBe(401)
  })
})

describe('POST /api/monde/webhook — depois de autenticado', () => {
  it('JSON inválido ⇒ 400 (assinado, mas não é JSON)', async () => {
    const corpo = '{nao e json'
    expect((await chamar({ corpo })).status).toBe(400)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('fora da forma ⇒ 400 (sem event, data inválida, id não-uuid)', async () => {
    expect((await chamar({ corpo: JSON.stringify({ data: [] }) })).status).toBe(400)
    expect((await chamar({ corpo: JSON.stringify(aviso({ data: 'x' })) })).status).toBe(400)
    expect((await chamar({ corpo: JSON.stringify(aviso({ data: [{ id: 'nao-uuid' }] })) })).status).toBe(400)
    expect((await chamar({ corpo: JSON.stringify(aviso({ occurred_at: 'não é data' })) })).status).toBe(400)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('chaves extras são aceitas (Zod não estrito)', async () => {
    expect((await chamar({ corpo: JSON.stringify(aviso({ novidade: { a: 1 } })) })).status).toBe(200)
  })

  it('bills.changed ⇒ RPC com os argumentos certos e 2xx', async () => {
    const { resp, status } = await chamar({ entrega: 'entrega-xyz' })
    expect(status).toBe(200)
    expect(rpcMock).toHaveBeenCalledTimes(1)
    expect(rpcMock).toHaveBeenCalledWith('monde_ct_webhook_registrar', {
      p_entrega_id: 'entrega-xyz',
      p_evento: 'bills.changed',
      p_ocorrida_em: OCORRIDA,
      p_ids: [ID1, ID2],
    })
    const texto = await resp.text()
    expect(texto).not.toContain(ID1) // sem eco do corpo
    expect(texto).not.toContain(SEGREDO)
  })

  it('occurred_at com fuso (formato da doc) e SEM fuso (relógio de Brasília) viram o mesmo instante UTC', async () => {
    await chamar({ corpo: JSON.stringify(aviso({ occurred_at: '2026-12-04T09:00:00-03:00' })) })
    expect(rpcMock).toHaveBeenLastCalledWith('monde_ct_webhook_registrar', expect.objectContaining({ p_ocorrida_em: OCORRIDA }))
    await chamar({ corpo: JSON.stringify(aviso({ occurred_at: '2026-12-04T09:00:00' })) })
    expect(rpcMock).toHaveBeenLastCalledWith('monde_ct_webhook_registrar', expect.objectContaining({ p_ocorrida_em: OCORRIDA }))
  })

  it('bills.deleted também chama a RPC', async () => {
    const { status } = await chamar({ corpo: JSON.stringify(aviso({ event: 'bills.deleted' })) })
    expect(status).toBe(200)
    expect(rpcMock).toHaveBeenCalledWith('monde_ct_webhook_registrar', expect.objectContaining({ p_evento: 'bills.deleted' }))
  })

  it('refunds.changed ⇒ monde_webhook_registrar com os ids (e NÃO a RPC de contas)', async () => {
    const { status } = await chamar({ entrega: 'entrega-r1', corpo: JSON.stringify(aviso({ event: 'refunds.changed', resource: 'refunds' })) })
    expect(status).toBe(200)
    expect(rpcMock).toHaveBeenCalledTimes(1)
    expect(rpcMock).toHaveBeenCalledWith('monde_webhook_registrar', {
      p_entrega_id: 'entrega-r1',
      p_evento: 'refunds.changed',
      p_ocorrida_em: OCORRIDA,
      p_ids: [ID1, ID2],
    })
  })

  it('refunds.deleted também chama monde_webhook_registrar; erro da RPC ⇒ 500', async () => {
    const corpo = JSON.stringify(aviso({ event: 'refunds.deleted' }))
    expect((await chamar({ corpo })).status).toBe(200)
    expect(rpcMock).toHaveBeenCalledWith('monde_webhook_registrar', expect.objectContaining({ p_evento: 'refunds.deleted' }))
    rpcMock.mockResolvedValue({ data: null, error: { message: 'boom' } })
    expect((await chamar({ corpo })).status).toBe(500)
  })

  it('people.changed ⇒ monde_webhook_registrar com os ids (e NÃO a RPC de contas)', async () => {
    const { status } = await chamar({ entrega: 'entrega-p1', corpo: JSON.stringify(aviso({ event: 'people.changed', resource: 'people' })) })
    expect(status).toBe(200)
    expect(rpcMock).toHaveBeenCalledTimes(1)
    expect(rpcMock).toHaveBeenCalledWith('monde_webhook_registrar', {
      p_entrega_id: 'entrega-p1',
      p_evento: 'people.changed',
      p_ocorrida_em: OCORRIDA,
      p_ids: [ID1, ID2],
    })
  })

  it('people.deleted também chama monde_webhook_registrar; erro da RPC ⇒ 500', async () => {
    const corpo = JSON.stringify(aviso({ event: 'people.deleted' }))
    expect((await chamar({ corpo })).status).toBe(200)
    expect(rpcMock).toHaveBeenCalledWith('monde_webhook_registrar', expect.objectContaining({ p_evento: 'people.deleted' }))
    rpcMock.mockResolvedValue({ data: null, error: { message: 'boom' } })
    expect((await chamar({ corpo })).status).toBe(500)
  })

  it('duplicada ⇒ 2xx igual', async () => {
    rpcMock.mockResolvedValue({ data: { duplicada: true, enfileiradas: 0 }, error: null })
    expect((await chamar()).status).toBe(200)
  })

  it('evento alheio ⇒ 2xx sem chamar a RPC', async () => {
    const { status } = await chamar({ corpo: JSON.stringify(aviso({ event: 'sales.changed' })) })
    expect(status).toBe(200)
    expect(rpcMock).not.toHaveBeenCalled()
  })

  it('RPC devolveu erro ⇒ 500 (o Monde re-tenta), sem vazar o corpo no log', async () => {
    rpcMock.mockResolvedValue({ data: null, error: { message: 'boom' } })
    const { resp, status } = await chamar()
    expect(status).toBe(500)
    expect(await resp.text()).not.toContain('boom')
    expect(console.error).toHaveBeenCalledTimes(1)
    const logado = String(vi.mocked(console.error).mock.calls[0][0])
    expect(logado).not.toContain(SEGREDO)
    expect(logado).not.toContain(ID1)
  })

  it('RPC lançou exceção ⇒ 500', async () => {
    rpcMock.mockRejectedValue(new Error('rede'))
    expect((await chamar()).status).toBe(500)
  })
})
