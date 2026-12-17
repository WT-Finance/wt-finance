import { describe, expect, it, vi } from 'vitest'
import { createElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import UltimaAtualizacao from '@/components/metas/ultima-atualizacao'
import { fmtDataHoraLongoSP } from '@/lib/fmt'
import {
  BASES_COM_FONTE,
  FONTES_TODAS_UPLOAD,
  carimboDaBase,
  carimboDoCaixaGeral,
  textoCarimboApi,
  type FontesBases,
} from './fonte-bases'
import { interpretarFontes } from './fonte-bases-rpc'
import { BASES_INGESTAO } from './bases'

// Relógio injetável: nenhum teste depende do dia de execução.
// 2026-12-11T15:00:00Z = 12:00 em São Paulo (UTC-3), 11/12.
const AGORA = Date.parse('2026-12-11T15:00:00Z')

function res(data: unknown, error: { message: string } | null = null) {
  return { data, error }
}

const payloadTodasUpload = BASES_COM_FONTE.map(base => ({ base, fonte: 'upload', espelho_ate: null, promovida_em: null }))

describe('BASES_COM_FONTE', () => {
  it('as 6 chaves são identificadores de base da ingestão', () => {
    expect(BASES_COM_FONTE).toHaveLength(6)
    expect(BASES_COM_FONTE[5]).toBe('demonstrativo-competencia')
    for (const b of BASES_COM_FONTE) expect(BASES_INGESTAO as readonly string[]).toContain(b)
  })
})

describe('textoCarimboApi — modo API', () => {
  it('instante de HOJE em SP: "Atualizado às HH:MM · API Monde"', () => {
    // 13:42Z = 10:42 SP, 11/12 (mesmo dia de AGORA)
    expect(textoCarimboApi('2026-12-11T13:42:00Z', AGORA)).toBe('Atualizado às 10:42 · API Monde')
  })
  it('outro dia: "Atualizado em DD/MM às HH:MM · API Monde"', () => {
    expect(textoCarimboApi('2026-12-10T17:05:00Z', AGORA)).toBe('Atualizado em 10/12 às 14:05 · API Monde')
  })
  it('com rótulo da base', () => {
    expect(textoCarimboApi('2026-12-11T13:42:00Z', AGORA, 'Caixa')).toBe('Caixa · Atualizado às 10:42 · API Monde')
  })
  it('perto da meia-noite em SP: 02:30Z é 23:30 do dia ANTERIOR', () => {
    // agora = 11/12 12:00 SP; o dado é 11/12 02:30Z = 10/12 23:30 SP → outro dia
    expect(textoCarimboApi('2026-12-11T02:30:00Z', AGORA)).toBe('Atualizado em 10/12 às 23:30 · API Monde')
    // agora = 11/12 02:30Z (= 10/12 23:30 SP): o mesmo instante é "hoje" em SP, mesmo já sendo dia 11 em UTC
    expect(textoCarimboApi('2026-12-11T02:30:00Z', Date.parse('2026-12-11T02:45:00Z'))).toBe('Atualizado às 23:30 · API Monde')
  })
  it('meia-noite em SP mostra 00:xx (nunca 24:xx)', () => {
    expect(textoCarimboApi('2026-12-11T03:05:00Z', AGORA)).toBe('Atualizado às 00:05 · API Monde')
  })
  it('data ausente ou inválida → null (não inventa data)', () => {
    expect(textoCarimboApi(null, AGORA)).toBeNull()
    expect(textoCarimboApi('não é data', AGORA)).toBeNull()
  })
})

describe('interpretarFontes — fail-safe', () => {
  it('payload normal com tudo em upload', () => {
    expect(interpretarFontes(res(payloadTodasUpload))).toEqual(FONTES_TODAS_UPLOAD)
  })

  it('uma base em api carrega espelho_ate e promovida_em; as outras seguem em upload', () => {
    const payload = payloadTodasUpload.map(p =>
      p.base === 'contas-receber'
        ? { ...p, fonte: 'api', espelho_ate: '2026-12-11T13:42:00Z', promovida_em: '2026-12-10T12:00:00Z' }
        : p)
    const f = interpretarFontes(res(payload))
    expect(f['contas-receber']).toEqual({ fonte: 'api', espelhoAte: '2026-12-11T13:42:00Z', promovidaEm: '2026-12-10T12:00:00Z' })
    expect(f['lancamentos-aberto']).toEqual({ fonte: 'upload' })
  })

  it('erro de RPC ⇒ tudo upload, com console.error', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {})
    expect(interpretarFontes(res(null, { message: 'permission denied' }))).toEqual(FONTES_TODAS_UPLOAD)
    expect(spy).toHaveBeenCalled()
    spy.mockRestore()
  })

  it('payload fora do formato ⇒ tudo upload, com console.error', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {})
    expect(interpretarFontes(res({ nao: 'e array' }))).toEqual(FONTES_TODAS_UPLOAD)
    expect(interpretarFontes(res(null))).toEqual(FONTES_TODAS_UPLOAD)
    expect(interpretarFontes(res([{ base: 1 }]))).toEqual(FONTES_TODAS_UPLOAD)
    expect(spy).toHaveBeenCalled()
    spy.mockRestore()
  })

  it('base ausente ⇒ upload naquela base (as demais valem), com console.error', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {})
    const payload = payloadTodasUpload
      .filter(p => p.base !== 'lancamentos-operacao')
      .map(p => (p.base === 'lancamentos-aberto' ? { ...p, fonte: 'api', espelho_ate: '2026-12-11T13:42:00Z' } : p))
    const f = interpretarFontes(res(payload))
    expect(f['lancamentos-operacao']).toEqual({ fonte: 'upload' })
    expect(f['lancamentos-aberto'].fonte).toBe('api')
    expect(spy).toHaveBeenCalled()
    spy.mockRestore()
  })

  it('fonte desconhecida ⇒ upload (o payload inteiro não cai)', () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {})
    const payload = payloadTodasUpload.map(p => (p.base === 'contas-receber' ? { ...p, fonte: 'quantica' } : p))
    expect(interpretarFontes(res(payload))).toEqual(FONTES_TODAS_UPLOAD)
    spy.mockRestore()
  })

  it('api com espelho_ate nulo ou ilegível ⇒ espelhoAte null ⇒ sem carimbo', () => {
    const payload = payloadTodasUpload.map(p =>
      p.base === 'lancamentos-movimentacao' ? { ...p, fonte: 'api', espelho_ate: 'lixo' }
      : p.base === 'lancamentos-aberto' ? { ...p, fonte: 'api', espelho_ate: null }
      : p)
    const f = interpretarFontes(res(payload))
    expect(f['lancamentos-movimentacao']).toMatchObject({ fonte: 'api', espelhoAte: null })
    expect(carimboDaBase(f['lancamentos-movimentacao'], '2026-12-01T00:00:00Z')).toEqual({ iso: null, fonte: 'api' })
    expect(carimboDaBase(f['lancamentos-aberto'], '2026-12-01T00:00:00Z')).toEqual({ iso: null, fonte: 'api' })
  })
})

describe('carimboDaBase', () => {
  it('upload: devolve o instante de hoje, intocado (inclusive null)', () => {
    expect(carimboDaBase({ fonte: 'upload' }, '2026-12-01T10:00:00Z')).toEqual({ iso: '2026-12-01T10:00:00Z', fonte: 'upload' })
    expect(carimboDaBase({ fonte: 'upload' }, null)).toEqual({ iso: null, fonte: 'upload' })
  })
  it('api: usa espelho_ate e ignora o instante do upload', () => {
    expect(carimboDaBase({ fonte: 'api', espelhoAte: '2026-12-11T13:42:00Z', promovidaEm: null }, '2026-12-01T10:00:00Z'))
      .toEqual({ iso: '2026-12-11T13:42:00Z', fonte: 'api' })
  })
})

describe('carimboDoCaixaGeral — api só se Movimentação E Em aberto estiverem em api', () => {
  const api = (espelhoAte: string | null) => ({ fonte: 'api', espelhoAte, promovidaEm: null }) as const
  const mk = (mov: FontesBases['lancamentos-movimentacao'], aberto: FontesBases['lancamentos-aberto']): FontesBases =>
    ({ ...FONTES_TODAS_UPLOAD, 'lancamentos-movimentacao': mov, 'lancamentos-aberto': aberto })

  it('as duas em upload ⇒ carimbo de hoje', () => {
    expect(carimboDoCaixaGeral(FONTES_TODAS_UPLOAD, '2026-12-01T10:00:00Z')).toEqual({ iso: '2026-12-01T10:00:00Z', fonte: 'upload' })
  })
  it('só uma em api ⇒ carimbo de hoje (o fato é misto)', () => {
    expect(carimboDoCaixaGeral(mk(api('2026-12-11T13:00:00Z'), { fonte: 'upload' }), '2026-12-01T10:00:00Z'))
      .toEqual({ iso: '2026-12-01T10:00:00Z', fonte: 'upload' })
    expect(carimboDoCaixaGeral(mk({ fonte: 'upload' }, api('2026-12-11T13:00:00Z')), '2026-12-01T10:00:00Z').fonte).toBe('upload')
  })
  it('as duas em api ⇒ o espelho mais ANTIGO dos dois', () => {
    expect(carimboDoCaixaGeral(mk(api('2026-12-11T13:00:00Z'), api('2026-12-11T12:30:00Z')), null))
      .toEqual({ iso: '2026-12-11T12:30:00Z', fonte: 'api' })
  })
  it('as duas em api e uma sem espelho ⇒ sem carimbo', () => {
    expect(carimboDoCaixaGeral(mk(api('2026-12-11T13:00:00Z'), api(null)), '2026-12-01T10:00:00Z'))
      .toEqual({ iso: null, fonte: 'api' })
  })
})

describe('UltimaAtualizacao — render', () => {
  const texto = (html: string) => html.replace(/<[^>]*>/g, '').replace(/&amp;/g, '&')
  const ISO = '2026-07-13T14:35:00Z' // 11:35 em SP

  it('sem a prop de fonte: texto de hoje (prefixo + data longa), sem ícone de alerta', () => {
    const html = renderToStaticMarkup(createElement(UltimaAtualizacao, {
      iso: ISO, prefixo: 'Caixa · Última atualização em', iconSize: 12, vigiarAtraso: false,
    }))
    expect(texto(html)).toBe(`Caixa · Última atualização em ${fmtDataHoraLongoSP(ISO)}`)
    expect(texto(html)).toBe('Caixa · Última atualização em 13 de julho de 2026, 11:35')
  })

  it('fonte="upload" explícita é IDÊNTICA ao default (mesma marcação)', () => {
    const props = { iso: ISO, prefixo: 'Em aberto · Última atualização em', iconSize: 12, vigiarAtraso: false }
    expect(renderToStaticMarkup(createElement(UltimaAtualizacao, { ...props, fonte: 'upload', rotulo: 'Em aberto' })))
      .toBe(renderToStaticMarkup(createElement(UltimaAtualizacao, props)))
  })

  it('fonte="api": texto do carimbo API (rótulo + Atualizado ... · API Monde) e nunca a data longa', () => {
    const html = renderToStaticMarkup(createElement(UltimaAtualizacao, {
      iso: new Date().toISOString(), prefixo: 'Caixa · Última atualização em', iconSize: 12, vigiarAtraso: false,
      fonte: 'api', rotulo: 'Caixa',
    }))
    expect(texto(html)).toMatch(/^Caixa · Atualizado às \d{2}:\d{2} · API Monde$/)
  })

  it('fonte="api" com data inválida ou nula ⇒ nada', () => {
    expect(renderToStaticMarkup(createElement(UltimaAtualizacao, { iso: null, fonte: 'api' }))).toBe('')
    expect(renderToStaticMarkup(createElement(UltimaAtualizacao, { iso: 'lixo', fonte: 'api' }))).toBe('')
  })
})
