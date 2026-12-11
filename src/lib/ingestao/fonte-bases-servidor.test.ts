import { beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('server-only', () => ({}))

// Dublê do cliente: `rpc` no PROTÓTIPO e tocando `this` (um vi.fn solto passaria com o bug do `this` destacado).
const rpcMock = vi.fn()
class ClienteFalso {
  rpc(this: ClienteFalso, fn: string) {
    if (!(this instanceof ClienteFalso)) throw new TypeError('this perdido')
    return rpcMock(fn)
  }
}
const getServerClient = vi.fn()
vi.mock('@/lib/supabase/server', () => ({ getServerClient: () => getServerClient() }))

import { FONTES_TODAS_UPLOAD, BASES_COM_FONTE } from './fonte-bases'
import { lerFontesBases } from './fonte-bases-servidor'

const payload = (over: Record<string, object> = {}) =>
  BASES_COM_FONTE.map(base => ({ base, fonte: 'upload', espelho_ate: null, promovida_em: null, ...(over[base] ?? {}) }))

describe('lerFontesBases', () => {
  beforeEach(() => {
    rpcMock.mockReset()
    getServerClient.mockReset()
    getServerClient.mockResolvedValue(new ClienteFalso())
    vi.spyOn(console, 'error').mockImplementation(() => {})
  })

  it('chama fonte_bases e devolve as fontes', async () => {
    rpcMock.mockResolvedValue({
      data: payload({ 'lancamentos-operacao': { fonte: 'api', espelho_ate: '2026-12-11T13:42:00Z' } }),
      error: null,
    })
    const f = await lerFontesBases()
    expect(rpcMock).toHaveBeenCalledWith('fonte_bases')
    expect(f['lancamentos-operacao']).toEqual({ fonte: 'api', espelhoAte: '2026-12-11T13:42:00Z', promovidaEm: null })
    expect(f['contas-receber']).toEqual({ fonte: 'upload' })
  })

  it('erro de RPC ⇒ tudo upload, sem lançar', async () => {
    rpcMock.mockResolvedValue({ data: null, error: { message: 'boom' } })
    expect(await lerFontesBases()).toEqual(FONTES_TODAS_UPLOAD)
    expect(console.error).toHaveBeenCalled()
  })

  it('rejeição (rede) ⇒ tudo upload, sem lançar', async () => {
    rpcMock.mockRejectedValue(new Error('rede'))
    expect(await lerFontesBases()).toEqual(FONTES_TODAS_UPLOAD)
    expect(console.error).toHaveBeenCalled()
  })

  it('falha ao criar o cliente (sem sessão/env) ⇒ tudo upload, sem lançar', async () => {
    getServerClient.mockRejectedValue(new Error('env ausente'))
    expect(await lerFontesBases()).toEqual(FONTES_TODAS_UPLOAD)
  })
})
