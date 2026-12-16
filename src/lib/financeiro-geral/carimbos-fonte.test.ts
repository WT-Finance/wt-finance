import { describe, expect, it } from 'vitest'
import { FONTES_TODAS_UPLOAD, type FontesBases } from '@/lib/ingestao/fonte-bases'
import { FONTE_ANTECIPACOES, FONTE_CAIXA, FONTE_CONTAS_A_RECEBER, carimbosDaPagina } from './carimbos'
import { fixtureGeral } from './fixture'

// v6.6.3/M6c — o carimbo da Geral por fonte. Com tudo em `upload` (ou sem o 2º argumento) o resultado é o de hoje.
const d = fixtureGeral('normal', '2026-10-26', [2026])
const api = (espelhoAte: string | null) => ({ fonte: 'api', espelhoAte, promovidaEm: null }) as const
const fontes = (over: Partial<FontesBases>): FontesBases => ({ ...FONTES_TODAS_UPLOAD, ...over })

describe('carimbosDaPagina com fontes', () => {
  it('upload em todas (explícito) ≡ sem o argumento ≡ o carimbo de hoje', () => {
    const hoje = carimbosDaPagina(d)
    expect(carimbosDaPagina(d, FONTES_TODAS_UPLOAD)).toEqual(hoje)
    expect(hoje).toEqual([
      { fonte: FONTE_CONTAS_A_RECEBER, iso: '2026-10-15T16:42:10+00:00' },
      { fonte: FONTE_CAIXA, iso: '2026-10-15T16:42:10+00:00' },
      { fonte: FONTE_ANTECIPACOES, iso: '2026-09-22T13:05:00+00:00' },
    ])
    for (const c of carimbosDaPagina(d, FONTES_TODAS_UPLOAD)) expect(c).not.toHaveProperty('origem')
  })

  it('Contas a receber em api: o instante do espelho, marcado como api; as outras linhas intocadas', () => {
    const r = carimbosDaPagina(d, fontes({ 'contas-receber': api('2026-12-11T13:42:00Z') }))
    expect(r[0]).toEqual({ fonte: FONTE_CONTAS_A_RECEBER, iso: '2026-12-11T13:42:00Z', origem: 'api' })
    expect(r[1]).toEqual({ fonte: FONTE_CAIXA, iso: '2026-10-15T16:42:10+00:00' })
    expect(r[2]).toEqual({ fonte: FONTE_ANTECIPACOES, iso: '2026-09-22T13:05:00+00:00' })
  })

  it('Contas a receber em api sem espelho_ate: a linha some (não cai na data do upload)', () => {
    const r = carimbosDaPagina(d, fontes({ 'contas-receber': api(null) }))
    expect(r.map(c => c.fonte)).toEqual([FONTE_CAIXA, FONTE_ANTECIPACOES])
  })

  it('Caixa: só uma das duas bases em api ⇒ carimbo de hoje', () => {
    const r = carimbosDaPagina(d, fontes({ 'lancamentos-movimentacao': api('2026-12-11T13:42:00Z') }))
    expect(r[1]).toEqual({ fonte: FONTE_CAIXA, iso: '2026-10-15T16:42:10+00:00' })
  })

  it('Caixa: as duas em api ⇒ espelho mais antigo, marcado como api', () => {
    const r = carimbosDaPagina(d, fontes({
      'lancamentos-movimentacao': api('2026-12-11T13:42:00Z'),
      'lancamentos-aberto': api('2026-12-11T13:00:00Z'),
    }))
    expect(r[1]).toEqual({ fonte: FONTE_CAIXA, iso: '2026-12-11T13:00:00Z', origem: 'api' })
  })

  it('Antecipações não muda com nenhuma chave em api', () => {
    const tudoApi = fontes({
      'lancamentos-movimentacao': api('2026-12-11T13:42:00Z'),
      'lancamentos-aberto': api('2026-12-11T13:42:00Z'),
      'contas-receber': api('2026-12-11T13:42:00Z'),
    })
    expect(carimbosDaPagina(d, tudoApi)[2]).toEqual({ fonte: FONTE_ANTECIPACOES, iso: '2026-09-22T13:05:00+00:00' })
  })
})
