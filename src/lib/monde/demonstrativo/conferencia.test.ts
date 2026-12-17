import { describe, it, expect, vi, beforeEach } from 'vitest'

// Como `conferencia-sombra.test.ts`: as camadas de alarme/e-mail (server-only, admin client) são neutralizadas; os alarmes
// são INJETADOS. RPCs mockadas por um db falso.
vi.mock('server-only', () => ({}))
vi.mock('@/lib/supabase/admin', () => ({ getAdminClient: () => { throw new Error('admin real não deve ser chamado') } }))
vi.mock('@/lib/email/alarme-ingestao', () => ({ enviarAlarmeIngestao: vi.fn() }))

import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { templateAlarmeIngestao, type AlarmeIngestao } from '@/lib/email/template'
import { executarConferenciaDemonstrativo, lerAnoFechado, lerConferenciaDemonstrativo, lerPromocoes } from './conferencia'

beforeEach(() => { vi.spyOn(console, 'error').mockImplementation(() => {}) })

/** Corpo do e-mail real (modo não-teste) de um alarme já decidido. */
const htmlDe = (a: unknown): string => templateAlarmeIngestao(a as AlarmeIngestao, { teste: false, link: null }).html

const MANHA = new Date('2026-12-17T13:00:00Z')    // 10:00 em SP, 17/12
const MADRUGADA = new Date('2026-12-17T08:00:00Z') // 05:00 em SP
const HOJE = '2026-12-17'
const SEGREDO = 'DESCRICAO-SECRETA'

const regOk = (agora = '2026-12-17T13:00:00Z', ultima: string | null = '2026-12-17T12:44:00Z') => ({ agora, ultima_completa_em: ultima })
function item(classe: string, over: Record<string, unknown> = {}) {
  return {
    chave: `2026-11|Receitas da venda|${SEGREDO}`, grao: 'dem_linha_mes', mes: '2026-11', classe, lista_nominal: classe === 'lista_nominal',
    valor_upload: 100, valor_sombra: 90, diferenca: -10, ...over,
  }
}
function envelope(divergentes: unknown[] = [], over: Record<string, unknown> = {}) {
  return { situacao: 'ok', contagens: { regeneracao_id: 5 }, divergentes, truncado: false, regeneracao: regOk(), ...over }
}

interface Cfg {
  controle?: Record<string, string>
  promocoes?: unknown
  conferir?: unknown
  anoFechado?: unknown
  gravarRet?: unknown
}
function criar(cfg: Cfg = {}) {
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const ctl = new Map(Object.entries(cfg.controle ?? {}))
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      switch (fn) {
        case 'monde_ingest_control_get': return { data: ctl.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ingest_control_set': ctl.set(String(args.p_chave), String(args.p_valor)); return { data: null, error: null }
        case 'monde_dem_promocoes_desde': return { data: cfg.promocoes ?? [], error: null }
        case 'monde_sb_conferir_demonstrativo':
          return cfg.conferir === 'ERRO' ? { data: null, error: { message: 'timeout' } } : { data: cfg.conferir ?? envelope(), error: null }
        case 'monde_sb_conferencia_gravar': {
          if (cfg.gravarRet !== undefined) return { data: cfg.gravarRet, error: null }
          const r = args.p_resultado as { divergentes: { classe: string }[] }
          const reais = r.divergentes.filter((d) => d.classe === 'real').length
          return { data: { base: args.p_base, reais, reais_novos: reais }, error: null }
        }
        case 'monde_sb_dem_ano_fechado': return { data: cfg.anoFechado ?? { situacao: 'upload' }, error: null }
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
  const onLog = vi.fn()
  const run = (agora = MANHA) => executarConferenciaDemonstrativo({ db, onLog, agora, alarme: alarme as unknown as DependenciasAlarme })
  const todas = (fn: string) => chamadas.filter((c) => c.fn === fn)
  const chavesAbertas = () => alarme.abrirIncidente.mock.calls.map((c) => c[1])
  return { db, chamadas, ctl, alarme, onLog, run, todas, chavesAbertas }
}

describe('leitura dos retornos — ilegível nunca vira zero', () => {
  it('lerConferenciaDemonstrativo', () => {
    expect(lerConferenciaDemonstrativo(envelope([item('real')]))).toMatchObject({ situacao: 'ok', truncado: false })
    expect(lerConferenciaDemonstrativo({ situacao: 'sem_sombra', regeneracao: regOk(undefined, null) })).toMatchObject({ situacao: 'sem_sombra' })
    expect(lerConferenciaDemonstrativo(null)).toBeNull()
    expect(lerConferenciaDemonstrativo({ situacao: 'ok' })).toBeNull()
    expect(lerConferenciaDemonstrativo(envelope([item('inventada')]))).toBeNull()
    expect(lerConferenciaDemonstrativo(envelope([], { truncado: 'sim' }))).toBeNull()
  })
  it('lerAnoFechado / lerPromocoes', () => {
    expect(lerAnoFechado({ situacao: 'upload' })).toEqual({ situacao: 'upload', alterados: [] })
    expect(lerAnoFechado({ situacao: 'ok' })).toBeNull()
    expect(lerAnoFechado({ situacao: 'ok', alterados: [{ ano: 2024, antes: { linhas: 1 }, depois: { linhas: 2, centavos: 3 } }] })).toBeNull()
    expect(lerPromocoes([{ id: 9, pares_novos: 1 }, { id: 3, pares_novos: 2 }])).toEqual([{ id: 3, paresNovos: 2 }, { id: 9, paresNovos: 1 }])
    expect(lerPromocoes({ nao: 'lista' })).toBeNull()
  })
})

describe('bandeja de pares novos (D5) — toda hora', () => {
  it('dispara um alarme par_novo_bandeja por promoção e avança o cursor', async () => {
    const c = criar({ controle: { dem_par_novo_ultimo_id: '10' }, promocoes: [{ id: 12, promovida_em: 'x', pares_novos: 3 }, { id: 14, promovida_em: 'y', pares_novos: 1 }] })
    const r = await c.run(MADRUGADA)
    expect(c.todas('monde_dem_promocoes_desde')[0].args).toEqual({ p_id: 10 })
    expect(r.bandeja).toEqual({ promocoes: 2, alarmes: 2 })
    expect(c.chavesAbertas()).toEqual(['demonstrativo-competencia:api:12', 'demonstrativo-competencia:api:14'])
    const alarme = c.alarme.abrirIncidente.mock.calls[0][2] as { tipo: string; cargaId: string; paresNovos: number }
    expect(alarme).toEqual({ tipo: 'par_novo_bandeja', cargaId: 'API Monde · promoção 12', paresNovos: 3 })
    // evento: resolve logo em seguida (fato passado); o texto é o do upload, com a carga da API
    expect(c.alarme.resolverIncidente).toHaveBeenCalledWith('par_novo_bandeja', 'demonstrativo-competencia:api:12')
    expect(comoAlarmeIngestao('par_novo_bandeja', alarme)).not.toBeNull()
    expect(htmlDe(alarme)).toContain('API Monde')
    expect(c.ctl.get('dem_par_novo_ultimo_id')).toBe('14')
    expect(r.erros).toEqual([])
  })
  it('promoção sem par novo não alarma; cursor ausente começa em 0', async () => {
    const c = criar({ promocoes: [{ id: 5, promovida_em: 'x', pares_novos: 0 }] })
    const r = await c.run(MADRUGADA)
    expect(c.todas('monde_dem_promocoes_desde')[0].args).toEqual({ p_id: 0 })
    expect(r.bandeja.alarmes).toBe(0)
    expect(c.alarme.abrirIncidente).not.toHaveBeenCalled()
    expect(c.ctl.has('dem_par_novo_ultimo_id')).toBe(false)
  })
  it('incidente que não abre: cursor NÃO avança e o erro é reportado', async () => {
    const c = criar({ controle: { dem_par_novo_ultimo_id: '10' }, promocoes: [{ id: 12, promovida_em: 'x', pares_novos: 3 }] })
    c.alarme.abrirIncidente.mockResolvedValueOnce(null)
    const r = await c.run(MADRUGADA)
    expect(c.ctl.get('dem_par_novo_ultimo_id')).toBe('10')
    expect(r.erros.length).toBe(1)
  })
  it('e-mail que falha não impede o avanço do cursor (o vigia reenvia pelo incidente)', async () => {
    const c = criar({ promocoes: [{ id: 12, promovida_em: 'x', pares_novos: 3 }] })
    c.alarme.enviarAlarmeIngestao.mockResolvedValueOnce({ ok: false, erro: 'smtp' } as never)
    await c.run(MADRUGADA)
    expect(c.alarme.marcarNotificado).not.toHaveBeenCalled()
    expect(c.alarme.resolverIncidente).toHaveBeenCalledTimes(1)
    expect(c.ctl.get('dem_par_novo_ultimo_id')).toBe('12')
  })
})

describe('conferência diária — 1×/dia, a partir das 07h SP', () => {
  it('antes das 07h SP não confere', async () => {
    const c = criar()
    const r = await c.run(MADRUGADA)
    expect(c.todas('monde_sb_conferir_demonstrativo')).toHaveLength(0)
    expect(r.conferencia).toBeUndefined()
    expect(c.ctl.has('dem_conferencia_dia')).toBe(false)
  })
  it('confere, grava o dia e NÃO repete no mesmo dia', async () => {
    const c = criar()
    const r1 = await c.run()
    expect(c.todas('monde_sb_conferir_demonstrativo')).toHaveLength(1)
    expect(c.todas('monde_sb_conferencia_gravar')[0].args.p_base).toBe('demonstrativo')
    expect(r1.conferencia).toMatchObject({ situacao: 'ok', alarme: 'resolvido' })
    expect(c.ctl.get('dem_conferencia_dia')).toBe(HOJE)
    await c.run()
    expect(c.todas('monde_sb_conferir_demonstrativo')).toHaveLength(1)
    // dia seguinte confere de novo
    await c.run(new Date('2026-12-18T13:00:00Z'))
    expect(c.todas('monde_sb_conferir_demonstrativo')).toHaveLength(2)
  })
  it('o que vai à RPC de gravação é o resultado do banco, sem a chave `regeneracao`', async () => {
    const c = criar({ conferir: envelope([item('real')]) })
    await c.run()
    const enviado = c.todas('monde_sb_conferencia_gravar')[0].args.p_resultado as Record<string, unknown>
    expect(enviado.regeneracao).toBeUndefined()
    expect(enviado.divergentes).toHaveLength(1)
  })
  it('real abre `divergencia:demonstrativo`; a amostra não leva a descrição da linha', async () => {
    const c = criar({ conferir: envelope([item('real'), item('em_transito'), item('lista_nominal')]) })
    const r = await c.run()
    expect(c.chavesAbertas()).toContain('divergencia:demonstrativo')
    const [, , a] = c.alarme.abrirIncidente.mock.calls.find((x) => x[1] === 'divergencia:demonstrativo') as [string, string, { reais: number; emTransito: number; semProva: number; alvo: string; amostra: string[] }]
    expect(a).toMatchObject({ tipo: 'sombra_api', motivo: 'divergencia', alvo: 'demonstrativo', reais: 1, emTransito: 1, semProva: 0 })
    expect(a.amostra).toEqual(['2026-11 · Receitas da venda · 100,00 × 90,00'])
    expect(JSON.stringify(a)).not.toContain(SEGREDO)
    expect(r.conferencia).toMatchObject({ alarme: 'aberto', gravacao: { reais: 1 } })
    expect(c.ctl.get('dem_conferencia_dia')).toBe(HOJE)
    const html = htmlDe(a)
    expect(html).toContain('Demonstrativo (competência)')
    expect(html).not.toContain(SEGREDO)
  })
  it('limpa e completa resolve; truncada sem real não resolve (mas o dia é marcado)', async () => {
    const limpa = criar()
    await limpa.run()
    expect(limpa.alarme.resolverIncidente).toHaveBeenCalledWith('sombra_api', 'divergencia:demonstrativo')
    const trunc = criar({ conferir: envelope([], { truncado: true }) })
    const r = await trunc.run()
    expect(trunc.alarme.resolverIncidente.mock.calls.map((x) => x[1])).not.toContain('divergencia:demonstrativo')
    expect(r.conferencia?.alarme).toBe('nenhum')
    expect(trunc.ctl.get('dem_conferencia_dia')).toBe(HOJE)
  })
  it('alarme que não aplica: o dia NÃO é marcado (a próxima hora refaz)', async () => {
    const c = criar({ conferir: envelope([item('real')]) })
    c.alarme.abrirIncidente.mockResolvedValue(null)
    const r = await c.run()
    expect(r.conferencia?.alarme).toBe('falhou')
    expect(c.ctl.has('dem_conferencia_dia')).toBe(false)
    expect(r.erros.length).toBeGreaterThan(0)
  })
  it('sem sombra: não grava a conferência, não marca o dia e abre a parada (nunca regenerou)', async () => {
    const c = criar({ conferir: { situacao: 'sem_sombra', regeneracao: regOk(undefined, null) } })
    const r = await c.run()
    expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
    expect(c.ctl.has('dem_conferencia_dia')).toBe(false)
    expect(r.saude).toEqual({ parada: true })
    const [, , a] = c.alarme.abrirIncidente.mock.calls.find((x) => x[1] === 'parada:demonstrativo') as [string, string, Record<string, unknown>]
    expect(a).toMatchObject({ motivo: 'parada', alvo: 'demonstrativo', horasSemRegenerar: null, ultimaRegeneracaoEm: null })
    expect(comoAlarmeIngestao('sombra_api', a)).not.toBeNull()
    expect(htmlDe(a)).toContain('Sombra do Demonstrativo')
  })
  it('pulado (lock ocupado / upload em curso): situação válida — sem erro, sem gravar, sem marcar o dia, saúde pela regeneração', async () => {
    for (const motivo of ['lock_ocupado', 'upload_em_curso']) {
      const c = criar({ conferir: { situacao: 'pulado', motivo, regeneracao: regOk() } })
      const r = await c.run()
      expect(r.erros).toEqual([])
      expect(r.conferencia).toEqual({ situacao: 'pulado', motivo, gravacao: null, alarme: 'nenhum' })
      expect(c.todas('monde_sb_conferencia_gravar')).toHaveLength(0)
      expect(c.ctl.has('dem_conferencia_dia')).toBe(false)
      expect(r.saude).toEqual({ parada: false })
    }
  })
  it('lerConferenciaDemonstrativo: pulado lê motivo da lista fechada (outro texto vira null) e a regeneração', () => {
    expect(lerConferenciaDemonstrativo({ situacao: 'pulado', motivo: 'lock_ocupado', regeneracao: regOk() }))
      .toMatchObject({ situacao: 'pulado', motivo: 'lock_ocupado', regeneracao: { ultimaCompletaEm: expect.any(Number) } })
    expect(lerConferenciaDemonstrativo({ situacao: 'pulado', motivo: 'qualquer coisa' })).toEqual({ situacao: 'pulado', motivo: null, regeneracao: null })
  })
  it('regeneração completa velha (> 28 h) abre a parada; recente resolve', async () => {
    const velha = criar({ conferir: envelope([], { regeneracao: regOk('2026-12-17T13:00:00Z', '2026-12-16T00:00:00Z') }) })
    const r = await velha.run()
    expect(r.saude).toEqual({ parada: true })
    const [, , a] = velha.alarme.abrirIncidente.mock.calls.find((x) => x[1] === 'parada:demonstrativo') as [string, string, { horasSemRegenerar: number }]
    expect(a.horasSemRegenerar).toBe(37)
    const nova = criar()
    const r2 = await nova.run()
    expect(r2.saude).toEqual({ parada: false })
    expect(nova.alarme.resolverIncidente).toHaveBeenCalledWith('sombra_api', 'parada:demonstrativo')
  })
})

describe('D6 — ano fechado alterado (chave em api)', () => {
  it('um alarme por ano alterado, chave por dia SP', async () => {
    const c = criar({
      anoFechado: {
        situacao: 'ok',
        alterados: [
          { ano: 2024, antes: { linhas: 100, centavos: 5000 }, depois: { linhas: 101, centavos: 5100 } },
          { ano: 2025, antes: { linhas: 200, centavos: 9000 }, depois: { linhas: 200, centavos: 9100 } },
        ],
      },
    })
    const r = await c.run()
    const chaves = c.chavesAbertas().filter((k) => k.startsWith('demonstrativo-competencia:20'))
    expect(chaves).toEqual(['demonstrativo-competencia:2024:api:2026-12-17', 'demonstrativo-competencia:2025:api:2026-12-17'])
    const a = c.alarme.abrirIncidente.mock.calls.find((x) => x[1] === chaves[0])?.[2] as Record<string, unknown>
    expect(a).toMatchObject({ tipo: 'ano_fechado_alterado', base: 'demonstrativo-competencia', ano: 2024, linhasAntes: 100, linhasDepois: 101, centavosAntes: 5000, centavosDepois: 5100 })
    expect(comoAlarmeIngestao('ano_fechado_alterado', a)).not.toBeNull()
    expect(r.ano_fechado).toEqual({ situacao: 'ok', alterados: 2, alarmes: 2 })
  })
  it('com a chave em upload não alarma', async () => {
    const c = criar()
    const r = await c.run()
    expect(r.ano_fechado).toEqual({ situacao: 'upload', alterados: 0, alarmes: 0 })
    expect(c.chavesAbertas().some((k) => k.startsWith('demonstrativo-competencia:20'))).toBe(false)
  })
})

describe('nunca lança', () => {
  it('erro de RPC vai para `erros`; o dia não é marcado', async () => {
    const c = criar({ conferir: 'ERRO' })
    const r = await c.run()
    expect(r.erros.length).toBeGreaterThan(0)
    expect(r.erros.join(' ')).not.toContain(SEGREDO)
    expect(c.ctl.has('dem_conferencia_dia')).toBe(false)
  })
  it('db que lança em tudo ainda devolve o resumo', async () => {
    const db: MondeDb = { rpc: async () => { throw new Error('queda') } }
    const r = await executarConferenciaDemonstrativo({ db, agora: MANHA })
    expect(r.erros.length).toBeGreaterThan(0)
    expect(r.bandeja).toEqual({ promocoes: 0, alarmes: 0 })
  })
})
