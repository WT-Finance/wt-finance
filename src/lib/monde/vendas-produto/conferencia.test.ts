import { describe, it, expect, vi, beforeEach } from 'vitest'

// conferencia.ts importa as camadas de alarme/e-mail (server-only, admin client): neutralizadas como em
// alarme.test.ts. Os alarmes reais são INJETADOS nos testes de I/O; aqui só o carregamento é mockado.
vi.mock('server-only', () => ({}))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => { throw new Error('admin real não deve ser chamado') } }))
vi.mock('@/lib/email/alarme-ingestao', () => ({ enviarAlarmeIngestao: vi.fn() }))

import type { MondeDb } from '../ingest'
import { comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { templateAlarmeIngestao, type AlarmeVendasApiDivergencia } from '@/lib/email/template'
import {
  decidirAlarmeConferencia, lerResultadoConferencia, formatarAmostra, executarConferenciaVendas,
  TIPO_ALARME_DIVERGENCIA, CHAVE_ALARME_DIVERGENCIA, type DependenciasAlarme,
} from './conferencia'

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}) })

const OK = {
  janela: { de: '2023-01-02', ate: '2026-11-30' }, vendas_upload: 30_000, vendas_api: 29_990, iguais: 29_980,
  reais: 0, em_transito: 4, dias_pendentes: 0, amostra: [],
}
const COM_REAIS = {
  ...OK, reais: 3, iguais: 29_970,
  amostra: [
    { venda_numero: 74822, valor_upload: 100.5, valor_api: 120.5, pagante: 'NOME QUE NAO PODE SAIR' },
    { venda_numero: '74823', receitas_upload: 10, receitas_api: 12, vendedor: 'OUTRO NOME' },
    { sem_numero: 1 },
    'lixo',
  ],
}

describe('lerResultadoConferencia', () => {
  it('lê o retorno completo', () => {
    expect(lerResultadoConferencia(COM_REAIS)).toMatchObject({
      sem_upload: false, reais: 3, em_transito: 4, vendas_upload: 30_000, vendas_api: 29_990, janela_de: '2023-01-02', janela_ate: '2026-11-30',
    })
  })
  it('sem_upload:true não exige contagens', () => {
    expect(lerResultadoConferencia({ sem_upload: true })).toMatchObject({ sem_upload: true, reais: 0 })
  })
  it('retorno malformado ou sem contagem ⇒ null (nunca vira "zero divergências")', () => {
    expect(lerResultadoConferencia(null)).toBeNull()
    expect(lerResultadoConferencia('x')).toBeNull()
    expect(lerResultadoConferencia({})).toBeNull()
    expect(lerResultadoConferencia({ ...OK, reais: null })).toBeNull()
    expect(lerResultadoConferencia({ ...OK, reais: -1 })).toBeNull()
  })
})

describe('formatarAmostra — allowlist', () => {
  it('só número da venda e valores; nome de pessoa nunca é repassado', () => {
    const a = formatarAmostra(COM_REAIS.amostra)
    expect(a).toEqual([
      'venda 74822 — valor_upload=100.5, valor_api=120.5',
      'venda 74823 — receitas_upload=10, receitas_api=12',
    ])
    expect(a.join(' ')).not.toMatch(/NOME|OUTRO/)
  })
  it('trunca no máximo', () => {
    const muitos = Array.from({ length: 20 }, (_, i) => ({ venda_numero: i + 1 }))
    expect(formatarAmostra(muitos)).toHaveLength(5)
    expect(formatarAmostra(muitos, 2)).toHaveLength(2)
  })
})

describe('decidirAlarmeConferencia — decisão pura', () => {
  it('reais > 0 ⇒ abre o alarme com contagens e amostra curta', () => {
    const d = decidirAlarmeConferencia(lerResultadoConferencia(COM_REAIS))
    expect(d).toEqual({
      acao: 'abrir',
      alarme: {
        tipo: 'vendas_api_divergencia', reais: 3, emTransito: 4, vendasUpload: 30_000, vendasApi: 29_990,
        janelaDe: '2023-01-02', janelaAte: '2026-11-30',
        amostra: ['venda 74822 — valor_upload=100.5, valor_api=120.5', 'venda 74823 — receitas_upload=10, receitas_api=12'],
      },
    })
  })
  it('reais = 0 ⇒ resolve (mesmo com divergências em trânsito)', () => {
    expect(decidirAlarmeConferencia(lerResultadoConferencia(OK))).toEqual({ acao: 'resolver' })
  })
  it('reais = 0 com dias pendentes ⇒ comparação parcial: não resolve', () => {
    expect(decidirAlarmeConferencia(lerResultadoConferencia({ ...OK, dias_pendentes: 2 })))
      .toEqual({ acao: 'nada', motivo: 'parcial' })
  })
  it('reais > 0 com dias pendentes ⇒ abre mesmo assim (divergência real é real)', () => {
    expect(decidirAlarmeConferencia(lerResultadoConferencia({ ...COM_REAIS, dias_pendentes: 2 })).acao).toBe('abrir')
  })
  it('dias_pendentes ausente ou malformado ⇒ ilegível (nunca vira 0 e resolve)', () => {
    const semCampo: Record<string, unknown> = { ...OK }
    delete semCampo.dias_pendentes
    expect(lerResultadoConferencia(semCampo)).toBeNull()
    expect(lerResultadoConferencia({ ...OK, dias_pendentes: 'x' })).toBeNull()
    expect(decidirAlarmeConferencia(lerResultadoConferencia(semCampo))).toEqual({ acao: 'nada', motivo: 'resultado_ilegivel' })
  })
  it('sem upload ⇒ não alarma nem resolve', () => {
    expect(decidirAlarmeConferencia(lerResultadoConferencia({ sem_upload: true }))).toEqual({ acao: 'nada', motivo: 'sem_upload' })
  })
  it('retorno ilegível ⇒ não alarma nem resolve', () => {
    expect(decidirAlarmeConferencia(null)).toEqual({ acao: 'nada', motivo: 'resultado_ilegivel' })
  })
})

function criar(retorno: unknown, erro: unknown = null) {
  const chamadas: { fn: string; args: Record<string, unknown> | undefined }[] = []
  const db: MondeDb = { rpc: async (fn, args) => { chamadas.push({ fn, args }); return { data: retorno, error: erro } } }
  const alarmes = {
    abrirIncidente: vi.fn(async () => ({ novo: true, id: 'inc-1' })),
    resolverIncidente: vi.fn(async () => {}),
    marcarNotificado: vi.fn(async () => {}),
    enviarAlarmeIngestao: vi.fn(async () => ({ ok: true })),
  }
  return { db, chamadas, alarmes, deps: alarmes as unknown as DependenciasAlarme }
}

describe('executarConferenciaVendas — I/O', () => {
  it('chama monde_vp_conferir com folga 5 min e amostra 50 por padrão', async () => {
    const { db, chamadas, deps } = criar(OK)
    await executarConferenciaVendas({ db, alarmes: deps })
    expect(chamadas).toEqual([{ fn: 'monde_vp_conferir', args: { p_folga_min: 5, p_amostra: 50 } }])
    const c2 = criar(OK)
    await executarConferenciaVendas({ db: c2.db, alarmes: c2.deps, folgaMin: 10, amostra: 7 })
    expect(c2.chamadas[0].args).toEqual({ p_folga_min: 10, p_amostra: 7 })
  })

  it('reais > 0 e incidente NOVO: abre com chave estável, envia o e-mail e marca notificado', async () => {
    const { db, alarmes, deps } = criar(COM_REAIS)
    const s = await executarConferenciaVendas({ db, alarmes: deps })
    expect(alarmes.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_DIVERGENCIA, CHAVE_ALARME_DIVERGENCIA, expect.objectContaining({ tipo: 'vendas_api_divergencia', reais: 3 }))
    expect(alarmes.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(alarmes.marcarNotificado).toHaveBeenCalledWith('inc-1')
    expect(alarmes.resolverIncidente).not.toHaveBeenCalled()
    expect(s.notificado).toBe(true)
  })

  it('reais > 0 com incidente JÁ aberto: não reenvia o e-mail todo dia', async () => {
    const { db, alarmes, deps } = criar(COM_REAIS)
    alarmes.abrirIncidente.mockResolvedValueOnce({ novo: false, id: 'inc-1' })
    const s = await executarConferenciaVendas({ db, alarmes: deps })
    expect(alarmes.enviarAlarmeIngestao).not.toHaveBeenCalled()
    expect(alarmes.marcarNotificado).not.toHaveBeenCalled()
    expect(s.notificado).toBe(false)
  })

  it('envio falho: NÃO marca notificado (o vigia reenvia) e NÃO lança', async () => {
    const { db, alarmes, deps } = criar(COM_REAIS)
    alarmes.enviarAlarmeIngestao.mockResolvedValueOnce({ ok: false, erro: 'SMTP' } as never)
    const s = await executarConferenciaVendas({ db, alarmes: deps })
    expect(alarmes.marcarNotificado).not.toHaveBeenCalled()
    expect(s.notificado).toBe(false)
  })

  it('reais = 0 resolve o incidente aberto', async () => {
    const { db, alarmes, deps } = criar(OK)
    await executarConferenciaVendas({ db, alarmes: deps })
    expect(alarmes.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_DIVERGENCIA, CHAVE_ALARME_DIVERGENCIA)
    expect(alarmes.abrirIncidente).not.toHaveBeenCalled()
  })

  it('sem_upload e retorno ilegível: nem abre nem resolve', async () => {
    for (const retorno of [{ sem_upload: true }, { lixo: true }]) {
      const { db, alarmes, deps } = criar(retorno)
      await executarConferenciaVendas({ db, alarmes: deps })
      expect(alarmes.abrirIncidente).not.toHaveBeenCalled()
      expect(alarmes.resolverIncidente).not.toHaveBeenCalled()
    }
  })

  it('erro da RPC lança (a rota registra a execução como erro)', async () => {
    const { db, deps } = criar(null, { message: 'timeout' })
    await expect(executarConferenciaVendas({ db, alarmes: deps })).rejects.toThrow(/monde_vp_conferir falhou/)
  })
})

describe('alarme vendas_api_divergencia — e-mail, reenvio e rótulo', () => {
  const alarme: AlarmeVendasApiDivergencia = {
    tipo: 'vendas_api_divergencia', reais: 3, emTransito: 4, vendasUpload: 30_000, vendasApi: 29_990,
    janelaDe: '2023-01-02', janelaAte: '2026-11-30', amostra: ['venda 74822 — valor_upload=100.5, valor_api=120.5'],
  }

  it('o e-mail EXIGE os dados no corpo (assunto, contagens, período em pt-BR e amostra)', () => {
    const t = templateAlarmeIngestao(alarme, { teste: false, link: null })
    expect(t.assunto).toContain('3 venda(s) da API divergem do upload')
    for (const trecho of ['30.000', '29.990', '02/01/2023 a 30/11/2026', 'venda 74822 — valor_upload=100.5, valor_api=120.5', 'Em trânsito']) {
      expect(t.text).toContain(trecho)
      expect(t.html).toContain(trecho)
    }
  })

  it('sem período, o e-mail sai sem a linha (não imprime "null")', () => {
    const t = templateAlarmeIngestao({ ...alarme, janelaDe: null, janelaAte: null }, { teste: false, link: null })
    expect(t.text).not.toContain('Período conferido')
    expect(t.text).not.toContain('null')
  })

  it('o detalhe gravado é reidratado pelo vigia (sem o ramo o reenvio sumiria em silêncio)', () => {
    expect(comoAlarmeIngestao(TIPO_ALARME_DIVERGENCIA, alarme)).toEqual(alarme)
    expect(comoAlarmeIngestao(TIPO_ALARME_DIVERGENCIA, { ...alarme, reais: 'três' })).toBeNull()
    expect(comoAlarmeIngestao(TIPO_ALARME_DIVERGENCIA, { ...alarme, amostra: [1] })).toBeNull()
  })
})
