import { describe, it, expect, vi, beforeEach } from 'vitest'

// Como conferencia.test.ts: as camadas de alarme/e-mail (server-only, admin client) são neutralizadas; os alarmes
// reais são INJETADOS nos testes de I/O. RPCs e API mockadas.
vi.mock('server-only', () => ({}))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => { throw new Error('admin real não deve ser chamado') } }))
vi.mock('@/lib/email/alarme-ingestao', () => ({ enviarAlarmeIngestao: vi.fn() }))

import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { templateAlarmeIngestao, type AlarmeSombraApi, type BaseSombra } from '@/lib/email/template'
import { rotuloAlarme } from '@/components/admin/ingestao/tipos'
import type { ApiConferencia } from './conferencia'
import {
  avaliarSaude, BASES_FONTE, classificarEstatico, decidirAlarmeSombra, executarConferenciaSombra, lerConferirSombra,
  lerGravacaoSombra, lerProvas, lerSaude, linhaAmostraSombra, statusDaSombra, tabelasQueEncolheram,
  TIPO_ALARME_SOMBRA, type ItemSombra, type ResumoSombra, type SaidaBaseSombra,
} from './conferencia-sombra'

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}) })

const AGORA = '2026-12-11T04:05:00+00:00'
const REG_NOVA = '2026-12-11T03:20:00+00:00'
const REG_ANT = '2026-12-10T03:20:00+00:00'
const CONF_ANT = '2026-12-10T04:05:00+00:00'   // antes da regeneração nova ⇒ devida
const CONF_NOVA = '2026-12-11T03:59:00+00:00'  // depois da regeneração nova ⇒ não devida
const T_UP = '2026-12-03T12:00:00+00:00'
const LIDO = '2026-12-04T10:00:00+00:00'
const ANTIGO = '2026-12-01T10:00:00+00:00'
const SEGREDO = 'NOME-SECRETO'

const CONT_P = { movimentacao: 100000, aberto: 5000, contas_receber: 20000, rateio: 8000, fato_realizado: 90000, fato_previsto: 7000, fato_sem_categoria_id: 3 }
const CONT_O = { linhas: 1000, sem_operacao_linhas: 50 }
const reg = (concluida: string, contagens: Record<string, unknown>, avisos: Record<string, unknown> = {}) =>
  ({ concluida_em: concluida, ms: 1000, contagens, avisos })

interface SaudeOver {
  principal?: unknown[]; operacao?: unknown[]; conf?: Partial<Record<BaseSombra, string | null>>; agora?: string
  /** 0325: o padrão é `[]` (nenhuma base em `api`). */
  promocao?: unknown
  /** A chave `promocao` NÃO vem (RPC antes da migration, ou payload quebrado) ⇒ ilegível. */
  semPromocao?: boolean
}
function saude(o: SaudeOver = {}) {
  return {
    ...(o.semPromocao ? {} : { promocao: o.promocao === undefined ? [] : o.promocao }),
    agora: o.agora ?? AGORA,
    regeneracao: { ultimas: o.principal ?? [reg(REG_NOVA, CONT_P), reg(REG_ANT, CONT_P)] },
    operacao: { ultimas: o.operacao ?? [reg(REG_NOVA, CONT_O, { linhas_venda_sem_operacao: 100 }), reg(REG_ANT, CONT_O, { linhas_venda_sem_operacao: 100 })] },
    conferencias: { fluxo: CONF_ANT, centro: CONF_ANT, 'contas-receber': CONF_ANT, operacao: CONF_ANT, ...o.conf },
  }
}
/** Só `base` está devida; as outras já foram conferidas depois da regeneração. */
function soDevida(base: BaseSombra, o: SaudeOver = {}): SaudeOver {
  const conf: Partial<Record<BaseSombra, string | null>> = { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA }
  conf[base] = CONF_ANT
  return { ...o, conf: { ...conf, ...o.conf } }
}

function item(numero: string | null, over: Record<string, unknown> = {}) {
  return {
    chave: numero === null ? '|2026-11' : `${numero}|2026-11`, grao: 'numero_mes', numero, mes: '2026-11',
    valor_upload: 100, valor_sombra: 90, diferenca: -10, lista_nominal: false, provisoria: false, ...over,
  }
}
function envelope(base: BaseSombra, divergentes: unknown[] = [], over: Record<string, unknown> = {}) {
  return {
    situacao: 'ok', base, sombra_em: REG_NOVA, janela: { inicio: '2026-01-01', fim: '2026-11-30' },
    contagens: { divergentes: divergentes.length }, divergentes, truncado: false, ...over,
  }
}
function prova(numero: string, over: Record<string, unknown> = {}) {
  return {
    numero, conta_ids: [`c-${numero}`], alt_inicio: null, alt_fim: null, alt_fonte: null, det_lido_em: LIDO, comissao: false, ...over,
  }
}

interface Cfg {
  saude?: unknown
  conferir?: Partial<Record<BaseSombra, unknown[]>>
  /** Por base: fila de mapas número → campos da prova (1ª chamada = Fase A; 2ª = reprova); a última se repete. */
  provas?: Partial<Record<BaseSombra, Record<string, Record<string, unknown>>[]>>
  controle?: Record<string, string>
  gravarRet?: (args: Record<string, unknown>) => unknown
}
type Chamada = { fn: string; args: Record<string, unknown> }
function criar(cfg: Cfg = {}) {
  const chamadas: Chamada[] = []
  const ctl = new Map(Object.entries(cfg.controle ?? {}))
  const falhar = { pendente: 0 }
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      switch (fn) {
        case 'monde_sb_saude': return { data: cfg.saude === undefined ? saude() : cfg.saude, error: null }
        case 'monde_sb_conferir':
        case 'monde_sb_conferir_operacao': {
          const base = (fn === 'monde_sb_conferir_operacao' ? 'operacao' : args.p_base) as BaseSombra
          const fila = cfg.conferir?.[base] ?? [envelope(base)]
          const v = fila.length > 1 ? fila.shift() : fila[0]
          return v === 'ERRO' ? { data: null, error: { message: 'timeout' } } : { data: v, error: null }
        }
        case 'monde_sb_prova': {
          const base = args.p_base as BaseSombra
          const fila = cfg.provas?.[base] ?? [{}]
          const mapa = (fila.length > 1 ? fila.shift() : fila[0]) as Record<string, Record<string, unknown>>
          return { data: { base, t_upload: T_UP, provas: (args.p_numeros as string[]).map((n) => prova(n, mapa[n] ?? {})) }, error: null }
        }
        case 'monde_sb_conferencia_gravar': {
          if (cfg.gravarRet) return { data: cfg.gravarRet(args), error: null }
          const r = args.p_resultado as { divergentes: { classe: string }[] }
          const reais = r.divergentes.filter((d) => d.classe === 'real').length
          return { data: { conferencia_id: 1, base: args.p_base, divergentes_na_execucao: r.divergentes.length, novas: reais, resolvidas: 0, abertas: reais, resolucao_aplicada: true, por_classe: {}, reais, reais_novos: reais }, error: null }
        }
        case 'monde_ingest_control_get': return { data: ctl.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ingest_control_set':
          if (falhar.pendente > 0 && args.p_valor !== '') {
            falhar.pendente--
            return { data: null, error: { code: '57014', message: 'canceling statement due to statement timeout' } }
          }
          ctl.set(String(args.p_chave), String(args.p_valor))
          return { data: null, error: null }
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
    executarConferenciaSombra({ db, comApi: (extra.comApi ?? comApi) as never, onLog, alarme: alarme as unknown as DependenciasAlarme, tetos: extra.tetos, recuoPendenteMs: 0 })
  const todas = (fn: string) => chamadas.filter((c) => c.fn === fn)
  /** Itens gravados da base (último `gravar` dela), por número ou chave. */
  const gravado = (base: BaseSombra) => {
    const g = todas('monde_sb_conferencia_gravar').filter((c) => c.args.p_base === base).slice(-1)[0]
    return g?.args.p_resultado as { situacao: string; truncado?: boolean; divergentes: { chave: string; numero: string | null; classe: string; prova_tentada?: boolean }[] }
  }
  const classeDe = (base: BaseSombra, chave: string) => gravado(base).divergentes.find((d) => d.chave === chave)?.classe
  return { db, chamadas, ctl, alarme, api, comApi, onLog, run, todas, falhar, gravado, classeDe }
}
const da = (r: ResumoSombra, b: BaseSombra) => r.bases.find((x) => x.base === b) as SaidaBaseSombra
const CHAVE = (numero: string) => `${numero}|2026-11`

describe('leitura dos retornos — ilegível nunca vira zero', () => {
  it('lerConferirSombra tolera mes ausente, numero nulo e valores nulos (título, dre, contas a receber)', () => {
    const r = lerConferirSombra(envelope('contas-receber', [
      { chave: 'T1', grao: 'titulo', numero: 'T1', valor_upload: null, valor_sombra: 50, diferenca: 50, lista_nominal: false, provisoria: false },
      { chave: 'dre|c|1|2026-11', grao: 'dre', numero: null, mes: '2026-11', valor_upload: 1, valor_sombra: 2 },
    ]))
    expect(r).toMatchObject({ situacao: 'ok', truncado: false })
    const itens = (r as { divergentes: ItemSombra[] }).divergentes
    expect(itens[0]).toMatchObject({ numero: 'T1', mes: null, valorUpload: null, valorSombra: 50, diferenca: 50 })
    expect(itens[1]).toMatchObject({ numero: null, diferenca: 1, listaNominal: false, provisoria: false })
  })
  it('situações sem conferência', () => {
    for (const s of ['sem_sombra', 'sem_upload', 'sem_janela']) expect(lerConferirSombra({ situacao: s })).toMatchObject({ situacao: s })
  })
  it('malformado ⇒ null', () => {
    expect(lerConferirSombra(null)).toBeNull()
    expect(lerConferirSombra({ situacao: 'outra' })).toBeNull()
    expect(lerConferirSombra({ situacao: 'ok' })).toBeNull()
    expect(lerConferirSombra({ ...envelope('fluxo'), truncado: 'nao' })).toBeNull()
    expect(lerConferirSombra(envelope('fluxo', [{ grao: 'numero_mes' }]))).toBeNull()
    expect(lerConferirSombra(envelope('fluxo', [item('A', { valor_upload: 'abc' })]))).toBeNull()
    expect(lerConferirSombra(envelope('fluxo', [item('A', { lista_nominal: 'sim' })]))).toBeNull()
  })
  it('lerProvas / lerGravacaoSombra / lerSaude ilegíveis ⇒ null', () => {
    expect(lerProvas({ t_upload: T_UP, provas: [prova('A')] })).toMatchObject({ porNumero: expect.any(Map) })
    expect(lerProvas({ provas: [] })).toBeNull()
    expect(lerProvas({ t_upload: T_UP, provas: [{ numero: 'A', conta_ids: [1] }] })).toBeNull()
    expect(lerProvas({ t_upload: T_UP, provas: [prova('A', { alt_inicio: 'lixo' })] })).toBeNull()
    expect(lerGravacaoSombra({ reais: 2, reais_novos: 1 })).toEqual({ reais: 2, reaisNovos: 1, promovidas: null, reaisSemProva: null })
    expect(lerGravacaoSombra({ reais: 2, reais_sem_prova: 1 })).toMatchObject({ reaisSemProva: 1 })
    expect(lerGravacaoSombra({ reais: 2, reais_novos: 1, promovidas: 1 })).toMatchObject({ promovidas: 1 })
    expect(lerGravacaoSombra({ reais_novos: 1 })).toBeNull()
    expect(lerGravacaoSombra('x')).toBeNull()
    expect(lerSaude(saude())).not.toBeNull()
    expect(lerSaude({ ...saude(), agora: 'lixo' })).toBeNull()
    expect(lerSaude({ ...saude(), conferencias: { fluxo: 'lixo' } })).toBeNull()
    expect(lerSaude({ ...saude(), operacao: {} })).toBeNull()
  })
})

describe('classificarEstatico — a ordem da classificação', () => {
  const it0 = (over: Partial<ItemSombra>): ItemSombra => ({
    chave: 'k', grao: 'numero_mes', numero: 'A', mes: '2026-11', valorUpload: 1, valorSombra: 2, diferenca: 1, listaNominal: false, provisoria: false, ...over,
  })
  it('lista nominal vence tudo; depois provisória; depois agregado; depois sem número; senão prova', () => {
    expect(classificarEstatico(it0({ listaNominal: true, provisoria: true, grao: 'dre', numero: null }))).toBe('lista_nominal')
    expect(classificarEstatico(it0({ provisoria: true, grao: 'dre' }))).toBe('provisoria')
    expect(classificarEstatico(it0({ grao: 'dre', numero: null }))).toBe('agregado')
    expect(classificarEstatico(it0({ grao: 'operacao_tipo_mes', numero: null }))).toBe('agregado')
    expect(classificarEstatico(it0({ grao: 'sem_numero_venda_mes', numero: null }))).toBe('nao_classificada')
    // o critério é o NÚMERO nulo, não o grão: o fluxo também emite numero_mes sem número
    expect(classificarEstatico(it0({ grao: 'numero_mes', numero: null }))).toBe('nao_classificada')
    expect(classificarEstatico(it0({}))).toBe('prova')
    expect(classificarEstatico(it0({ grao: 'rateio' }))).toBe('prova')
    expect(classificarEstatico(it0({ grao: 'titulo' }))).toBe('prova')
  })
})

describe('saúde — parada e encolheu (puro)', () => {
  const av = (o: SaudeOver = {}) => avaliarSaude(lerSaude(saude(o)) as NonNullable<ReturnType<typeof lerSaude>>)
  it('regeneração com mais de 28 h ou inexistente = parada; 28 h exatas não (retentativa às 05:13 não alarma)', () => {
    expect(av().parada).toEqual({})
    expect(av({ principal: [reg('2026-12-09T23:55:00+00:00', CONT_P)] }).parada.principal).toMatchObject({ motivo: 'parada', alvo: 'principal', horasSemRegenerar: 28 })
    expect(av({ principal: [reg('2026-12-10T00:05:00+00:00', CONT_P)] }).parada.principal).toBeUndefined()
    expect(av({ principal: [reg('2026-12-10T02:00:00+00:00', CONT_P)] }).parada.principal).toBeUndefined()   // 26 h: já não alarma
    const nunca = av({ operacao: [] })
    expect(nunca.parada.operacao).toMatchObject({ horasSemRegenerar: null, ultimaRegeneracaoEm: null })
    expect(nunca.devidas).not.toContain('operacao')
  })
  it('a hora da última regeneração sai em fuso de São Paulo', () => {
    const p = av({ principal: [reg('2026-12-09T15:30:00+00:00', CONT_P)] }).parada.principal
    expect(p?.ultimaRegeneracaoEm).toBe('09/12/2026 às 12:30')
  })
  it('encolheu: < 90% da anterior, ou zero; 90% exatos não; lista fechada de chaves', () => {
    const base = reg(REG_ANT, CONT_P)
    const nova = (c: Record<string, unknown>) => reg(REG_NOVA, { ...CONT_P, ...c })
    expect(tabelasQueEncolheram('principal', nova({}) as never, null as never)).toEqual([])
    expect(tabelasQueEncolheram('principal', lerSaude(saude({ principal: [nova({ movimentacao: 90000 }), base] }))!.regeneracao.principal[0], lerSaude(saude())!.regeneracao.principal[1])).toEqual([])
    const s = lerSaude(saude({ principal: [nova({ movimentacao: 89999, aberto: 0 }), base] }))!
    expect(tabelasQueEncolheram('principal', s.regeneracao.principal[0], s.regeneracao.principal[1])).toEqual([
      'Movimentação: 100.000 → 89.999', 'Em aberto: 5.000 → 0',
    ])
    // fato_sem_* caindo a zero é boa notícia; fato = realizado + previsto
    const s2 = lerSaude(saude({ principal: [nova({ fato_sem_categoria_id: 0, fato_realizado: 40000, fato_previsto: 40000 }), base] }))!
    expect(tabelasQueEncolheram('principal', s2.regeneracao.principal[0], s2.regeneracao.principal[1])).toEqual(['Fato de fluxo (realizado + previsto): 97.000 → 80.000'])
  })
  it('Operação: só `linhas` encolhe; linhas_venda_sem_operacao crescendo NÃO é encolhimento (vai ao resumo)', () => {
    const o = (linhas: number, sem: number) => reg(REG_NOVA, { linhas }, { linhas_venda_sem_operacao: sem })
    const ant = reg(REG_ANT, { linhas: 1000 }, { linhas_venda_sem_operacao: 100 })
    const t = (atual: ReturnType<typeof reg>) => {
      const s = lerSaude(saude({ operacao: [atual, ant] }))!
      return tabelasQueEncolheram('operacao', s.regeneracao.operacao[0], s.regeneracao.operacao[1])
    }
    expect(t(o(1000, 120))).toEqual([])
    expect(t(o(1000, 5000))).toEqual([])
    expect(avaliarSaude(lerSaude(saude({ operacao: [o(1000, 5000), ant] }))!).linhasVendaSemOperacao).toBe(5000)
    expect(t(o(899, 100))).toEqual(['Linhas da Operação: 1.000 → 899'])
    expect(t(o(0, 100))).toEqual(['Linhas da Operação: 1.000 → 0'])
  })
  it('M6a — conferência DIÁRIA: devida = sem conferência hoje (SP) E regeneração do tipo concluída hoje (SP)', () => {
    const TODAS = ['fluxo', 'centro', 'contas-receber', 'operacao']
    const todas = (t: string | null) => ({ fluxo: t, centro: t, 'contas-receber': t, operacao: t })
    // conferência de ontem + regeneração de hoje ⇒ devida
    expect(av({ conf: todas(CONF_ANT) }).devidas).toEqual(TODAS)
    // conferência de hoje (03:59) + regeneração MAIS NOVA de hoje (tick das 04:02, depois da conferência) ⇒ NÃO devida
    // (pela regra antiga — conferência anterior à última regeneração — seria devida)
    const nova = reg('2026-12-11T04:02:00+00:00', CONT_P)
    const novaO = reg('2026-12-11T04:02:00+00:00', CONT_O, { linhas_venda_sem_operacao: 100 })
    expect(av({ principal: [nova, reg(REG_NOVA, CONT_P)], operacao: [novaO, reg(REG_NOVA, CONT_O)], conf: todas(CONF_NOVA) }).devidas).toEqual([])
    // sem regeneração hoje (só a de ontem) ⇒ não devida, mesmo sem conferência hoje
    const ontem = av({ principal: [reg(REG_ANT, CONT_P)], operacao: [reg(REG_ANT, CONT_O)], conf: todas(CONF_ANT) })
    expect(ontem.devidas).toEqual([])
    expect(av({ principal: [reg(REG_ANT, CONT_P)], operacao: [reg(REG_ANT, CONT_O)], conf: todas(null) }).devidas).toEqual([])
    // o dia é o de SP: 02:30 UTC de 11/12 ainda é 10/12 em SP (regeneração de ontem), 03:00 UTC já é 11/12
    expect(av({ principal: [reg('2026-12-11T02:30:00+00:00', CONT_P)], conf: todas(null) }).devidas).toEqual(['operacao'])
    expect(av({ principal: [reg('2026-12-11T03:00:00+00:00', CONT_P)], conf: todas(null) }).devidas).toEqual(TODAS)
    // a conferência de 02:30 UTC de 11/12 é de ONTEM em SP ⇒ continua devida
    expect(av({ conf: todas('2026-12-11T02:30:00+00:00') }).devidas).toEqual(TODAS)
  })
  it('quando conferir: a regeneração é do SEU tipo (por base) e o dia é o critério', () => {
    expect(av().devidas).toEqual(['fluxo', 'centro', 'contas-receber', 'operacao'])
    expect(av({ conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }).devidas).toEqual([])
    expect(av({ conf: { fluxo: null, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }).devidas).toEqual(['fluxo'])
    expect(av({ conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA } }).devidas).toEqual(['operacao'])
    // a Operação só tem regeneração de ontem (nenhuma hoje) ⇒ não devida
    const so = av({ operacao: [reg(REG_ANT, CONT_O)], conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } })
    expect(so.devidas).toEqual([])
  })
  it('encolheu bloqueia as bases do tipo (e só elas)', () => {
    const a = av({ principal: [reg(REG_NOVA, { ...CONT_P, movimentacao: 10 }), reg(REG_ANT, CONT_P)] })
    expect(a.bloqueadas).toEqual(['fluxo', 'centro', 'contas-receber'])
    expect(a.devidas).toEqual(['operacao'])
  })
})

describe('executarConferenciaSombra — saúde (toda execução)', () => {
  it('sem nada devido: só a saúde — nenhuma conferência, nenhum lock', async () => {
    const c = criar({ saude: saude({ conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }) })
    const r = await c.run()
    expect(c.todas('monde_sb_conferir')).toHaveLength(0)
    expect(c.todas('monde_sb_conferir_operacao')).toHaveLength(0)
    expect(c.comApi).not.toHaveBeenCalled()
    expect(r.bases.map((b) => b.situacao)).toEqual(['nao_devida', 'nao_devida', 'nao_devida', 'nao_devida'])
    expect(r.faseB).toBeNull()
    // condição ausente resolve: parada e encolheu dos dois tipos
    for (const chave of ['parada:principal', 'parada:operacao', 'encolheu:principal', 'encolheu:operacao']) {
      expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, chave)
    }
    // promoção: sem base com chave api ⇒ as seis bases resolvem (voltou a upload; a 6ª, Demonstrativo, desde a v6.6.4)
    for (const b of BASES_FONTE) expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, `promocao_encolheu:${b}`)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(r.saude.alarmes).toMatchObject({ abertos: 0, resolvidos: 10, falhas: 0 })
    expect(r.saude.promocaoEncolheu).toEqual([])
  })

  it('promoção encolheu: abre por base (alvo = base da chave) e notifica; ok/sem_mudanca resolvem; pulado não mexe', async () => {
    const c = criar({
      saude: saude({
        conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA },
        promocao: [
          { base: 'lancamentos-aberto', situacao: 'encolheu', linhas: 100, linhas_antes: 5000, promovida_em: REG_NOVA },
          { base: 'contas-receber', situacao: 'ok', linhas: 20000, linhas_antes: 19000, promovida_em: REG_NOVA },
          { base: 'lancamentos-movimentacao', situacao: 'sem_mudanca', linhas: 100000, linhas_antes: 100000, promovida_em: REG_NOVA },
          { base: 'lancamentos-operacao', situacao: 'pulado', linhas: null, linhas_antes: null, promovida_em: REG_NOVA },
        ],
      }),
    })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'promocao_encolheu:lancamentos-aberto',
      { tipo: 'sombra_api', motivo: 'promocao_encolheu', alvo: 'lancamentos-aberto', linhasAntes: 5000, linhasDepois: 100 })
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    const resolvidos = c.alarme.resolverIncidente.mock.calls.map((x) => x[1] as string)
    expect(resolvidos).toContain('promocao_encolheu:contas-receber')
    expect(resolvidos).toContain('promocao_encolheu:lancamentos-movimentacao')
    expect(resolvidos).toContain('promocao_encolheu:lancamentos-centro-custo')   // sem promoção = voltou a upload
    expect(resolvidos).not.toContain('promocao_encolheu:lancamentos-operacao')   // pulado
    expect(resolvidos).not.toContain('promocao_encolheu:lancamentos-aberto')
    expect(r.saude.promocaoEncolheu).toEqual(['lancamentos-aberto'])
  })

  it('promoção: `[]` é legível; chave ausente/não-array é ILEGÍVEL (null) sem derrubar a saúde; base desconhecida é ignorada', () => {
    expect(lerSaude(saude())!.promocao).toEqual([])
    expect(lerSaude(saude({ semPromocao: true }))!.promocao).toBeNull()
    expect(lerSaude(saude({ promocao: null }))!.promocao).toBeNull()
    expect(lerSaude(saude({ promocao: 'x' }))!.promocao).toBeNull()
    expect(lerSaude(saude({ promocao: ['lixo'] }))!.promocao).toBeNull()   // item que não se atribui a base
    const s = lerSaude(saude({ promocao: [
      { base: 'base-inexistente', situacao: 'ok' },
      { base: 'contas-receber', situacao: 'nova-situacao', linhas: 1, linhas_antes: 2 },
      { base: 'lancamentos-aberto' },   // base conhecida, item malformado
    ] }))!
    expect(s.promocao).toEqual([{ base: 'contas-receber', situacao: 'pulado', linhas: 1, linhasAntes: 2 }])
    expect(s.promocaoIlegivel).toEqual(['lancamentos-aberto'])
  })

  it('promoção ILEGÍVEL (ausente) com alarme aberto: nada de promoção é resolvido nem aberto (fail-closed)', async () => {
    const c = criar({ saude: saude({ semPromocao: true, conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }) })
    const r = await c.run()
    const chaves = [...c.alarme.resolverIncidente.mock.calls, ...c.alarme.abrirIncidente.mock.calls].map((x) => x[1] as string)
    expect(chaves.filter((k) => k.startsWith('promocao_encolheu:'))).toEqual([])
    expect(chaves).toContain('parada:principal')   // o resto da saúde segue
    expect(r.saude.alarmes).toMatchObject({ abertos: 0, resolvidos: 4, falhas: 0 })
  })

  it('promoção ILEGÍVEL (não-array) com alarme aberto: nada de promoção é resolvido', async () => {
    const c = criar({ saude: saude({ promocao: { base: 'lancamentos-aberto' }, conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }) })
    await c.run()
    expect(c.alarme.resolverIncidente.mock.calls.map((x) => x[1] as string).filter((k) => k.startsWith('promocao_encolheu:'))).toEqual([])
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('promoção `[]` (nenhuma base em api) resolve as cinco; item malformado só poupa o alarme da PRÓPRIA base', async () => {
    const vazio = criar({ saude: saude({ promocao: [], conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }) })
    await vazio.run()
    for (const b of BASES_FONTE) expect(vazio.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, `promocao_encolheu:${b}`)
    const mal = avaliarSaude(lerSaude(saude({ promocao: [{ base: 'lancamentos-aberto' }] }))!)
    expect(mal.promocaoResolver).not.toContain('lancamentos-aberto')
    expect(mal.promocaoResolver).toContain('contas-receber')
    expect(avaliarSaude(lerSaude(saude({ semPromocao: true }))!).promocaoResolver).toEqual([])
  })

  it('promoção encolheu continua abrindo junto de itens ilegíveis de outras bases', () => {
    const a = avaliarSaude(lerSaude(saude({ promocao: [
      { base: 'lancamentos-aberto', situacao: 'encolheu', linhas: 0, linhas_antes: 10 },
      { base: 'contas-receber' },
    ] }))!)
    expect(Object.keys(a.promocaoEncolheu)).toEqual(['lancamentos-aberto'])
    expect(a.promocaoResolver).not.toContain('contas-receber')
  })

  it('promoção (puro): encolheu abre; ok/sem_mudanca/ausente resolvem; pulado não abre nem resolve', () => {
    const a = avaliarSaude(lerSaude(saude({ promocao: [
      { base: 'lancamentos-aberto', situacao: 'encolheu', linhas: 0, linhas_antes: 10 },
      { base: 'contas-receber', situacao: 'ok', linhas: 5, linhas_antes: 5 },
      { base: 'lancamentos-operacao', situacao: 'pulado', linhas: null, linhas_antes: null },
    ] }))!)
    expect(Object.keys(a.promocaoEncolheu)).toEqual(['lancamentos-aberto'])
    expect(a.promocaoResolver).toEqual(['lancamentos-movimentacao', 'contas-receber', 'lancamentos-centro-custo', 'demonstrativo-competencia'])
  })

  it('parada: abre o alarme do tipo (notifica na abertura); a outra regeneração resolve', async () => {
    const c = criar({ saude: saude({ principal: [reg('2026-12-09T00:00:00+00:00', CONT_P)] }) })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'parada:principal',
      expect.objectContaining({ tipo: 'sombra_api', motivo: 'parada', alvo: 'principal', horasSemRegenerar: 52 }))
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(c.alarme.marcarNotificado).toHaveBeenCalledWith('inc-1')
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'parada:operacao')
    expect(r.saude.parada).toEqual({ principal: true, operacao: false })
  })

  it('parada: incidente já aberto (novo = false) não reenvia e-mail', async () => {
    const c = criar({ saude: saude({ principal: [] }) })
    c.alarme.abrirIncidente.mockResolvedValue({ novo: false, id: 'inc-1' })
    await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'parada:principal', expect.objectContaining({ horasSemRegenerar: null }))
    expect(c.alarme.enviarAlarmeIngestao).not.toHaveBeenCalled()
  })

  it('encolheu: abre o alarme E a sombra daquele tipo não é conferida; o outro tipo segue', async () => {
    const c = criar({ saude: saude({ principal: [reg(REG_NOVA, { ...CONT_P, aberto: 100 }), reg(REG_ANT, CONT_P)] }) })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'encolheu:principal',
      expect.objectContaining({ motivo: 'encolheu', alvo: 'principal', detalhes: ['Em aberto: 5.000 → 100'] }))
    expect(c.todas('monde_sb_conferir')).toHaveLength(0)
    expect(c.todas('monde_sb_conferir_operacao')).toHaveLength(1)
    expect(c.todas('monde_sb_conferencia_gravar').map((x) => x.args.p_base)).toEqual(['operacao'])
    expect(r.bases.map((b) => b.situacao)).toEqual(['bloqueada', 'bloqueada', 'bloqueada', 'conferida'])
    expect(r.saude.encolheu).toEqual({ principal: true, operacao: false })
  })

  it('sombra zerada = encolheu; aviso de venda sem operação crescendo NÃO alarma nem bloqueia (só entra no resumo)', async () => {
    const z = criar({ saude: saude({ principal: [reg(REG_NOVA, { ...CONT_P, rateio: 0 })] }) })
    await z.run()
    expect(z.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'encolheu:principal', expect.objectContaining({ detalhes: ['Rateio de centro de custo: 0'] }))
    const o = criar({ saude: saude({ operacao: [reg(REG_NOVA, CONT_O, { linhas_venda_sem_operacao: 130 }), reg(REG_ANT, CONT_O, { linhas_venda_sem_operacao: 100 })] }) })
    const ro = await o.run()
    expect(o.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(o.todas('monde_sb_conferir_operacao')).toHaveLength(1)
    expect(ro.saude.linhasVendaSemOperacao).toBe(130)
  })

  it('saúde ilegível ⇒ exceção, nada alterado (nem alarme nem conferência)', async () => {
    const c = criar({ saude: { agora: 'lixo' } })
    await expect(c.run()).rejects.toThrow('monde_sb_saude')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalled()
    expect(c.todas('monde_sb_conferir')).toHaveLength(0)
  })

  it('alarme de saúde que não abriu não derruba o passo e é refeito na próxima execução', async () => {
    const c = criar({ saude: saude({ principal: [] }) })
    c.alarme.abrirIncidente.mockResolvedValue(null)
    const r = await c.run()
    expect(r.saude.alarmes.falhas).toBe(1)
    expect(statusDaSombra(r)).toBe('ok')
  })
})

describe('executarConferenciaSombra — classificação por item (Fase A)', () => {
  it('lista nominal, provisória, sem número e agregado: cada uma na sua classe, sem prova, sem lock', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')),
      conferir: { fluxo: [envelope('fluxo', [
        item('LN', { lista_nominal: true }), item('PV', { provisoria: true }), item(null),
      ])] },
    })
    const r = await c.run()
    expect(c.todas('monde_sb_prova')).toHaveLength(0)
    expect(c.comApi).not.toHaveBeenCalled()
    expect(c.classeDe('fluxo', CHAVE('LN'))).toBe('lista_nominal')
    expect(c.classeDe('fluxo', CHAVE('PV'))).toBe('provisoria')
    expect(c.classeDe('fluxo', '|2026-11')).toBe('nao_classificada')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'conferida', contagens: { listaNominal: 1, provisoria: 1, semNumero: 1, naoClassificadas: 0, reaisLocais: 0 } })
    // sem número não bloqueia: execução completa com reais = 0 resolve
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('grão agregado (dre) ⇒ agregado, nunca alarma', async () => {
    const dre = { chave: `dre|${SEGREDO}|1|2026-11`, grao: 'dre', numero: null, mes: '2026-11', valor_upload: 10, valor_sombra: 20, diferenca: 10, lista_nominal: false, provisoria: false }
    const c = criar({ saude: saude(soDevida('centro')), conferir: { centro: [envelope('centro', [dre, item('R1', { grao: 'rateio', mes: null })])] }, provas: { centro: [{ R1: { alt_inicio: '2026-12-03T12:30:00+00:00' } }] } })
    const r = await c.run()
    expect(c.classeDe('centro', dre.chave)).toBe('agregado')
    expect(c.classeDe('centro', CHAVE('R1'))).toBe('em_transito')
    expect(da(r, 'centro').contagens).toMatchObject({ agregado: 1, emTransito: 1 })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('Operação: comissão ⇒ sem_operacao (D7/D11), operacao_tipo_mes ⇒ agregado, sem número de venda ⇒ não bloqueante; nada alarma', async () => {
    const tipo = { chave: `op|${SEGREDO}|2026-11`, grao: 'operacao_tipo_mes', numero: null, mes: '2026-11', valor_upload: 5, valor_sombra: 6, diferenca: 1, lista_nominal: false, provisoria: false }
    const semNum = { chave: 'v|2026-11', grao: 'sem_numero_venda_mes', numero: null, mes: '2026-11', valor_upload: 5, valor_sombra: 6, diferenca: 1, lista_nominal: false, provisoria: false }
    const c = criar({
      saude: saude(soDevida('operacao')),
      conferir: { operacao: [envelope('operacao', [item('COM1'), tipo, semNum])] },
      provas: { operacao: [{ COM1: { comissao: true } }] },
    })
    const r = await c.run()
    expect(c.todas('monde_sb_conferir_operacao')).toHaveLength(1)
    expect(c.classeDe('operacao', CHAVE('COM1'))).toBe('sem_operacao')
    expect(c.classeDe('operacao', tipo.chave)).toBe('agregado')
    expect(c.classeDe('operacao', semNum.chave)).toBe('nao_classificada')
    expect(da(r, 'operacao')).toMatchObject({ situacao: 'conferida', contagens: { semOperacao: 1, agregado: 1, semNumero: 1, naoClassificadas: 0 } })
    expect(c.comApi).not.toHaveBeenCalled()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:operacao')
  })

  it('comissão só vale na Operação; nas outras bases o item segue para a prova normal', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('X1')])] }, provas: { fluxo: [{ X1: { comissao: true } }] } })
    await c.run()
    expect(c.classeDe('fluxo', CHAVE('X1'))).toBe('real')
  })

  it('alteração conhecida ≥ corte (T_upload − folga) ⇒ em_transito pela prova no banco, sem API', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')),
      conferir: { fluxo: [envelope('fluxo', [item('E1'), item('E2')])] },
      provas: { fluxo: [{ E1: { alt_inicio: '2026-12-03T11:55:00+00:00' }, E2: { alt_inicio: '2026-12-03T11:54:59+00:00' } }] },
    })
    await c.run()
    expect(c.classeDe('fluxo', CHAVE('E1'))).toBe('em_transito')   // exatamente no corte
    expect(c.classeDe('fluxo', CHAVE('E2'))).toBe('real')          // 1 s antes: não é prova; vai à Fase B
    expect(c.comApi).toHaveBeenCalledTimes(1)
  })

  it('prova ilegível ⇒ não classificada (ausência de prova ≠ real), nunca alarma', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('A1')])] } })
    const orig = c.db.rpc
    c.db.rpc = async (fn, args) => (fn === 'monde_sb_prova' ? { data: { t_upload: 'lixo' }, error: null } : orig(fn, args))
    const r = await c.run()
    expect(c.classeDe('fluxo', CHAVE('A1'))).toBe('nao_classificada')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'parcial', contagens: { naoClassificadas: 1 } })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('situação sem_sombra/sem_upload/sem_janela: grava a execução parcial e não mexe em alarme', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [{ situacao: 'sem_upload' }] } })
    const r = await c.run()
    expect(c.gravado('fluxo')).toMatchObject({ situacao: 'sem_upload', divergentes: [] })
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'parcial', motivo: 'sem_upload' })
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('retorno ilegível de conferir ⇒ base em erro, nada gravado, alarme intacto', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [{ situacao: 'ok' }] } })
    const r = await c.run()
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
    expect(statusDaSombra(r)).toBe('erro')
  })

  it('erro de RPC numa base não derruba as outras', async () => {
    const c = criar({ saude: saude(), conferir: { fluxo: ['ERRO'] } })
    const r = await c.run()
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(da(r, 'centro').situacao).toBe('conferida')
    expect(da(r, 'operacao').situacao).toBe('conferida')
  })
})

describe('executarConferenciaSombra — Fase B (sob o lock, mesma decisão da v6.6.2)', () => {
  it('/logs depois do corte ⇒ em_transito e a alteração é REGISTRADA; sem alarme', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('B1')])] } })
    c.api.instantesDeLogs.mockResolvedValue(['2026-12-03T12:10:00.000Z'])
    const r = await c.run()
    expect(c.api.relerDetalhes).toHaveBeenCalledWith(['c-B1'])
    expect(c.classeDe('fluxo', CHAVE('B1'))).toBe('em_transito')
    expect(c.todas('monde_ct_alteracoes_registrar')[0].args.p_itens).toEqual([
      { conta_id: 'c-B1', inicio: '2026-12-03T12:10:00.000Z', fim: '2026-12-03T12:10:00.000Z', fonte: 'logs' },
    ])
    expect(da(r, 'fluxo').contagens).toMatchObject({ emTransito: 1, reaisLocais: 0 })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('prova negativa completa (detalhe lido ≥ T_upload, /logs sem alteração depois do corte) ⇒ real', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('B2')])] } })
    c.api.instantesDeLogs.mockResolvedValue(['2026-12-03T11:00:00.000Z'])
    await c.run()
    expect(c.classeDe('fluxo', CHAVE('B2'))).toBe('real')
  })

  it('reprova depois da releitura: o det_lido_em velho da 1ª prova não vale', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('B3')])] },
      provas: { fluxo: [{ B3: { det_lido_em: ANTIGO } }, { B3: { det_lido_em: LIDO } }] },
    })
    await c.run()
    expect(c.todas('monde_sb_prova')).toHaveLength(2)
    expect(c.classeDe('fluxo', CHAVE('B3'))).toBe('real')
  })

  it('detalhe que a releitura não alcançou (lido antes do upload) ⇒ não classificada, não real', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('B4')])] },
      provas: { fluxo: [{ B4: { det_lido_em: ANTIGO } }] },
    })
    const r = await c.run()
    expect(c.classeDe('fluxo', CHAVE('B4'))).toBe('nao_classificada')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'parcial', contagens: { naoClassificadas: 1, reaisLocais: 0 } })
  })

  it('alteração conhecida que só aparece na reprova (a releitura a gravou) ⇒ em_transito sem gastar /logs', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('B5')])] },
      provas: { fluxo: [{ B5: {} }, { B5: { alt_inicio: '2026-12-03T13:00:00+00:00' } }] },
    })
    await c.run()
    expect(c.classeDe('fluxo', CHAVE('B5'))).toBe('em_transito')
    expect(c.api.instantesDeLogs).not.toHaveBeenCalled()
  })

  it('teto de /logs esgotado ⇒ não classificada; /logs sem acesso (null) ⇒ não classificada', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('T1'), item('T2')])] } })
    const r = await c.run({ tetos: { logs: 1 } })
    expect(c.api.instantesDeLogs).toHaveBeenCalledTimes(1)
    expect([c.classeDe('fluxo', CHAVE('T1')), c.classeDe('fluxo', CHAVE('T2'))].sort()).toEqual(['nao_classificada', 'real'])
    expect(da(r, 'fluxo').situacao).toBe('parcial')

    const n = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('T3')])] } })
    n.api.instantesDeLogs.mockResolvedValue(null)
    await n.run()
    expect(n.classeDe('fluxo', CHAVE('T3'))).toBe('nao_classificada')
  })

  it('prioridade por |diferença| entre TODAS as bases; teto de releitura corta o resto', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo', { conf: { 'contas-receber': CONF_ANT } })),
      conferir: {
        fluxo: [envelope('fluxo', [item('PEQ', { diferenca: -1 }), item('GRANDE', { diferenca: -500 })])],
        'contas-receber': [envelope('contas-receber', [{ chave: 'TIT', grao: 'titulo', numero: 'TIT', valor_upload: 10, valor_sombra: 100, diferenca: 90, lista_nominal: false, provisoria: false }])],
      },
    })
    await c.run({ tetos: { releitura: 2 } })
    expect(c.comApi).toHaveBeenCalledTimes(1)   // UMA aquisição do lock para todas as bases
    expect(c.api.relerDetalhes).toHaveBeenCalledTimes(1)
    expect(c.api.relerDetalhes).toHaveBeenCalledWith(['c-GRANDE', 'c-TIT'])
  })

  it('/logs é cacheado por conta (a mesma conta serve a vários meses) e o veredito vale por base e número', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')),
      conferir: { fluxo: [envelope('fluxo', [item('M1'), { ...item('M1'), chave: 'M1|2026-10', mes: '2026-10' }])] },
    })
    await c.run()
    expect(c.api.instantesDeLogs).toHaveBeenCalledTimes(1)
    expect(c.classeDe('fluxo', 'M1|2026-10')).toBe('real')
  })

  it('número sem conta no espelho: busca por número sob o teto; achou nada ⇒ real; sem busca (teto 0) ⇒ não classificada', async () => {
    const provas = { fluxo: [{ S1: { conta_ids: [] } }] }
    const a = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('S1')])] }, provas })
    await a.run()
    expect(a.api.buscarPorNumero).toHaveBeenCalledWith('S1')
    expect(a.classeDe('fluxo', CHAVE('S1'))).toBe('real')
    const b = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('S1')])] }, provas })
    await b.run({ tetos: { numero: 0 } })
    expect(b.api.buscarPorNumero).not.toHaveBeenCalled()
    expect(b.classeDe('fluxo', CHAVE('S1'))).toBe('nao_classificada')
    // busca que FALHA também não vira real
    const f = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('S1')])] }, provas })
    f.api.buscarPorNumero.mockRejectedValue(new Error('rede'))
    await f.run()
    expect(f.classeDe('fluxo', CHAVE('S1'))).toBe('nao_classificada')
  })

  it('lock não obtido ⇒ base pulada: NADA gravado (não queima uma das 3 execuções), alarme intacto', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('L1')])] } })
    const r = await c.run({ comApi: async () => null })
    expect(da(r, 'fluxo').situacao).toBe('pulado')
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
    expect(statusDaSombra(r)).toBe('ok')
  })

  it('releitura que lança (não-Monde) ⇒ Fase B cortada: nada resolve, o alarme não se perde', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('R1')])] } })
    c.api.relerDetalhes.mockRejectedValue(new Error('bug'))
    const r = await c.run()
    expect(r.faseB?.falha).toBe(true)
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  /** Estraga a 2ª chamada (reprova) de `monde_sb_prova` da base: ilegível, lançando, ou com outro `t_upload`. */
  function quebrarReprova(c: ReturnType<typeof criar>, base: BaseSombra, modo: 'ilegivel' | 'lanca' | 't_upload') {
    const orig = c.db.rpc
    let n = 0
    c.db.rpc = async (fn, args) => {
      if (fn === 'monde_sb_prova' && args?.p_base === base && ++n > 1) {
        if (modo === 'lanca') throw new Error('boom')
        if (modo === 'ilegivel') return { data: { t_upload: 'lixo' }, error: null }
        const r = await orig(fn, args)
        return { data: { ...(r.data as object), t_upload: '2026-12-04T12:00:00+00:00' }, error: null }
      }
      return orig(fn, args)
    }
  }
  const SEM_CONTA = { fluxo: [{ S1: { conta_ids: [] } }] }

  it('reprova ILEGÍVEL: o item não vira real pela prova velha (nem pelo ramo "sem conta + busca ok"); prova_tentada = false', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('S1')])] }, provas: SEM_CONTA })
    quebrarReprova(c, 'fluxo', 'ilegivel')
    const r = await c.run()
    expect(c.api.buscarPorNumero).toHaveBeenCalled()
    expect(c.classeDe('fluxo', CHAVE('S1'))).toBe('nao_classificada')
    expect(c.gravado('fluxo').divergentes[0]).toMatchObject({ prova_tentada: false })
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'parcial', contagens: { reaisLocais: 0, naoClassificadas: 1 } })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('reprova que LANÇA: idem', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('S1'), item('B9')])] }, provas: SEM_CONTA })
    quebrarReprova(c, 'fluxo', 'lanca')
    const r = await c.run()
    expect(c.classeDe('fluxo', CHAVE('S1'))).toBe('nao_classificada')
    expect(c.classeDe('fluxo', CHAVE('B9'))).toBe('nao_classificada')   // com conta e detalhe fresco, mas a reprova não veio
    expect(c.gravado('fluxo').divergentes.every((d) => (d as { prova_tentada?: boolean }).prova_tentada === false)).toBe(true)
    expect(r.faseB?.falha).toBe(true)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('t_upload mudou entre a 1ª prova e a reprova ⇒ base pulada: nada gravado, segue devida', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('U1')])] } })
    quebrarReprova(c, 'fluxo', 't_upload')
    const r = await c.run()
    expect(da(r, 'fluxo').situacao).toBe('pulado')
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('a falha é POR BASE: a reprova quebrada no centro não torna o fluxo incompleto', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo', { conf: { centro: CONF_ANT } })),
      conferir: { fluxo: [envelope('fluxo', [item('F1')])], centro: [envelope('centro', [item('C1', { grao: 'rateio' })])] },
    })
    quebrarReprova(c, 'centro', 'ilegivel')
    const r = await c.run()
    expect(c.comApi).toHaveBeenCalledTimes(1)
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'conferida', contagens: { reaisLocais: 1 } })
    expect(da(r, 'centro')).toMatchObject({ situacao: 'parcial', contagens: { naoClassificadas: 1 } })
    expect(r.faseB?.falha).toBe(true)
  })

  it('prova_tentada: true só para o que a Fase B tentou e ficou não classificado; o que o orçamento não alcançou vai false', async () => {
    const provas = { fluxo: [{ T1: { det_lido_em: ANTIGO }, T2: { det_lido_em: ANTIGO } }] }
    const tentou = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('T1')])] }, provas })
    await tentou.run()
    expect(tentou.gravado('fluxo').divergentes[0]).toMatchObject({ classe: 'nao_classificada', prova_tentada: true })
    const naoAlcancou = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('T2')])] }, provas })
    await naoAlcancou.run({ tetos: { releitura: 0, logs: 0, numero: 0 } })
    expect(naoAlcancou.gravado('fluxo').divergentes[0]).toMatchObject({ classe: 'nao_classificada', prova_tentada: false })
    // item sem número (sem Fase B) e item que virou real: false
    const sem = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item(null), item('R5')])] } })
    await sem.run()
    expect(sem.gravado('fluxo').divergentes.every((d) => (d as { prova_tentada?: boolean }).prova_tentada === false)).toBe(true)
  })

  it('semProva do e-mail vem de reais_sem_prova (não de promovidas)', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('RS')])] },
      gravarRet: () => ({ conferencia_id: 1, reais: 1, reais_novos: 0, promovidas: 5, reais_sem_prova: 1 }),
    })
    await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo', expect.objectContaining({ reais: 1, semProva: 1 }))
  })

  it('Operação: numero_mes provisória (venda ainda não lida) ⇒ provisoria, sem prova, sem Fase B, sem alarme', async () => {
    const c = criar({ saude: saude(soDevida('operacao')), conferir: { operacao: [envelope('operacao', [item('OPV', { provisoria: true })])] } })
    const r = await c.run()
    expect(c.todas('monde_sb_prova')).toHaveLength(0)
    expect(c.comApi).not.toHaveBeenCalled()
    expect(c.classeDe('operacao', CHAVE('OPV'))).toBe('provisoria')
    expect(da(r, 'operacao')).toMatchObject({ situacao: 'conferida', contagens: { provisoria: 1 } })
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
  })

  it('truncado POR GRÃO (contagens.<grao>.truncado) vale: lista truncada, não resolve', async () => {
    const env = envelope('operacao', [], { truncado: undefined, contagens: { numero_mes: { truncado: true } } })
    expect(lerConferirSombra(env)).toMatchObject({ truncado: true })
    const c = criar({ saude: saude(soDevida('operacao')), conferir: { operacao: [env] } })
    const r = await c.run()
    expect(da(r, 'operacao')).toMatchObject({ situacao: 'parcial', motivo: 'lista truncada' })
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:operacao')
  })
})

describe('executarConferenciaSombra — alarme de estado por base', () => {
  const reaisFluxo = () => criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('A1'), item('A2', { diferenca: -50 })])] } })

  it('reais > 0 ABRE (notifica só ao abrir) com a amostra só de itens com número', async () => {
    const c = reaisFluxo()
    const r = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo',
      expect.objectContaining({ motivo: 'divergencia', alvo: 'fluxo', reais: 2, emTransito: 0, semProva: 0 }))
    const alarme = c.alarme.abrirIncidente.mock.calls[0][2] as Extract<AlarmeSombraApi, { motivo: 'divergencia' }>
    expect(alarme.amostra).toEqual(expect.arrayContaining(['A1 · 2026-11 · 100,00 × 90,00', 'A2 · 2026-11 · 100,00 × 90,00']))
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(c.alarme.marcarNotificado).toHaveBeenCalledWith('inc-1')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'conferida', notificado: true, contagens: { reais: 2, reaisLocais: 2 } })
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('incidente já aberto (novo = false): não notifica de novo', async () => {
    const c = reaisFluxo()
    c.alarme.abrirIncidente.mockResolvedValue({ novo: false, id: 'inc-1' })
    const r = await c.run()
    expect(c.alarme.enviarAlarmeIngestao).not.toHaveBeenCalled()
    expect(da(r, 'fluxo').notificado).toBe(false)
  })

  it('e-mail que falha não perde o incidente nem vira erro da base', async () => {
    const c = reaisFluxo()
    c.alarme.enviarAlarmeIngestao.mockResolvedValue({ ok: false, erro: 'smtp 421' } as never)
    const r = await c.run()
    expect(c.alarme.marcarNotificado).not.toHaveBeenCalled()
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'conferida', notificado: false })
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toBeUndefined()
  })

  it('execução completa com reais = 0 RESOLVE', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('Z1', { alteracao: null })])] }, provas: { fluxo: [{ Z1: { alt_inicio: '2026-12-03T12:30:00+00:00' } }] } })
    await c.run()
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('não mexe quando incompleta: item COM número não classificado, ou lista truncada', async () => {
    const a = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('N1')])] }, provas: { fluxo: [{ N1: { det_lido_em: ANTIGO } }] } })
    await a.run()
    expect(a.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
    expect(a.alarme.abrirIncidente).not.toHaveBeenCalled()
    const t = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('LN', { lista_nominal: true })], { truncado: true })] } })
    const r = await t.run()
    expect(t.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'parcial', motivo: 'lista truncada' })
  })

  it('real + incompleta ainda ABRE (o que é real não espera o resto)', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('RR'), item('NN')])] }, provas: { fluxo: [{ NN: { det_lido_em: ANTIGO } }] } })
    await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo', expect.objectContaining({ reais: 1 }))
  })

  it('promoção da 3ª execução (RPC conta mais reais que o local): abre com semProva e a amostra completa com as não classificadas', async () => {
    const c = criar({
      saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('P1')])] }, provas: { fluxo: [{ P1: { det_lido_em: ANTIGO } }] },
      gravarRet: () => ({ conferencia_id: 1, reais: 1, reais_novos: 1 }),
    })
    await c.run()
    const alarme = c.alarme.abrirIncidente.mock.calls[0][2] as Extract<AlarmeSombraApi, { motivo: 'divergencia' }>
    expect(alarme).toMatchObject({ reais: 1, semProva: 1 })
    expect(alarme.amostra).toEqual(['P1 · 2026-11 · 100,00 × 90,00'])
  })

  it('gravação ilegível ⇒ base em erro, alarme intacto', async () => {
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('G1')])] }, gravarRet: () => 'x' })
    const r = await c.run()
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo')
  })

  it('alarme que NÃO abriu fica pendente em sb_alarme_pendente:<base> e a base sai erro', async () => {
    const c = reaisFluxo()
    c.alarme.abrirIncidente.mockResolvedValue(null)
    const r = await c.run()
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'erro', motivo: expect.stringContaining('pendente') })
    const guardado = JSON.parse(c.ctl.get('sb_alarme_pendente:fluxo') as string)
    expect(guardado).toMatchObject({ acao: 'abrir', alarme: { tipo: 'sombra_api', motivo: 'divergencia', alvo: 'fluxo', reais: 2 } })
    expect(c.todas('monde_ct_controle_gravar')).toHaveLength(0)   // chave sb_*: não passa por RPC que só aceita ct_*
  })

  it('a decisão pendente é reaplicada na PRÓXIMA execução mesmo sem base devida, e a chave é limpa', async () => {
    const pendente = JSON.stringify({ acao: 'abrir', alarme: { tipo: 'sombra_api', motivo: 'divergencia', alvo: 'fluxo', reais: 2, emTransito: 0, semProva: 0, amostra: ['A1 · 2026-11 · 100,00 × 90,00'] } })
    const c = criar({
      saude: saude({ conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }),
      controle: { 'sb_alarme_pendente:fluxo': pendente },
    })
    const r = await c.run()
    expect(c.todas('monde_sb_conferir')).toHaveLength(0)
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo', expect.objectContaining({ reais: 2 }))
    expect(c.alarme.enviarAlarmeIngestao).toHaveBeenCalledTimes(1)
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toBe('')
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'nao_devida', notificado: true })
  })

  it('pendente que falha de novo é mantido; ilegível é mantido e a base sai erro', async () => {
    const pendente = JSON.stringify({ acao: 'resolver' })
    const c = criar({ saude: saude({ conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }), controle: { 'sb_alarme_pendente:fluxo': pendente, 'sb_alarme_pendente:centro': 'isto nao e json' } })
    c.alarme.resolverIncidente.mockImplementation(async (_t, chave) => chave !== 'divergencia:fluxo')
    const r = await c.run()
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toBe(pendente)
    expect(c.ctl.get('sb_alarme_pendente:centro')).toBe('isto nao e json')
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(da(r, 'centro').situacao).toBe('erro')
    expect(statusDaSombra(r)).toBe('erro')
  })

  it('pendente que não pôde ser gravado (3 tentativas) é dito, e a base sai erro', async () => {
    const c = reaisFluxo()
    c.alarme.abrirIncidente.mockResolvedValue(null)
    c.falhar.pendente = 3
    const r = await c.run()
    expect(da(r, 'fluxo').motivo).toContain('NÃO pôde ser gravada')
    expect(c.todas('monde_ingest_control_set')).toHaveLength(3)
  })
})

describe('monde_sb_prova em lotes de até 2000 números distintos', () => {
  const muitos = (n: number) => Array.from({ length: n }, (_, i) => item(`N${i}`, { diferenca: -1 }))
  const alt = { alt_inicio: '2026-12-03T12:30:00+00:00' }   // todos em trânsito: sem Fase B

  it('2001 números ⇒ 2 chamadas (2000 + 1), resultados juntados', async () => {
    const mapa = Object.fromEntries(Array.from({ length: 2001 }, (_, i) => [`N${i}`, alt]))
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', muitos(2001))] }, provas: { fluxo: [mapa] } })
    const r = await c.run()
    const lotes = c.todas('monde_sb_prova').map((x) => (x.args.p_numeros as string[]).length)
    expect(lotes).toEqual([2000, 1])
    expect(c.comApi).not.toHaveBeenCalled()
    expect(da(r, 'fluxo')).toMatchObject({ situacao: 'conferida', contagens: { divergentes: 2001, emTransito: 2001 } })
  })

  it('número repetido (vários meses) conta uma vez; t_upload divergente entre lotes ⇒ pulado, nada gravado', async () => {
    const itens = [...muitos(2001), { ...item('N0'), chave: 'N0|2026-10', mes: '2026-10' }]
    const c = criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', itens)] } })
    const orig = c.db.rpc
    let n = 0
    c.db.rpc = async (fn, args) => {
      const r = await orig(fn, args)
      if (fn === 'monde_sb_prova' && ++n === 2) return { data: { ...(r.data as object), t_upload: '2026-12-04T12:00:00+00:00' }, error: null }
      return r
    }
    const res = await c.run()
    expect(c.todas('monde_sb_prova').map((x) => (x.args.p_numeros as string[]).length)).toEqual([2000, 1])
    expect(da(res, 'fluxo').situacao).toBe('pulado')
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
  })
})

describe('prova_tentada só conta RESPOSTA LEGÍVEL', () => {
  const nc = (c: ReturnType<typeof criar>) => c.gravado('fluxo').divergentes[0]
  const velho = { fluxo: [{ T1: { det_lido_em: ANTIGO } }] }
  const um = () => ({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('T1')])] } })

  it('caso feliz: releitura ok + /logs com lista ⇒ true', async () => {
    const c = criar({ ...um(), provas: velho })
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'nao_classificada', prova_tentada: true })
  })
  it('busca por número que lança ⇒ false', async () => {
    const c = criar({ ...um(), provas: { fluxo: [{ T1: { conta_ids: [] } }] } })
    c.api.buscarPorNumero.mockRejectedValue(new Error('rede'))
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'nao_classificada', prova_tentada: false })
  })
  it('busca por número que termina sem lançar ⇒ true (e o número vira real)', async () => {
    const c = criar({ ...um(), provas: { fluxo: [{ T1: { conta_ids: [] } }] } })
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'real', prova_tentada: false })   // real não é "tentada": o campo só vale p/ não classificada
  })
  it('releitura que LANÇA ⇒ false', async () => {
    const c = criar({ ...um(), provas: velho })
    c.api.relerDetalhes.mockRejectedValue(new Error('rede'))
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'nao_classificada', prova_tentada: false })
  })
  it('releitura com falhas > 0 ⇒ false para o lote inteiro (conservador)', async () => {
    const c = criar({ ...um(), provas: velho })
    c.api.relerDetalhes.mockResolvedValue({ lidas: 0, excluidas: 0, falhas: 1 })
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'nao_classificada', prova_tentada: false })
  })
  it('/logs que rejeita (null) ⇒ false, mesma classe', async () => {
    const c = criar({ ...um(), provas: velho })
    c.api.instantesDeLogs.mockRejectedValue(new Error('rede'))
    await c.run()
    expect(nc(c)).toMatchObject({ classe: 'nao_classificada', prova_tentada: false })
  })
})

describe('falha depois da gravação, t_upload da Operação, pendente velho, contagem de aberturas', () => {
  const reais = () => criar({ saude: saude(soDevida('fluxo')), conferir: { fluxo: [envelope('fluxo', [item('A1')])] } })

  it('exceção ao aplicar o alarme DEPOIS do gravar ⇒ vira falha: decisão guardada como pendente, base erro', async () => {
    const c = reais()
    c.alarme.abrirIncidente.mockRejectedValue(new Error('boom'))
    const r = await c.run()
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(1)
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(JSON.parse(c.ctl.get('sb_alarme_pendente:fluxo') as string)).toMatchObject({ acao: 'abrir', alarme: { motivo: 'divergencia', alvo: 'fluxo' } })
  })
  it('marcarNotificado que lança depois de abrir ⇒ idem', async () => {
    const c = reais()
    c.alarme.marcarNotificado.mockRejectedValue(new Error('boom'))
    const r = await c.run()
    expect(da(r, 'fluxo').situacao).toBe('erro')
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toContain('"acao":"abrir"')
  })

  const opEnv = (t: string) => envelope('operacao', [item('O1')], { t_upload: t })
  const opAlt = { operacao: [{ O1: { alt_inicio: '2026-12-03T12:30:00+00:00' } }] }
  it('Operação: t_upload do conferir ≠ t_upload da prova ⇒ pulado, nada gravado', async () => {
    const c = criar({ saude: saude(soDevida('operacao')), conferir: { operacao: [opEnv('2026-12-04T12:00:00+00:00')] }, provas: opAlt })
    const r = await c.run()
    expect(da(r, 'operacao').situacao).toBe('pulado')
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
  })
  it('Operação: t_upload igual ao da prova ⇒ segue normal', async () => {
    const c = criar({ saude: saude(soDevida('operacao')), conferir: { operacao: [opEnv(T_UP)] }, provas: opAlt })
    const r = await c.run()
    expect(da(r, 'operacao').situacao).toBe('conferida')
  })

  const todasNovas = { conf: { fluxo: CONF_NOVA, centro: CONF_NOVA, 'contas-receber': CONF_NOVA, operacao: CONF_NOVA } }
  const pend = (em: number) => JSON.stringify({
    acao: 'abrir', em: new Date(em).toISOString(),
    alarme: { tipo: 'sombra_api', motivo: 'divergencia', alvo: 'fluxo', reais: 2, emTransito: 0, semProva: 0, amostra: [] },
  })
  it('pendente de ABRIR com mais de 26 h é descartado (chave limpa, log só de contagem), não reaplicado', async () => {
    const c = criar({ saude: saude(todasNovas), controle: { 'sb_alarme_pendente:fluxo': pend(Date.now() - 30 * 3_600_000) } })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toBe('')
    expect(JSON.stringify(c.onLog.mock.calls)).toContain('descartado')
    expect(da(r, 'fluxo').situacao).toBe('nao_devida')
  })
  it('pendente de ABRIR recente (< 26 h) é reaplicado', async () => {
    const c = criar({ saude: saude(todasNovas), controle: { 'sb_alarme_pendente:fluxo': pend(Date.now() - 2 * 3_600_000) } })
    await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledWith(TIPO_ALARME_SOMBRA, 'divergencia:fluxo', expect.anything())
    expect(c.ctl.get('sb_alarme_pendente:fluxo')).toBe('')
  })

  it('alarmesSaude.abertos conta só aberturas NOVAS', async () => {
    const velho = criar({ saude: saude({ principal: [] }) })
    velho.alarme.abrirIncidente.mockResolvedValue({ novo: false, id: 'inc-1' })
    expect((await velho.run()).saude.alarmes.abertos).toBe(0)
    const novo = criar({ saude: saude({ principal: [] }) })
    expect((await novo.run()).saude.alarmes.abertos).toBe(1)
  })
  it('contagem ausente/não numérica na regeneração ⇒ um log por tipo (não é mudo), com rótulo fixo', async () => {
    const c = criar({ saude: saude({ principal: [reg(REG_NOVA, { ...CONT_P, rateio: undefined })], ...todasNovas }) })
    await c.run()
    const logs = c.onLog.mock.calls.map((x) => String(x[0])).filter((m) => m.includes('contagem ausente'))
    expect(logs).toHaveLength(1)
    expect(logs[0]).toContain('Rateio de centro de custo')
  })
})

describe('decidirAlarmeSombra / amostra (puro)', () => {
  const info = { emTransito: 1, amostra: ['a'], semProva: 0 }
  it('abrir / resolver / nada', () => {
    const g = (reais: number) => ({ reais, reaisNovos: 0, promovidas: null, reaisSemProva: null })
    expect(decidirAlarmeSombra('fluxo', g(2), false, info)).toMatchObject({ acao: 'abrir', alarme: { reais: 2, alvo: 'fluxo' } })
    expect(decidirAlarmeSombra('fluxo', g(0), true, info)).toEqual({ acao: 'resolver' })
    expect(decidirAlarmeSombra('fluxo', g(0), false, info)).toEqual({ acao: 'nada', motivo: 'incompleta' })
    expect(decidirAlarmeSombra('fluxo', null, true, info)).toEqual({ acao: 'nada', motivo: 'resultado_ilegivel' })
  })
  it('a amostra do e-mail tem no máximo 10 itens', () => {
    const d = decidirAlarmeSombra('fluxo', { reais: 30, reaisNovos: 0, promovidas: null, reaisSemProva: null }, true, { ...info, amostra: Array.from({ length: 30 }, (_, i) => `n${i}`) })
    expect(d.acao === 'abrir' && d.alarme.motivo === 'divergencia' && d.alarme.amostra).toHaveLength(10)
  })
  it('linha da amostra: número · mês · valores', () => {
    const base: ItemSombra = { chave: 'k', grao: 'titulo', numero: '123', mes: null, valorUpload: 1234.5, valorSombra: null, diferenca: 0, listaNominal: false, provisoria: false }
    expect(linhaAmostraSombra({ ...base, numero: '123' })).toBe('123 · — · 1.234,50 × —')
  })
})

describe('D6 — nenhum nome em log, resumo ou e-mail', () => {
  it('a chave dos grãos dre/operacao_tipo_mes (que pode ter nome) nunca sai do banco', async () => {
    const dre = { chave: `dre|${SEGREDO}|1|2026-11`, grao: 'dre', numero: null, mes: '2026-11', valor_upload: 10, valor_sombra: 20, diferenca: 10, lista_nominal: false, provisoria: false }
    const tipo = { chave: `op|${SEGREDO}|2026-11`, grao: 'operacao_tipo_mes', numero: null, mes: '2026-11', valor_upload: 5, valor_sombra: 6, diferenca: 1, lista_nominal: false, provisoria: false }
    const semNum = { chave: `v|${SEGREDO}`, grao: 'sem_numero_venda_mes', numero: null, mes: '2026-11', valor_upload: 5, valor_sombra: 6, diferenca: 1, lista_nominal: false, provisoria: false }
    const c = criar({
      saude: saude(),
      conferir: {
        centro: [envelope('centro', [dre, item('R9', { grao: 'rateio' })])],
        operacao: [envelope('operacao', [tipo, semNum, item('OP9')])],
      },
    })
    c.alarme.abrirIncidente.mockResolvedValue(null)   // força também o caminho de log do pendente
    const r = await c.run()
    expect(JSON.stringify(r)).not.toContain(SEGREDO)
    expect(JSON.stringify(c.onLog.mock.calls)).not.toContain(SEGREDO)
    expect(JSON.stringify(c.alarme.enviarAlarmeIngestao.mock.calls)).not.toContain(SEGREDO)
    expect(JSON.stringify(c.alarme.abrirIncidente.mock.calls)).not.toContain(SEGREDO)
    expect(JSON.stringify([...c.ctl.values()])).not.toContain(SEGREDO)
    // o resumo é só contagem/estado: nenhum campo de texto livre além do `motivo` fixo
    for (const b of r.bases) expect(Object.keys(b).sort()).toEqual(['base', 'contagens', 'motivo', 'notificado', 'situacao'])
  })
})

describe('alarme sombra_api — e-mail, reenvio e rótulo', () => {
  const diverg: AlarmeSombraApi = { tipo: 'sombra_api', motivo: 'divergencia', alvo: 'centro', reais: 3, emTransito: 4, semProva: 2, amostra: ['R1 · 2026-11 · 100,00 × 90,00'] }
  const parada: AlarmeSombraApi = { tipo: 'sombra_api', motivo: 'parada', alvo: 'operacao', horasSemRegenerar: 52, ultimaRegeneracaoEm: '09/12/2026 às 00:00' }
  const nunca: AlarmeSombraApi = { tipo: 'sombra_api', motivo: 'parada', alvo: 'principal', horasSemRegenerar: null, ultimaRegeneracaoEm: null }
  const encolheu: AlarmeSombraApi = { tipo: 'sombra_api', motivo: 'encolheu', alvo: 'principal', detalhes: ['Em aberto: 5.000 → 100'] }
  const promo: AlarmeSombraApi = { tipo: 'sombra_api', motivo: 'promocao_encolheu', alvo: 'lancamentos-aberto', linhasAntes: 5000, linhasDepois: 100 }
  const volta = (a: AlarmeSombraApi) => comoAlarmeIngestao(TIPO_ALARME_SOMBRA, JSON.parse(JSON.stringify(a)))

  it('divergência: o e-mail EXIGE os dados no corpo e diz que é a SOMBRA', () => {
    const t = templateAlarmeIngestao(diverg, { teste: false, link: null })
    expect(t.assunto).toContain('3 item(ns) da sombra divergem do upload')
    expect(t.assunto).toContain('Centro de custo')
    for (const trecho of ['Em trânsito', 'R1 · 2026-11 · 100,00 × 90,00', 'Sem prova de alteração após 3 conferências seguidas', 'sendo 2 sem prova', 'SOMBRA', 'nenhum enquanto a base estiver em upload']) {
      expect(t.text).toContain(trecho)
      expect(t.html).toContain(trecho)
    }
    expect(templateAlarmeIngestao({ ...diverg, semProva: 0 } as AlarmeSombraApi, { teste: false, link: null }).text).not.toContain('Sem prova')
  })
  it('parada: exige as horas e a última regeneração; "nunca" tem texto próprio', () => {
    const t = templateAlarmeIngestao(parada, { teste: false, link: null })
    expect(t.assunto).toContain('Regeneração da sombra parada')
    for (const trecho of ['2 dias', '09/12/2026 às 00:00', 'Sombra da Operação']) expect(t.text).toContain(trecho)
    const n = templateAlarmeIngestao(nunca, { teste: false, link: null })
    expect(n.text).toContain('NUNCA foi regenerada')
    expect(n.text).toContain('nunca registrada')
  })
  it('encolheu: exige a tabela e o antes → depois, e avisa que a conferência foi suspensa', () => {
    const t = templateAlarmeIngestao(encolheu, { teste: false, link: null })
    expect(t.assunto).toContain('Sombra encolheu')
    for (const trecho of ['Em aberto: 5.000 → 100', 'suspensa']) expect(t.text).toContain(trecho)
  })
  it('promoção encolheu: o e-mail diz a base, antes → depois e que a cópia anterior segue valendo', () => {
    const t = templateAlarmeIngestao(promo, { teste: false, link: null })
    expect(t.assunto).toContain('Promoção recusada')
    for (const trecho of ['Lançamentos por Vencimento (em aberto)', '5.000 → 100', 'cópia anterior segue valendo']) {
      expect(t.text).toContain(trecho)
      expect(t.html).toContain(trecho)
    }
    expect(templateAlarmeIngestao({ ...promo, linhasAntes: null } as AlarmeSombraApi, { teste: false, link: null }).text).toContain('— → 100')
  })
  it('o detalhe gravado é reidratado pelo vigia (JSON ida e volta) — sem o ramo o reenvio sumiria em silêncio', () => {
    for (const a of [diverg, parada, nunca, encolheu, promo, { ...promo, linhasAntes: null } as AlarmeSombraApi]) expect(volta(a)).toEqual(a)
    expect(volta({ ...promo, alvo: 'fluxo' } as never)).toBeNull()
    expect(volta({ ...promo, linhasDepois: 'x' } as never)).toBeNull()
    expect(volta({ ...diverg, alvo: 'base-inexistente' } as never)).toBeNull()
    expect(volta({ ...diverg, alvo: 'principal' } as never)).toBeNull()       // alvo de outro motivo
    expect(volta({ ...parada, alvo: 'fluxo' } as never)).toBeNull()
    expect(volta({ ...diverg, semProva: undefined } as never)).toBeNull()
    expect(volta({ ...diverg, amostra: [1] } as never)).toBeNull()
    expect(volta({ ...parada, horasSemRegenerar: 'x' } as never)).toBeNull()
    expect(volta({ ...encolheu, detalhes: 'x' } as never)).toBeNull()
    expect(volta({ ...diverg, motivo: 'outro' } as never)).toBeNull()
  })
  it('tem rótulo na tela de ingestão (não cai no tipo cru)', () => {
    expect(rotuloAlarme(TIPO_ALARME_SOMBRA)).not.toBe(TIPO_ALARME_SOMBRA)
  })
})
