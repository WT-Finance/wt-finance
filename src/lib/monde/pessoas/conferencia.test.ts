import { describe, it, expect, vi, beforeEach } from 'vitest'

// Como `demonstrativo/conferencia.test.ts`: camadas de alarme/e-mail (server-only, admin client) neutralizadas; alarmes
// INJETADOS; RPCs por um db falso.
vi.mock('server-only', () => ({}))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => { throw new Error('admin real não deve ser chamado') } }))
vi.mock('@/lib/email/alarme-ingestao', () => ({ enviarAlarmeIngestao: vi.fn() }))

import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { executarConferenciaPessoas, lerConferenciaPessoas, linhaAmostraPessoas } from './conferencia'

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}) })

const MANHA = new Date('2026-12-21T13:00:00Z')     // 10:00 em SP
const MADRUGADA = new Date('2026-12-21T08:00:00Z') // 05:00 em SP
const HOJE = '2026-12-21'
const COMPLETA_RECENTE = '2026-12-21 05:00:00.1+00'   // 8 h antes de MANHA
const COMPLETA_VELHA = '2026-12-19 05:00:00+00'       // 56 h antes

function item(classe: string, over: Record<string, unknown> = {}) {
  return { chave: 'p:abcdef0123456789', grao: 'nome:email', numero: '1234', mes: null, classe, valor_upload: null, valor_sombra: null, diferenca: null, lista_nominal: false, ...over }
}
const envelope = (divergentes: unknown[] = [], over: Record<string, unknown> = {}) =>
  ({ situacao: 'ok', truncado: false, contagens: { populacao: 3 }, divergentes, ...over })

interface Cfg { controle?: Record<string, string>; conferir?: unknown; gravarRet?: unknown }
function criar(cfg: Cfg = {}) {
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const ctl = new Map(Object.entries({ pessoa_passada_completa_em: COMPLETA_RECENTE, ...(cfg.controle ?? {}) }))
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      switch (fn) {
        case 'monde_ingest_control_get': return { data: ctl.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ingest_control_set': ctl.set(String(args.p_chave), String(args.p_valor)); return { data: null, error: null }
        case 'monde_sb_conferir_pessoas':
          return cfg.conferir === 'ERRO' ? { data: null, error: { message: 'timeout' } } : { data: cfg.conferir ?? envelope(), error: null }
        case 'monde_sb_conferencia_gravar': {
          if (cfg.gravarRet !== undefined) return { data: cfg.gravarRet, error: null }
          const r = args.p_resultado as { divergentes: { classe: string }[] }
          const reais = r.divergentes.filter((d) => d.classe === 'real').length
          return { data: { base: args.p_base, reais, reais_novos: reais }, error: null }
        }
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
  const run = (agora = MANHA) => executarConferenciaPessoas({ db, onLog: vi.fn(), agora, alarme: alarme as unknown as DependenciasAlarme })
  const todas = (fn: string) => chamadas.filter((c) => c.fn === fn)
  return { ctl, alarme, run, todas }
}

describe('leitura do retorno — ilegível nunca vira zero', () => {
  it('lerConferenciaPessoas', () => {
    expect(lerConferenciaPessoas(envelope([item('real')]))).toMatchObject({ situacao: 'ok', truncado: false })
    expect(lerConferenciaPessoas(envelope([item('vinculo_manual'), item('vinculo_auto'), item('em_transito')]))).toMatchObject({ situacao: 'ok' })
    expect(lerConferenciaPessoas({ situacao: 'sem_sombra' })).toEqual({ situacao: 'sem_sombra' })
    expect(lerConferenciaPessoas({ situacao: 'sem_upload' })).toEqual({ situacao: 'sem_upload' })
    expect(lerConferenciaPessoas(null)).toBeNull()
    expect(lerConferenciaPessoas({ situacao: 'ok' })).toBeNull()
    expect(lerConferenciaPessoas(envelope([item('inventada')]))).toBeNull()
    expect(lerConferenciaPessoas(envelope([], { truncado: 'sim' }))).toBeNull()
  })
  it('amostra: só código, campos e classe', () => {
    expect(linhaAmostraPessoas({ numero: '1234', grao: 'nome:documento,email', classe: 'real' })).toBe('1234 · nome:documento,email · real')
    expect(linhaAmostraPessoas({ numero: null, grao: 'sem_api', classe: 'real' })).toBe('— · sem_api · real')
  })
})

describe('conferência diária — 1×/dia, a partir das 07h SP', () => {
  it('antes das 07h SP não confere', async () => {
    const c = criar()
    const r = await c.run(MADRUGADA)
    expect(c.todas('monde_sb_conferir_pessoas')).toHaveLength(0)
    expect(r.conferencia).toBeUndefined()
    expect(c.ctl.has('pessoa_conferencia_dia')).toBe(false)
  })

  it('sem real: confere, grava a base "pessoas", resolve o alarme e marca o dia; não repete no mesmo dia', async () => {
    const c = criar({ conferir: envelope([item('vinculo_manual'), item('vinculo_auto'), item('em_transito')]) })
    const r1 = await c.run()
    expect(c.todas('monde_sb_conferencia_gravar')[0].args.p_base).toBe('pessoas')
    expect(r1.conferencia).toMatchObject({ situacao: 'ok', alarme: 'resolvido', gravacao: { reais: 0 } })
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith('sombra_api', 'divergencia:pessoas')
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalledWith('sombra_api', 'divergencia:pessoas', expect.anything())
    expect(c.ctl.get('pessoa_conferencia_dia')).toBe(HOJE)
    await c.run()
    expect(c.todas('monde_sb_conferir_pessoas')).toHaveLength(1)
  })

  it('com real: abre o alarme de estado com amostra só de código · campos · classe', async () => {
    const c = criar({ conferir: envelope([item('real', { numero: '77', grao: 'vinculo_auto:cep' }), item('em_transito')]) })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).toHaveBeenCalledTimes(1)
    const [tipo, chave, alarme] = c.alarme.abrirIncidente.mock.calls[0] as unknown as [string, string, Record<string, unknown>]
    expect(tipo).toBe('sombra_api')
    expect(chave).toBe('divergencia:pessoas')
    expect(alarme).toMatchObject({ motivo: 'divergencia', alvo: 'pessoas', reais: 1, emTransito: 1, amostra: ['77 · vinculo_auto:cep · real'] })
    expect(c.alarme.marcarNotificado).toHaveBeenCalledTimes(1)
    expect(r.conferencia).toMatchObject({ situacao: 'ok', alarme: 'aberto' })
    expect(c.ctl.get('pessoa_conferencia_dia')).toBe(HOJE)
  })

  it('alarme já aberto ⇒ "mantido" (sem novo e-mail)', async () => {
    const c = criar({ conferir: envelope([item('real')]) })
    c.alarme.abrirIncidente.mockResolvedValueOnce({ novo: false, id: 'inc-1' })
    const r = await c.run()
    expect(r.conferencia?.alarme).toBe('mantido')
    expect(c.alarme.enviarAlarmeIngestao).not.toHaveBeenCalled()
  })

  it('sem_sombra / sem_upload: sem gravar, sem alarme, sem marcar o dia', async () => {
    for (const situacao of ['sem_sombra', 'sem_upload']) {
      const c = criar({ conferir: { situacao, divergentes: [], contagens: {} } })
      const r = await c.run()
      expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
      expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
      expect(r.conferencia).toMatchObject({ situacao, alarme: 'nenhum' })
      expect(c.ctl.has('pessoa_conferencia_dia')).toBe(false)
      expect(r.erros).toEqual([])
    }
  })

  it('incidente que não abre: erro e o dia NÃO é marcado', async () => {
    const c = criar({ conferir: envelope([item('real')]) })
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    const r = await c.run()
    expect(r.conferencia?.alarme).toBe('falhou')
    expect(r.erros).toHaveLength(1)
    expect(c.ctl.has('pessoa_conferencia_dia')).toBe(false)
  })

  it('RPC de conferência com erro ou retorno ilegível: não lança, vai para erros e não marca o dia', async () => {
    for (const conferir of ['ERRO', { lixo: true }]) {
      const c = criar({ conferir })
      const r = await c.run()
      expect(r.erros.length).toBeGreaterThan(0)
      expect(c.ctl.has('pessoa_conferencia_dia')).toBe(false)
      expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
    }
  })

  it('retorno da gravação ilegível: não abre nem resolve; não marca o dia', async () => {
    const c = criar({ conferir: envelope([item('real')]), gravarRet: 'lixo' })
    const r = await c.run()
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalledWith('sombra_api', 'divergencia:pessoas', expect.anything())
    expect(c.alarme.resolverIncidente).not.toHaveBeenCalledWith('sombra_api', 'divergencia:pessoas')
    expect(r.erros.length).toBeGreaterThan(0)
    expect(c.ctl.has('pessoa_conferencia_dia')).toBe(false)
  })
})

describe('saúde — parada:pessoas (> 28 h sem passada completa)', () => {
  it('passada completa há mais de 28 h ⇒ abre o alarme de parada', async () => {
    const c = criar({ controle: { pessoa_passada_completa_em: COMPLETA_VELHA } })
    const r = await c.run()
    const abertura = c.alarme.abrirIncidente.mock.calls.find((x) => x[1] === 'parada:pessoas')
    expect(abertura).toBeDefined()
    expect(abertura![2]).toMatchObject({ motivo: 'parada', alvo: 'pessoas', horasSemRegenerar: 56 })
    expect(r.saude).toEqual({ parada: true })
  })
  it('passada recente ⇒ resolve o alarme de parada', async () => {
    const c = criar()
    const r = await c.run()
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith('sombra_api', 'parada:pessoas')
    expect(r.saude).toEqual({ parada: false })
  })
  it('nenhuma passada completa ainda ⇒ sem alarme (nem abre nem resolve)', async () => {
    const c = criar({ controle: { pessoa_passada_completa_em: '' } })
    const r = await c.run()
    expect(r.saude).toBeUndefined()
    expect(c.alarme.abrirIncidente.mock.calls.find((x) => x[1] === 'parada:pessoas')).toBeUndefined()
    expect(c.alarme.resolverIncidente.mock.calls.find((x) => x[1] === 'parada:pessoas')).toBeUndefined()
  })
  it('a saúde roda mesmo com a conferência em sem_upload', async () => {
    const c = criar({ controle: { pessoa_passada_completa_em: COMPLETA_VELHA }, conferir: { situacao: 'sem_upload', divergentes: [] } })
    const r = await c.run()
    expect(r.saude).toEqual({ parada: true })
  })
})
