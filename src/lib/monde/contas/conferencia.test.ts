import { describe, it, expect, vi, beforeEach } from 'vitest'

// conferencia.ts importa as camadas de alarme/e-mail (server-only, admin client): neutralizadas como em
// vendas-produto/conferencia.test.ts. Os alarmes reais são INJETADOS nos testes de I/O.
vi.mock('server-only', () => ({}))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => { throw new Error('admin real não deve ser chamado') } }))
vi.mock('@/lib/email/alarme-ingestao', () => ({ enviarAlarmeIngestao: vi.fn() }))

import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { templateAlarmeIngestao, type AlarmeContasApiDivergencia } from '@/lib/email/template'
import { rotuloAlarme } from '@/components/admin/ingestao/tipos'
import {
  avaliarPortao, decidirAlarmeContas, executarConferenciaContas, lerConferir, lerGravacao, linhaAmostra,
  statusDaExecucao, TIPO_ALARME_CONTAS, type ApiConferencia, type BaseConferida, type ConferirPronta, type SaidaBase,
} from './conferencia'

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}) })

const T_UP = '2026-12-03T12:00:00+00:00'
const CORTE = '2026-12-03T11:55:00+00:00'
const LIDO = '2026-12-04T10:00:00+00:00'
const ANTIGO = '2026-12-01T10:00:00+00:00'
const VARR_OK = { id: 1, iniciada_em: '2026-12-03T13:00:00+00:00', concluida_em: '2026-12-03T13:30:00+00:00' }
const HISTORICO = { ct_historico_concluido_em: '2026-12-03T10:00:00+00:00' }

function portaoMov(over: Record<string, unknown> = {}) {
  return {
    dias_sem_leitura: 0, dias_sem_leitura_amostra: [], dias_lidos_antes_de_t_upload: 0, movimentos_sem_detalhe: 0,
    movimentos_sem_conta: 0, fila_contas_liquidadas_na_janela: 0, fila_contas_liquidadas_na_janela_com_falha: 0,
    movimentos_multi_conta: 0, ...over,
  }
}

interface Over { portao?: Record<string, unknown>; divergentes?: unknown[]; total?: number; truncado?: boolean; janela?: unknown }
function pronta(base: BaseConferida, over: Over = {}) {
  const divergentes = over.divergentes ?? []
  return {
    situacao: 'pronta',
    carga: { carga_id: `carga-${base}`, t_upload: T_UP },
    folga_min: 5, corte: CORTE,
    janela: over.janela ?? (base === 'lancamentos-aberto' ? { inicio: null, fim: null } : { inicio: '2026-11-01', fim: '2026-11-30' }),
    portao: {
      varredura_abertas: VARR_OK, fila_prioridade_0: 0, fila_prioridade_1: 0, fila_com_falha: 0,
      ...(base === 'lancamentos-movimentacao' ? portaoMov() : {}), ...over.portao,
    },
    contagens: { titulos_upload: 1000, titulos_api: 998, iguais: 1000 - divergentes.length, divergentes: over.total ?? divergentes.length },
    divergentes, truncado: over.truncado ?? false,
  }
}
function div(chave: string, over: Record<string, unknown> = {}) {
  return {
    chave, numero: chave.split('|')[0], data: '2026-11-20', valor_upload: 100, valor_api: 90,
    contas: [`c-${chave}`], alteracao: null, detalhe_lido_em: LIDO, ...over,
  }
}

type Fila = unknown[]
function criar(conferir: Partial<Record<BaseConferida, Fila>>, controle: Record<string, string> = {}, gravarRet?: (a: Record<string, unknown>) => unknown) {
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const ctl = new Map(Object.entries(controle))
  /** `pendente` = quantas gravações do pendente de alarme (valor não vazio) ainda devem falhar. */
  const falhar = { pendente: 0 }
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      switch (fn) {
        case 'monde_ct_conferir': {
          const fila = conferir[args.p_base as BaseConferida] ?? [{ situacao: 'sem_carga' }]
          const v = fila.length > 1 ? fila.shift() : fila[0]
          if (v === 'ERRO_DETALHE') return { data: null, error: { code: '23505', message: 'NUMERO_DUPLICADO: título duplicado SEGREDO-999', details: 'Key (numero)=(SEGREDO-123) ja existe', hint: 'dica SEGREDO' } }
          return v === 'ERRO' ? { data: null, error: { message: 'timeout' } } : { data: v, error: null }
        }
        case 'monde_ingest_control_get': return { data: ctl.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ct_controle_gravar':
          if (falhar.pendente > 0 && (args.p_itens as { chave: string; valor: string }[]).some((i) => i.chave.startsWith('ct_alarme_pendente:') && i.valor !== '')) {
            falhar.pendente--
            return { data: null, error: { code: '57014', message: 'canceling statement due to statement timeout' } }
          }
          for (const i of args.p_itens as { chave: string; valor: string }[]) ctl.set(i.chave, i.valor)
          return { data: (args.p_itens as unknown[]).length, error: null }
        case 'monde_ct_conferencia_gravar': {
          if (gravarRet) return { data: gravarRet(args), error: null }
          const r = args.p_resultado as { portao_verde: boolean; excedente?: number; divergentes: { classe: string }[] }
          const reais = r.divergentes.filter((d) => d.classe === 'real').length
          const nao = r.divergentes.filter((d) => d.classe === 'nao_classificada').length + (r.excedente ?? 0)
          return { data: { id: 1, completa: r.portao_verde && nao === 0, reais, nao_classificadas: nao }, error: null }
        }
        case 'monde_ct_alteracoes_registrar': return { data: (args.p_itens as unknown[]).length, error: null }
        default: return { data: null, error: { message: `rpc inesperada ${fn}` } }
      }
    },
  }
  const alarme = {
    abrirIncidente: vi.fn<DependenciasAlarme['abrirIncidente']>(async () => ({ novo: true, id: 'inc-1' })),
    resolverIncidente: vi.fn<DependenciasAlarme['resolverIncidente']>(async () => true),
    marcarNotificado: vi.fn(async () => {}),
    enviarAlarmeIngestao: vi.fn(async () => ({ ok: true })),
  }
  const api = {
    relerDetalhes: vi.fn(async (ids: string[]) => ({ lidas: ids.length, excluidas: 0, falhas: 0 })),
    instantesDeLogs: vi.fn<ApiConferencia['instantesDeLogs']>(async () => []),
    buscarPorNumero: vi.fn<ApiConferencia['buscarPorNumero']>(async () => []),
  }
  const comApi = vi.fn(async <T,>(fn: (a: ApiConferencia) => Promise<T>) => fn(api))
  const onLog = vi.fn()
  const run = (extra: { comApi?: typeof comApi | (() => Promise<null>); tetos?: { releitura?: number; numero?: number; logs?: number } } = {}) =>
    executarConferenciaContas({
      db, comApi: (extra.comApi ?? comApi) as never, onLog, alarme: alarme as unknown as DependenciasAlarme, tetos: extra.tetos, recuoPendenteMs: 0,
    })
  const ult = (fn: string) => chamadas.filter((c) => c.fn === fn).slice(-1)[0]
  const todas = (fn: string) => chamadas.filter((c) => c.fn === fn)
  return { db, chamadas, ctl, alarme, api, comApi, onLog, run, ult, todas, falhar }
}
const da = (s: SaidaBase[], b: BaseConferida) => s.find((x) => x.base === b) as SaidaBase
const AB = 'lancamentos-aberto' as const
const MV = 'lancamentos-movimentacao' as const
const CR = 'contas-receber' as const
const resultadoGravado = (c: ReturnType<typeof criar>) => c.ult('monde_ct_conferencia_gravar')?.args.p_resultado as Record<string, unknown> & { divergentes: { chave: string; classe: string }[] }

describe('lerConferir / lerGravacao — ilegível nunca vira zero', () => {
  it('lê o retorno completo e as situações sem carga', () => {
    expect(lerConferir({ situacao: 'sem_carga' }, AB)).toEqual({ situacao: 'sem_carga' })
    expect(lerConferir({ situacao: 'ja_conferida' }, AB)).toEqual({ situacao: 'ja_conferida' })
    expect(lerConferir(pronta(AB, { divergentes: [div('A|1')] }), AB)).toMatchObject({ situacao: 'pronta', cargaId: `carga-${AB}`, contagens: { divergentes: 1 } })
  })
  it('malformado ⇒ null', () => {
    expect(lerConferir(null, AB)).toBeNull()
    expect(lerConferir({ situacao: 'pronta' }, AB)).toBeNull()
    expect(lerConferir({ ...pronta(AB), contagens: { titulos_upload: 1 } }, AB)).toBeNull()
    expect(lerConferir({ ...pronta(AB), divergentes: [{ numero: 'x' }] }, AB)).toBeNull()
    expect(lerConferir({ ...pronta(AB), divergentes: [div('A|1', { alteracao: { inicio: 'lixo' } })] }, AB)).toBeNull()
    expect(lerConferir({ ...pronta(AB), portao: { fila_prioridade_0: 0 } }, AB)).toBeNull()
    // Movimentação sem os campos do portão da Movimentação
    expect(lerConferir(pronta(AB), MV)).toBeNull()
  })
  it('gravação ilegível ⇒ null', () => {
    expect(lerGravacao({ id: 1, completa: true, reais: 0, nao_classificadas: 0 })).toEqual({ completa: true, reais: 0, naoClassificadas: 0 })
    expect(lerGravacao({ completa: true })).toBeNull()
    expect(lerGravacao('x')).toBeNull()
    expect(lerGravacao({ completa: 'sim', reais: 0, nao_classificadas: 0 })).toBeNull()
  })
})

describe('avaliarPortao — cada condição', () => {
  const leia = (base: BaseConferida, over: Over = {}) => lerConferir(pronta(base, over), base) as ConferirPronta

  it('fila viva = p0 + p1 − com_falha; só envenenados ⇒ verde (vira informado)', () => {
    expect(avaliarPortao(AB, leia(AB, { portao: { fila_prioridade_0: 1 } }), null).verde).toBe(false)
    expect(avaliarPortao(AB, leia(AB, { portao: { fila_prioridade_1: 2, fila_com_falha: 1 } }), null).verde).toBe(false)
    const so = avaliarPortao(AB, leia(AB, { portao: { fila_prioridade_0: 2, fila_prioridade_1: 1, fila_com_falha: 3 } }), null)
    expect(so.verde).toBe(true)
    expect(so.informados.fila_com_falha).toBe(3)
  })
  it('varredura: ausente, não concluída ou iniciada antes de T_upload ⇒ vermelho e pede varredura', () => {
    for (const v of [
      null,
      { id: 1, iniciada_em: '2026-12-03T13:00:00+00:00', concluida_em: null },
      { id: 1, iniciada_em: '2026-12-03T11:59:59+00:00', concluida_em: '2026-12-03T13:30:00+00:00' },
    ]) {
      const a = avaliarPortao(AB, leia(AB, { portao: { varredura_abertas: v } }), null)
      expect(a.verde).toBe(false)
      expect(a.precisaVarredura).toBe(true)
    }
    expect(avaliarPortao(AB, leia(AB), null)).toMatchObject({ verde: true, precisaVarredura: false })
  })
  it('contas a receber exige o histórico concluído; movimentação não exige varredura', () => {
    expect(avaliarPortao(CR, leia(CR), null).verde).toBe(false)
    expect(avaliarPortao(CR, leia(CR), '2026-12-03T10:00:00Z').verde).toBe(true)
    expect(avaliarPortao(MV, leia(MV, { portao: { varredura_abertas: null } }), null).verde).toBe(true)
  })
  it('movimentação: dias sem leitura, movimentos sem detalhe e fila de liquidadas (menos as com falha)', () => {
    expect(avaliarPortao(MV, leia(MV, { portao: portaoMov({ dias_sem_leitura: 2, dias_sem_leitura_amostra: ['2026-11-05', '2026-11-06'] }) }), null))
      .toMatchObject({ verde: false, pedidoMovimentos: { de: '2026-11-05', ate: '2026-11-06' } })
    expect(avaliarPortao(MV, leia(MV, { portao: portaoMov({ movimentos_sem_detalhe: 1 }) }), null).verde).toBe(false)
    expect(avaliarPortao(MV, leia(MV, { portao: portaoMov({ fila_contas_liquidadas_na_janela: 3, fila_contas_liquidadas_na_janela_com_falha: 2 }) }), null).verde).toBe(false)
    // só com falha ⇒ não segura
    expect(avaliarPortao(MV, leia(MV, { portao: portaoMov({ fila_contas_liquidadas_na_janela: 2, fila_contas_liquidadas_na_janela_com_falha: 2 }) }), null).verde).toBe(true)
  })
  it('movimentos_sem_conta, multi_conta e dias_lidos_antes são só informados', () => {
    const a = avaliarPortao(MV, leia(MV, { portao: portaoMov({ movimentos_sem_conta: 4, movimentos_multi_conta: 2, dias_lidos_antes_de_t_upload: 9 }) }), null)
    expect(a.verde).toBe(true)
    expect(a.informados).toMatchObject({ movimentos_sem_conta: 4, movimentos_multi_conta: 2, dias_lidos_antes_de_t_upload: 9 })
  })
})

describe('executarConferenciaContas — sem o que fazer', () => {
  it('sem_carga e ja_conferida: nada gravado, sem alarme, sem lock', async () => {
    const c = criar({ [AB]: [{ situacao: 'sem_carga' }], [MV]: [{ situacao: 'ja_conferida' }] })
    const s = await c.run()
    expect(s.map((x) => x.situacao)).toEqual(['nada', 'nada', 'nada'])
    expect(c.todas('monde_ct_conferencia_gravar')).toHaveLength(0)
    expect(c.comApi).not.toHaveBeenCalled()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(statusDaExecucao(s)).toBe('ok')
  })
})

describe('executarConferenciaContas — portão vermelho', () => {
  const casos: [string, BaseConferida, Over, Record<string, string>, RegExp][] = [
    ['fila viva', AB, { portao: { fila_prioridade_0: 2 } }, {}, /fila de contas/],
    ['sem varredura', AB, { portao: { varredura_abertas: null } }, {}, /varredura/],
    ['varredura antiga', AB, { portao: { varredura_abertas: { id: 1, iniciada_em: '2026-12-03T10:00:00+00:00', concluida_em: '2026-12-03T10:30:00+00:00' } } }, {}, /antes da exportação/],
    ['sem histórico (contas a receber)', CR, {}, {}, /histórico/],
    ['dias sem leitura', MV, { portao: portaoMov({ dias_sem_leitura: 1, dias_sem_leitura_amostra: ['2026-11-07'] }) }, {}, /sem leitura/],
    ['movimentos sem detalhe', MV, { portao: portaoMov({ movimentos_sem_detalhe: 5 }) }, {}, /sem detalhe/],
    ['fila de liquidadas na janela', MV, { portao: portaoMov({ fila_contas_liquidadas_na_janela: 3 }) }, {}, /liquidada/],
  ]
  it.each(casos)('%s ⇒ grava parcial com divergentes [] e não mexe no alarme', async (_n, base, over, controle, re) => {
    const c = criar({ [base]: [pronta(base, { ...over, divergentes: [div('A|1')] })] }, controle)
    const s = await c.run()
    expect(da(s, base).situacao).toBe('parcial')
    expect(da(s, base).motivo).toMatch(re)
    const r = resultadoGravado(c)
    expect(r).toMatchObject({ portao_verde: false, divergentes: [], t_upload: T_UP })
    expect(String(r.motivo)).toMatch(re)
    expect(c.comApi).not.toHaveBeenCalled()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(statusDaExecucao(s)).toBe('ok')
  })

  it('fila só com envenenados ⇒ verde (resolve, sem lock)', async () => {
    const c = criar({ [AB]: [pronta(AB, { portao: { fila_prioridade_0: 3, fila_com_falha: 3 } })] })
    const s = await c.run()
    expect(da(s, AB)).toMatchObject({ situacao: 'completa', informados: { fila_com_falha: 3 } })
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB)
  })

  it('pedido de abertas: grava T_upload ISO; não duplica pedido igual ou mais novo; regrava se mais antigo', async () => {
    const sem = criar({ [AB]: [pronta(AB, { portao: { varredura_abertas: null } })] })
    const s = await sem.run()
    expect(sem.ult('monde_ct_controle_gravar')?.args.p_itens).toEqual([{ chave: 'ct_pedido_abertas', valor: '2026-12-03T12:00:00.000Z' }])
    expect(da(s, AB).pedidos).toEqual(['ct_pedido_abertas'])

    for (const existente of ['2026-12-03T12:00:00.000Z', '2026-12-04T00:00:00.000Z']) {
      const c = criar({ [AB]: [pronta(AB, { portao: { varredura_abertas: null } })] }, { ct_pedido_abertas: existente })
      const r = await c.run()
      expect(c.todas('monde_ct_controle_gravar')).toHaveLength(0)
      expect(da(r, AB).pedidos).toEqual([])
    }
    const antigo = criar({ [AB]: [pronta(AB, { portao: { varredura_abertas: null } })] }, { ct_pedido_abertas: '2026-12-02T00:00:00.000Z' })
    await antigo.run()
    expect(antigo.todas('monde_ct_controle_gravar')).toHaveLength(1)
  })

  it('pedido de movimentos: {de: 1º dia da amostra, ate: ÚLTIMO dia da amostra}; idêntico não regrava', async () => {
    const over = { portao: portaoMov({ dias_sem_leitura: 2, dias_sem_leitura_amostra: ['2026-11-10', '2026-11-12'] }) }
    const c = criar({ [MV]: [pronta(MV, over)] })
    const s = await c.run()
    expect(c.ult('monde_ct_controle_gravar')?.args.p_itens).toEqual([{ chave: 'ct_pedido_movimentos', valor: '{"de":"2026-11-10","ate":"2026-11-12"}' }])
    expect(da(s, MV).pedidos).toEqual(['ct_pedido_movimentos'])
    const igual = criar({ [MV]: [pronta(MV, over)] }, { ct_pedido_movimentos: '{"ate":"2026-11-12","de":"2026-11-10"}' })
    await igual.run()
    expect(igual.todas('monde_ct_controle_gravar')).toHaveLength(0)
  })

  it('pedido de movimentos: não relê a janela inteira; amostra vazia cai na janela', async () => {
    const larga = criar({ [MV]: [pronta(MV, { portao: portaoMov({ dias_sem_leitura: 3, dias_sem_leitura_amostra: ['2026-11-05', '2026-11-09', '2026-11-07'] }) })] })
    await larga.run()
    expect(larga.ult('monde_ct_controle_gravar')?.args.p_itens).toEqual([{ chave: 'ct_pedido_movimentos', valor: '{"de":"2026-11-05","ate":"2026-11-09"}' }])
    const vazia = criar({ [MV]: [pronta(MV, { portao: portaoMov({ dias_sem_leitura: 2, dias_sem_leitura_amostra: [] }) })] })
    await vazia.run()
    expect(vazia.ult('monde_ct_controle_gravar')?.args.p_itens).toEqual([{ chave: 'ct_pedido_movimentos', valor: '{"de":"2026-11-01","ate":"2026-11-30"}' }])
  })
})

describe('executarConferenciaContas — portão verde', () => {
  it('verde sem divergentes: não pede lock, grava completa e resolve', async () => {
    const c = criar({ [AB]: [pronta(AB)] })
    const s = await c.run()
    expect(c.comApi).not.toHaveBeenCalled()
    expect(resultadoGravado(c)).toMatchObject({ portao_verde: true, divergentes: [], excedente: 0 })
    expect(da(s, AB).situacao).toBe('completa')
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB)
  })

  it('contas a receber com histórico concluído e varredura boa ⇒ verde', async () => {
    const c = criar({ [CR]: [pronta(CR)] }, HISTORICO)
    const s = await c.run()
    expect(da(s, CR).situacao).toBe('completa')
    expect(resultadoGravado(c)).toMatchObject({ portao_verde: true })
  })

  it('lock não obtido (comApi null) ⇒ pulado, nada gravado, alarme intacto', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    const s = await c.run({ comApi: async () => null })
    expect(da(s, AB).situacao).toBe('pulado')
    expect(c.todas('monde_ct_conferencia_gravar')).toHaveLength(0)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(statusDaExecucao(s)).toBe('pulado')
  })

  it('só uma chamada de comApi para várias bases verdes com divergentes', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })], [MV]: [pronta(MV, { divergentes: [div('M|1')] })] })
    await c.run()
    expect(c.comApi).toHaveBeenCalledTimes(1)
  })

  it('atrasada: a chave some na 2ª conferência ⇒ gravada como atrasada, sem alarme', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] }), pronta(AB)] })
    const s = await c.run()
    expect(c.api.relerDetalhes).toHaveBeenCalledWith(['c-A|1'])
    expect(resultadoGravado(c).divergentes).toEqual([expect.objectContaining({ chave: 'A|1', classe: 'atrasada' })])
    expect(da(s, AB)).toMatchObject({ situacao: 'completa', contagens: { atrasadas: 1, reais: 0 } })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).toHaveBeenCalled()
  })

  it('em_transito por alteração conhecida (inicio ≥ corte): não consulta /logs', async () => {
    const d = div('A|1', { alteracao: { inicio: '2026-12-03T12:30:00+00:00', fim: '2026-12-03T12:30:00+00:00', fonte: 'webhook' } })
    const c = criar({ [AB]: [pronta(AB, { divergentes: [d] })] })
    const s = await c.run()
    expect(c.api.instantesDeLogs).not.toHaveBeenCalled()
    expect(resultadoGravado(c).divergentes[0].classe).toBe('em_transito')
    expect(da(s, AB)).toMatchObject({ situacao: 'completa', contagens: { emTransito: 1 } })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('alteração ANTERIOR ao corte não é prova', async () => {
    const d = div('A|1', { alteracao: { inicio: '2026-12-03T11:00:00+00:00', fim: '2026-12-03T11:10:00+00:00', fonte: 'lista' } })
    const c = criar({ [AB]: [pronta(AB, { divergentes: [d] })] })
    await c.run()
    expect(c.api.instantesDeLogs).toHaveBeenCalledWith('c-A|1')
    expect(resultadoGravado(c).divergentes[0].classe).toBe('real')
  })

  it('em_transito por /logs: registra a alteração (fonte logs, inicio = fim = maior instante)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue(['2026-12-01T00:00:00Z', '2026-12-03T12:10:00Z'])
    await c.run()
    expect(c.ult('monde_ct_alteracoes_registrar')?.args.p_itens).toEqual([
      { conta_id: 'c-A|1', inicio: '2026-12-03T12:10:00.000Z', fim: '2026-12-03T12:10:00.000Z', fonte: 'logs' },
    ])
    expect(resultadoGravado(c).divergentes[0].classe).toBe('em_transito')
  })

  it('real: /logs sem instante ≥ corte ⇒ abre o alarme com a amostra, notifica só na 1ª abertura', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue(['2026-11-01T00:00:00Z'])
    const s = await c.run()
    expect(resultadoGravado(c).divergentes[0].classe).toBe('real')
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB, expect.objectContaining({
      tipo: TIPO_ALARME_CONTAS, base: AB, reais: 1, emTransito: 0, titulosUpload: 1000, titulosApi: 998,
      amostra: ['A · 20/11/2026 · 100,00 × 90,00'],
    }))
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(c.alarme.marcarNotificado).toHaveBeenCalledWith('inc-1')
    expect(da(s, AB)).toMatchObject({ situacao: 'completa', notificado: true, contagens: { reais: 1 } })
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
  })

  it('real sem contas: busca por número; continua sem conta ⇒ real (o título do upload não existe na API)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1', { contas: [], valor_api: null })] })] })
    await c.run()
    expect(c.api.buscarPorNumero).toHaveBeenCalledWith('A')
    expect(c.api.relerDetalhes).not.toHaveBeenCalled()
    expect(resultadoGravado(c).divergentes[0]).toMatchObject({ classe: 'real', valor_api: null })
  })

  it('amostra ≤ 5 linhas, sem nenhum campo além de número · data · valores', async () => {
    const lista = Array.from({ length: 8 }, (_, i) => div(`T${i}|1`, { descricao: 'NOME QUE NAO PODE SAIR', valor_upload: 100 + i }))
    const c = criar({ [AB]: [pronta(AB, { divergentes: lista })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    await c.run()
    const alarme = (c.alarme.abrirIncidente.mock.calls[0] as unknown as [string, string, AlarmeContasApiDivergencia])[2]
    expect(alarme.amostra).toHaveLength(5)
    expect(alarme.reais).toBe(8)
    expect(JSON.stringify(alarme)).not.toMatch(/NOME/)
  })

  it('já aberto (novo:false): não reenvia; envio falho: não marca notificado e não lança', async () => {
    const a = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    a.alarme.abrirIncidente.mockResolvedValueOnce({ novo: false, id: 'inc-1' })
    expect(da(await a.run(), AB).notificado).toBe(false)
    expect(a.alarme.enviarAlarmeIngestao).not.toHaveBeenCalled()

    const b = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    b.alarme.enviarAlarmeIngestao.mockResolvedValueOnce({ ok: false, erro: 'SMTP' } as never)
    const s = await b.run()
    expect(b.alarme.marcarNotificado).not.toHaveBeenCalled()
    expect(da(s, AB).notificado).toBe(false)
  })

  describe('tetos ⇒ nao_classificada', () => {
    it('logs: a conta que não coube no teto', async () => {
      const lista = [div('A|1', { valor_upload: 500 }), div('B|1')]
      const c = criar({ [AB]: [pronta(AB, { divergentes: lista })] })
      const s = await c.run({ tetos: { logs: 1 } })
      expect(c.api.instantesDeLogs).toHaveBeenCalledTimes(1)
      const cl = Object.fromEntries(resultadoGravado(c).divergentes.map((d) => [d.chave, d.classe]))
      expect(cl).toEqual({ 'A|1': 'real', 'B|1': 'nao_classificada' })
      expect(da(s, AB)).toMatchObject({ situacao: 'parcial', contagens: { reais: 1, naoClassificadas: 1 } })
    })
    it('só não classificadas: não abre e não resolve', async () => {
      const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
      await c.run({ tetos: { logs: 0 } })
      expect(resultadoGravado(c).divergentes[0].classe).toBe('nao_classificada')
      expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
      expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    })
    it('busca por número: teto esgotado', async () => {
      const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1', { contas: [] })] })] })
      await c.run({ tetos: { numero: 0 } })
      expect(c.api.buscarPorNumero).not.toHaveBeenCalled()
      expect(resultadoGravado(c).divergentes[0].classe).toBe('nao_classificada')
    })
    it('releitura: respeita o teto, prioriza a maior diferença; o não relido (detalhe antigo) sem prova fica nao_classificada', async () => {
      const lista = [div('A|1', { valor_upload: 900 }), div('B|1', { detalhe_lido_em: ANTIGO })]
      const c = criar({ [AB]: [pronta(AB, { divergentes: lista })] })
      await c.run({ tetos: { releitura: 1 } })
      expect(c.api.relerDetalhes).toHaveBeenCalledWith(['c-A|1'])
      const cl = Object.fromEntries(resultadoGravado(c).divergentes.map((d) => [d.chave, d.classe]))
      expect(cl).toEqual({ 'A|1': 'real', 'B|1': 'nao_classificada' })
    })
    it('/logs sem acesso (null) ou que lança ⇒ nao_classificada, nunca real', async () => {
      const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1'), div('B|1')] })] })
      c.api.instantesDeLogs.mockResolvedValueOnce(null).mockRejectedValueOnce(new Error('rede'))
      await c.run()
      expect(resultadoGravado(c).divergentes.map((d) => d.classe)).toEqual(['nao_classificada', 'nao_classificada'])
    })
    it('busca por número que falha ⇒ nao_classificada, não real', async () => {
      const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1', { contas: [] })] })] })
      c.api.buscarPorNumero.mockRejectedValueOnce(new Error('rede'))
      await c.run()
      expect(resultadoGravado(c).divergentes[0].classe).toBe('nao_classificada')
    })
  })

  it('Movimentação: mesmo número/conta em várias chaves ⇒ uma busca e um /logs por execução (teto não estoura)', async () => {
    const lista = [
      div('N1|2026-11-01', { contas: [], numero: 'N1' }), div('N1|2026-11-02', { contas: [], numero: 'N1' }),
      div('N2|2026-11-01', { contas: ['cx'], numero: 'N2' }), div('N2|2026-11-02', { contas: ['cx'], numero: 'N2' }),
    ]
    const c = criar({ [MV]: [pronta(MV, { divergentes: lista })] })
    await c.run({ tetos: { numero: 1, logs: 1 } })
    expect(c.api.buscarPorNumero).toHaveBeenCalledTimes(1)
    expect(c.api.instantesDeLogs).toHaveBeenCalledTimes(1)
    expect(resultadoGravado(c).divergentes.map((d) => d.classe)).toEqual(['real', 'real', 'real', 'real'])
  })

  it('truncado: excedente = contagens.divergentes − lista (a RPC não conclui), sem "atrasada" por ausência', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')], total: 2005, truncado: true })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    const s = await c.run()
    expect(resultadoGravado(c).excedente).toBe(2004)
    expect(da(s, AB).situacao).toBe('parcial')
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(c.alarme.abrirIncidente).toHaveBeenCalled() // o real que já se conhece alarma mesmo assim
  })

  it('a carga muda durante a execução ⇒ nada gravado', async () => {
    const outra = { ...pronta(AB), carga: { carga_id: 'outra', t_upload: T_UP } }
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] }), outra] })
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('nada')
    expect(c.todas('monde_ct_conferencia_gravar')).toHaveLength(0)
  })

  it('reais vem da RPC (promoção na 3ª execução) e completa vem da RPC', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] }, {}, () => ({ id: 1, completa: false, reais: 2, nao_classificadas: 1 }))
    c.api.instantesDeLogs.mockResolvedValue(null)
    const s = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB, expect.objectContaining({ reais: 2, amostra: ['A · 20/11/2026 · 100,00 × 90,00'] }))
    expect(da(s, AB).situacao).toBe('parcial')
  })
})

describe('executarConferenciaContas — erros e ilegível', () => {
  it('retorno ilegível de conferir ⇒ erro, nada gravado, alarme intacto', async () => {
    const c = criar({ [AB]: [{ lixo: true }] })
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(c.todas('monde_ct_conferencia_gravar')).toHaveLength(0)
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(statusDaExecucao(s)).toBe('erro')
  })
  it('retorno ilegível da gravação ⇒ erro; NUNCA resolve', async () => {
    const c = criar({ [AB]: [pronta(AB)] }, {}, () => ({ lixo: 1 }))
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })
  it('erro de uma base não derruba as outras', async () => {
    const c = criar({ [AB]: ['ERRO'], [MV]: [pronta(MV)] })
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, MV).situacao).toBe('completa')
    expect(statusDaExecucao(s)).toBe('erro')
  })
  it('erro de API numa base não derruba a seguinte', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })], [MV]: [pronta(MV, { divergentes: [div('M|1')] })] })
    c.api.relerDetalhes.mockRejectedValueOnce(new Error('503'))
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, MV).situacao).not.toBe('erro')
  })
})

describe('executarConferenciaContas — alarme que falha não se perde (pendente)', () => {
  const PEND = `ct_alarme_pendente:${AB}`
  const ALARME_PEND: AlarmeContasApiDivergencia = {
    tipo: 'contas_api_divergencia', base: AB, reais: 2, emTransito: 0, semProva: 0, titulosUpload: 1000, titulosApi: 998, amostra: ['9 · 20/11/2026 · 100,00 × 90,00'],
  }
  const JA = [{ situacao: 'ja_conferida' }]

  it('abrir devolve null ⇒ decisão gravada como pendente, base erro, sem e-mail', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1', { descricao: 'NOME QUE NAO PODE SAIR' })] })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    const s = await c.run()
    expect(da(s, AB)).toMatchObject({ situacao: 'erro', notificado: false })
    expect(da(s, AB).motivo).toMatch(/conferência gravada, mas o alarme não foi aplicado — pendente para a próxima execução/)
    const pend = JSON.parse(c.ctl.get(PEND) as string)
    expect(pend).toMatchObject({ acao: 'abrir', alarme: { tipo: TIPO_ALARME_CONTAS, base: AB, reais: 1, semProva: 0 } })
    expect(JSON.stringify(pend)).not.toMatch(/NOME/)
    expect(c.alarme.enviarAlarmeIngestao).not.toHaveBeenCalled()
    expect(c.onLog).toHaveBeenCalledWith(expect.stringMatching(/alarme não aplicado/))
    expect(statusDaExecucao(s)).toBe('erro')
  })

  it('1ª gravação do pendente falha e a 2ª passa ⇒ pendente gravado (2 tentativas)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    c.falhar.pendente = 1
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, AB).motivo).toMatch(/pendente para a próxima execução/)
    expect(JSON.parse(c.ctl.get(PEND) as string)).toMatchObject({ acao: 'abrir' })
    // só a gravação é repetida: a ação de alarme foi tentada uma vez
    expect(c.alarme.abrirIncidente).toHaveBeenCalledTimes(1)
    expect(c.todas('monde_ct_controle_gravar').filter((x) => (x.args.p_itens as { chave: string }[])[0].chave === PEND)).toHaveLength(2)
  })

  it('as 3 gravações do pendente falham ⇒ "NÃO pôde ser gravada", exatamente 3 tentativas', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    c.falhar.pendente = 99
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, AB).motivo).toMatch(/NÃO pôde ser gravada/)
    expect(c.ctl.has(PEND)).toBe(false)
    expect(c.todas('monde_ct_controle_gravar').filter((x) => (x.args.p_itens as { chave: string }[])[0].chave === PEND)).toHaveLength(3)
  })

  it('resolver falha ⇒ pendente {acao: resolver}, base erro', async () => {
    const c = criar({ [AB]: [pronta(AB)] })
    c.alarme.resolverIncidente.mockResolvedValueOnce(false)
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(JSON.parse(c.ctl.get(PEND) as string)).toEqual({ acao: 'resolver' })
  })

  it('envio de e-mail que falha NÃO é pendência', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    c.alarme.enviarAlarmeIngestao.mockResolvedValueOnce({ ok: false, erro: 'SMTP' } as never)
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('completa')
    expect(c.ctl.has(PEND)).toBe(false)
  })

  it('pendente + sucesso na reaplicação ⇒ reaplica antes do conferir, limpa a chave e notifica', async () => {
    const c = criar({ [AB]: JA }, { [PEND]: JSON.stringify({ acao: 'abrir', alarme: ALARME_PEND }) })
    const s = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB, ALARME_PEND)
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(c.ctl.get(PEND)).toBe('')
    expect(da(s, AB)).toMatchObject({ situacao: 'nada', notificado: true })
    // a reaplicação vem antes do conferir
    const i = c.chamadas.findIndex((x) => x.fn === 'monde_ct_conferir')
    const j = c.chamadas.findIndex((x) => x.fn === 'monde_ingest_control_get' && x.args.p_chave === PEND)
    expect(j).toBeGreaterThanOrEqual(0)
    expect(j).toBeLessThan(i)
  })

  it('pendente de resolver ⇒ resolve e limpa', async () => {
    const c = criar({ [AB]: JA }, { [PEND]: JSON.stringify({ acao: 'resolver' }) })
    const s = await c.run()
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_CONTAS, AB)
    expect(c.ctl.get(PEND)).toBe('')
    expect(da(s, AB).situacao).toBe('nada')
  })

  it('pendente + falha na reaplicação ⇒ chave mantida, base erro', async () => {
    const valor = JSON.stringify({ acao: 'abrir', alarme: ALARME_PEND })
    const c = criar({ [AB]: JA }, { [PEND]: valor })
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    const s = await c.run()
    expect(c.ctl.get(PEND)).toBe(valor)
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, AB).motivo).toMatch(/não reaplicado/)
    expect(statusDaExecucao(s)).toBe('erro')
  })

  it('pendente ilegível ⇒ base erro, chave mantida, nada aplicado', async () => {
    for (const lixo of ['isto nao e json', '{"acao":"abrir"}', '{"acao":"abrir","alarme":{"tipo":"contas_api_divergencia"}}', '{"acao":"outra"}']) {
      const c = criar({ [AB]: JA }, { [PEND]: lixo })
      const s = await c.run()
      expect(c.ctl.get(PEND)).toBe(lixo)
      expect(da(s, AB).situacao).toBe('erro')
      expect(da(s, AB).motivo).toMatch(/ilegível/)
      expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
      expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    }
  })

  it('pendente de OUTRA base não é aplicado à base errada', async () => {
    const c = criar({ [AB]: JA }, { [PEND]: JSON.stringify({ acao: 'abrir', alarme: { ...ALARME_PEND, base: MV } }) })
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('reaplica com sucesso e segue o fluxo normal da base na mesma execução', async () => {
    const c = criar({ [AB]: [pronta(AB)] }, { [PEND]: JSON.stringify({ acao: 'resolver' }) })
    const s = await c.run()
    expect(c.ctl.get(PEND)).toBe('')
    expect(da(s, AB).situacao).toBe('completa')
  })
})

describe('executarConferenciaContas — semProva, número ausente e erro do banco', () => {
  it('semProva = reais da RPC − reais classificados localmente (no alarme)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] }, {}, () => ({ id: 1, completa: false, reais: 3, nao_classificadas: 0 }))
    c.api.instantesDeLogs.mockResolvedValue([])
    await c.run()
    const alarme = (c.alarme.abrirIncidente.mock.calls[0] as unknown as [string, string, AlarmeContasApiDivergencia])[2]
    expect(alarme).toMatchObject({ reais: 3, semProva: 2 })
  })
  it('semProva = 0 quando todos os reais têm prova local', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1'), div('B|1')] })] })
    c.api.instantesDeLogs.mockResolvedValue([])
    await c.run()
    const alarme = (c.alarme.abrirIncidente.mock.calls[0] as unknown as [string, string, AlarmeContasApiDivergencia])[2]
    expect(alarme).toMatchObject({ reais: 2, semProva: 0 })
  })
  it('semProva nunca fica negativo (RPC com menos reais que os locais)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1')] })] }, {}, () => ({ id: 1, completa: false, reais: 0, nao_classificadas: 1 }))
    c.api.instantesDeLogs.mockResolvedValue([])
    await c.run()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('divergente sem conta e sem número ⇒ nao_classificada (sem busca)', async () => {
    const c = criar({ [AB]: [pronta(AB, { divergentes: [div('A|1', { contas: [], numero: null })] })] })
    const s = await c.run()
    expect(c.api.buscarPorNumero).not.toHaveBeenCalled()
    expect(resultadoGravado(c).divergentes[0].classe).toBe('nao_classificada')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(da(s, AB).situacao).toBe('parcial')
  })

  it('erro do banco: só RPC + SQLSTATE + identificador; o texto do banco, details e hint não vão a log, motivo nem resultado', async () => {
    const c = criar({ [AB]: ['ERRO_DETALHE'] })
    const s = await c.run()
    expect(da(s, AB).situacao).toBe('erro')
    expect(da(s, AB).motivo).toContain('23505')
    expect(da(s, AB).motivo).toContain('monde_ct_conferir')
    expect(da(s, AB).motivo).toContain('NUMERO_DUPLICADO')
    expect(da(s, AB).motivo).not.toContain('duplicado')
    expect(JSON.stringify(s)).not.toContain('SEGREDO')
    expect(JSON.stringify(c.onLog.mock.calls)).not.toContain('SEGREDO')
  })
})

describe('statusDaExecucao — para o vigia', () => {
  const s = (situacao: SaidaBase['situacao']): SaidaBase => ({ base: AB, situacao, motivo: null, contagens: null, pedidos: [], informados: {}, notificado: false })
  it('nada, parcial e completa ⇒ ok; pulado só quando o lock não veio; erro vence', () => {
    expect(statusDaExecucao([s('nada'), s('parcial'), s('completa')])).toBe('ok')
    expect(statusDaExecucao([s('nada'), s('pulado')])).toBe('pulado')
    expect(statusDaExecucao([s('pulado'), s('erro')])).toBe('erro')
    expect(statusDaExecucao([])).toBe('ok')
  })
})

describe('decidirAlarmeContas — decisão pura', () => {
  const info = { emTransito: 2, titulosUpload: 10, titulosApi: 9, amostra: ['a', 'b', 'c', 'd', 'e', 'f', 'g'], semProva: 1 }
  it('reais > 0 ⇒ abre (amostra aparada em 5)', () => {
    const d = decidirAlarmeContas(CR, { completa: true, reais: 3, naoClassificadas: 0 }, info)
    expect(d).toMatchObject({ acao: 'abrir', alarme: { base: CR, reais: 3, emTransito: 2, semProva: 1, amostra: ['a', 'b', 'c', 'd', 'e'] } })
  })
  it('completa com 0 reais ⇒ resolve; parcial/não classificadas ⇒ nada; ilegível ⇒ nada', () => {
    expect(decidirAlarmeContas(AB, { completa: true, reais: 0, naoClassificadas: 0 }, info)).toEqual({ acao: 'resolver' })
    expect(decidirAlarmeContas(AB, { completa: false, reais: 0, naoClassificadas: 0 }, info)).toEqual({ acao: 'nada', motivo: 'parcial' })
    expect(decidirAlarmeContas(AB, { completa: false, reais: 0, naoClassificadas: 2 }, info)).toEqual({ acao: 'nada', motivo: 'nao_classificadas' })
    expect(decidirAlarmeContas(AB, null, info)).toEqual({ acao: 'nada', motivo: 'resultado_ilegivel' })
  })
  it('linhaAmostra: número · data · upload × API; ausente = —', () => {
    expect(linhaAmostra({ chave: 'X|d', numero: '123', data: '2026-11-05', valor_upload: 1234.5, valor_api: null })).toBe('123 · 05/11/2026 · 1.234,50 × —')
  })
})

describe('alarme contas_api_divergencia — e-mail, reenvio e rótulo', () => {
  const alarme: AlarmeContasApiDivergencia = {
    tipo: 'contas_api_divergencia', base: 'lancamentos-aberto', reais: 3, emTransito: 4, semProva: 0, titulosUpload: 12_000, titulosApi: 11_990,
    amostra: ['123 · 05/11/2026 · 100,00 × 90,00'],
  }
  it('semProva > 0 aparece no corpo (linha própria e 1ª linha); 0 não aparece', () => {
    const com = templateAlarmeIngestao({ ...alarme, semProva: 2 }, { teste: false, link: null })
    for (const trecho of ['Sem prova de alteração após 3 conferências seguidas', 'sendo 2 sem prova']) {
      expect(com.text).toContain(trecho)
      expect(com.html).toContain(trecho)
    }
    const sem = templateAlarmeIngestao(alarme, { teste: false, link: null })
    expect(sem.text).not.toContain('sem prova')
    expect(sem.text).not.toContain('Sem prova')
  })
  it('o e-mail EXIGE os dados no corpo (assunto, base, contagens e amostra)', () => {
    const t = templateAlarmeIngestao(alarme, { teste: false, link: null })
    expect(t.assunto).toContain('3 título(s) da API divergem do upload')
    expect(t.assunto).toContain('Lançamentos por Vencimento')
    for (const trecho of ['12.000', '11.990', 'Em trânsito', '123 · 05/11/2026 · 100,00 × 90,00']) {
      expect(t.text).toContain(trecho)
      expect(t.html).toContain(trecho)
    }
  })
  it('o detalhe gravado é reidratado pelo vigia (sem o ramo o reenvio sumiria em silêncio)', () => {
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, alarme)).toEqual(alarme)
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, { ...alarme, reais: 'três' })).toBeNull()
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, { ...alarme, base: undefined })).toBeNull()
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, { ...alarme, base: 'base-que-nao-existe' })).toBeNull()
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, { ...alarme, semProva: undefined })).toBeNull()
    expect(comoAlarmeIngestao(TIPO_ALARME_CONTAS, { ...alarme, amostra: [1] })).toBeNull()
  })
  it('tem rótulo na tela de ingestão (não cai no tipo cru)', () => {
    expect(rotuloAlarme(TIPO_ALARME_CONTAS)).not.toBe(TIPO_ALARME_CONTAS)
  })
})
