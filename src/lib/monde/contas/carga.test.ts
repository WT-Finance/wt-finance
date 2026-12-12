import { describe, it, expect, vi } from 'vitest'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'

// carga.ts importa `client` (server-only) — mock vazio, como em client.test.ts.
vi.mock('server-only', () => ({}))

import { OrcamentoEsgotado, ErroMonde, ErroTransitorio, ErroFormato, type ClienteMonde, type FiltroContas } from '../client'
import type { MondeDb } from '../ingest'
import {
  executarCargaContas, CT_CATEGORIAS_DIA, CT_DESCOBERTA_FECHADA, CT_MOV_HOJE_EM, CT_PEDIDO_MOVIMENTOS,
  CT_PEDIDO_MOVIMENTOS_PROX, CT_PEDIDO_ABERTAS, CT_VARREDURA_INICIO, CT_VARREDURA_ABERTA, CT_HISTORICO, CT_PODA_DIA,
  TETO_PAGINAS_VARREDURA, TETO_PAGINAS_DIA, CT_HISTORICO_CONCLUIDO_EM, CT_DESCOBERTA_DIAS, FILA_FORMATO_CONSECUTIVOS_MAX, RESERVA_RELEITURA_DIA_MS, lerDetalhesDeContas, buscarContasPorNumero,
  REFERENCIAS_MAX, REFERENCIAS_MARGEM_MS, RESERVA_PARA_FILA_MS, SOLTOS_LOTE, HISTORICO_INICIO_MES,
  CT_NOMES_DIA, CT_NOMES_FALHA_EM, PESSOAS_MAX, MOVIMENTOS_SOMBRA_MAX, RESERVA_SOMBRA_MS, VENDAS_AUSENTES_MAX,
  executarCargaContasAnterior, CT_ANTERIOR,
  type ResumoCargaContas,
} from './carga'

// 04/12/2026 14:30:00 em Brasília (17:30:00Z).
const AGORA = new Date('2026-12-04T17:30:00Z')
const agora = () => AGORA
const HOJE = '2026-12-04'

/** Estado em que NADA além da fila está devido — cada teste liga o passo que quer exercitar. */
const BASE: Record<string, string> = {
  [CT_CATEGORIAS_DIA]: HOJE,
  [CT_DESCOBERTA_FECHADA]: '2026-12-03',
  [CT_MOV_HOJE_EM]: AGORA.toISOString(),
  [CT_VARREDURA_INICIO]: AGORA.toISOString(),
  [CT_VARREDURA_ABERTA]: '',
  [CT_HISTORICO]: 'concluido',
  [CT_PODA_DIA]: HOJE,
  [CT_NOMES_DIA]: HOJE,
}
const sem = (...chaves: string[]) => Object.fromEntries(Object.entries(BASE).filter(([k]) => !chaves.includes(k)))

const uid = (n: number) => `00000000-0000-4000-8000-${n.toString(16).padStart(12, '0')}`

type Pagina = { data: unknown[]; pagination: { has_next_page: boolean; next_cursor: string | null } }
const pag = (data: unknown[], proximo: string | null = null): Pagina => ({ data, pagination: { has_next_page: proximo !== null, next_cursor: proximo } })

const contaApi = (n: number, extra: Record<string, unknown> = {}) => ({
  id: uid(n), number: `${n}`, transaction_kind: 'debit', kind: 'normal', currency: 'BRL', amount: 10, final_amount: 10,
  issue_date: '2026-12-04', due_date: '2026-12-10', settlement_date: null, created_at: '2026-12-04T10:00:00',
  canceled: false, checked: false, invoice_closed: false, system_generated: false, description: 'x', ...extra,
})
const movApi = (n: number, data = HOJE) => ({ id: uid(n), date: data, amount: -10, transaction_kind: 'debit', description: 'x' })
const detalheApi = (id: string) => ({ id, transaction_kind: 'debit', kind: 'normal' })

function erroBanco(mensagem: string, code: string): Error {
  return Object.assign(new Error(mensagem), { code })
}

type Handler = (args: Record<string, unknown>) => unknown
interface FilaItem { conta_id: string; prioridade: number; tentativas: number }

function criarDb(inicial: Record<string, string> = BASE, handlers: Record<string, Handler> = {}, fila: FilaItem[] = []) {
  const ctl = new Map(Object.entries(inicial))
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const tentativas = new Map<string, number>()
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      if (handlers[fn]) {
        const r = handlers[fn](args)
        if (r instanceof Error) return { data: null, error: { message: r.message, code: (r as Error & { code?: string }).code } }
        return { data: r, error: null }
      }
      switch (fn) {
        case 'monde_ingest_control_get': return { data: ctl.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ct_controle_gravar':
          for (const i of args.p_itens as { chave: string; valor: string }[]) ctl.set(i.chave, i.valor)
          return { data: (args.p_itens as unknown[]).length, error: null }
        case 'monde_ct_categorias_upsert': return { data: { total: 0 }, error: null }
        case 'monde_ct_contas_lista_upsert': return { data: { novas: 0, alteradas: 0, iguais: 0, enfileiradas: 0 }, error: null }
        case 'monde_ct_movimentacoes_upsert': return { data: { inseridas: 0, atualizadas: 0, excluidas: 0, dias: 0 }, error: null }
        case 'monde_ct_varredura_abrir': return { data: { id: 7, cursor: null, paginas: 0, iniciada_em: '2026-12-04T17:30:00+00:00', nova: true }, error: null }
        case 'monde_ct_varredura_avancar': return { data: null, error: null }
        case 'monde_ct_varredura_concluir': return { data: { sumidas: 0 }, error: null }
        case 'monde_ct_fila_proximos': return { data: fila.map((f) => ({ ...f, motivo: 'lista' })), error: null }
        case 'monde_ct_fila_falha': {
          const inicial = fila.find((f) => f.conta_id === args.p_conta_id)?.tentativas ?? 0
          const t = (tentativas.get(String(args.p_conta_id)) ?? inicial) + 1
          tentativas.set(String(args.p_conta_id), t)
          return { data: t, error: null }
        }
        case 'monde_ct_contas_detalhe_upsert': {
          const ids = [...(args.p_itens as { id: string }[]).map((i) => i.id), ...(args.p_excluidas as string[])]
          for (const id of ids) { const i = fila.findIndex((f) => f.conta_id === id); if (i >= 0) fila.splice(i, 1) }
          return { data: { atualizadas: 0, excluidas: 0 }, error: null }
        }
        case 'monde_ct_movimentos_sem_detalhe': return { data: [], error: null }
        case 'monde_ct_referencias_pendentes': return { data: { contas: [], movimentos: [], ausentes: { contas: 0, movimentos: 0 } }, error: null }
        case 'monde_ct_referencias_tentadas': return { data: (args.p_ids as unknown[]).length, error: null }
        case 'monde_ct_fila_enfileirar': return { data: (args.p_ids as unknown[]).length, error: null }
        case 'monde_ct_podar': return { data: {}, error: null }
        case 'monde_sb_nomes_upsert': return { data: { tipo: args.p_tipo, recebidos: (args.p_itens as unknown[]).length, inseridos: 0, atualizados: 0, inalterados: 0 }, error: null }
        case 'monde_sb_nomes_operacao_relatorio': return { data: { recebidos: 0, inseridos: 0, atualizados: 0, inalterados: 0 }, error: null }
        case 'monde_sb_pessoas_pendentes': return { data: { itens: [], pendentes: 0, travados: 0 }, error: null }
        case 'monde_sb_movimentos_pendentes': return { data: { itens: [], pendentes: 0, travados: 0 }, error: null }
        case 'monde_sb_vendas_ausentes_pendentes': return { data: { itens: [], pendentes: 0, travados: 0 }, error: null }
        case 'monde_sb_vendas_operacao_upsert': return { data: { recebidos: (args.p_itens as unknown[]).length, inseridos: 0, atualizados: 0, inalterados: 0 }, error: null }
        case 'monde_sb_pendencia_falha': return { data: (args.p_ids as unknown[]).length, error: null }
        default: return { data: null, error: { message: `rpc inesperada ${fn}` } }
      }
    },
  }
  const de = (fn: string) => chamadas.filter((c) => c.fn === fn)
  return { db, ctl, chamadas, de }
}

interface ClienteFalso {
  contas?: (filtro: FiltroContas, cursor: string | null) => Pagina | Error
  movs?: (de: string, ate: string, cursor: string | null) => Pagina | Error
  categorias?: (cursor: string | null) => Pagina | Error
  detalheConta?: (id: string) => Record<string, unknown> | null | Error
  detalheMov?: (id: string) => Record<string, unknown> | null | Error
  detalheVenda?: (id: string) => { detalhe: Record<string, unknown>; raw: unknown } | Error
  contasBancarias?: (cursor: string | null) => Pagina | Error
  centrosCusto?: (cursor: string | null) => Pagina | Error
  resta?: () => number
}
function criarCliente(f: ClienteFalso = {}) {
  const dec = <A extends unknown[], R>(fn: ((...a: A) => R | Error) | undefined, padrao: R) =>
    vi.fn(async (...a: A) => { const r = fn ? fn(...a) : padrao; if (r instanceof Error) throw r; return r })
  const listarContas = dec(f.contas, pag([]))
  const listarMovimentacoes = dec(f.movs, pag([]))
  const listarCategorias = dec(f.categorias, pag([]))
  const detalheConta = dec(f.detalheConta, null as Record<string, unknown> | null)
  const detalheMovimentacao = dec(f.detalheMov, null as Record<string, unknown> | null)
  const detalheVenda = dec(f.detalheVenda, { detalhe: {}, raw: {} } as { detalhe: Record<string, unknown>; raw: unknown })
  const listarContasBancarias = dec(f.contasBancarias, pag([]))
  const listarCentrosCusto = dec(f.centrosCusto, pag([]))
  const cliente = {
    listarContas, listarMovimentacoes, listarCategorias, detalheConta, detalheMovimentacao, detalheVenda, listarContasBancarias, listarCentrosCusto,
    restaMs: f.resta ?? (() => 120_000),
  } as unknown as ClienteMonde
  return { cliente, listarContas, listarMovimentacoes, listarCategorias, detalheConta, detalheMovimentacao, detalheVenda, listarContasBancarias, listarCentrosCusto }
}

const rodar = (db: MondeDb, cliente: ClienteMonde, extra: { historicoPaginas?: number } = {}): Promise<ResumoCargaContas> =>
  executarCargaContas({ db, cliente, agora, ...extra })

const fila = (...itens: [number, number?, number?][]): FilaItem[] =>
  itens.map(([n, prioridade = 0, tentativas = 0]) => ({ conta_id: uid(n), prioridade, tentativas }))

describe('f — fila de detalhes', () => {
  it('prioridade 0 SEMPRE antes da 1 (mesmo que o banco devolva fora de ordem); 5 filhos presentes; p_lido_antes_de = instante tomado antes do 1º GET', async () => {
    const t = criarDb(BASE, {}, fila([1, 1], [2, 0], [3, 1], [4, 0]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheConta.mock.calls.map((x) => x[0])).toEqual([uid(2), uid(4), uid(1), uid(3)])
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect(up[0].args.p_lido_antes_de).toBe(AGORA.toISOString())
    for (const item of up[0].args.p_itens as Record<string, unknown>[]) {
      for (const k of ['categorias', 'rateios', 'itens', 'cartao_itens', 'movimentos']) expect(Array.isArray(item[k]), k).toBe(true)
    }
    expect(r.detalhes).toBe(4)
    expect(r.erros).toEqual([])
  })

  it('404 ⇒ conta vai em p_excluidas (não em p_itens)', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({ detalheConta: () => null })
    const r = await rodar(t.db, c.cliente)
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect(up[0].args.p_itens).toEqual([])
    expect(up[0].args.p_excluidas).toEqual([uid(1)])
    expect(r.excluidas).toBe(1)
  })

  it('falha de UMA conta ⇒ fila_falha com o CÓDIGO (sem conteúdo) e o tick segue com as outras', async () => {
    const t = criarDb(BASE, {}, fila([1], [2], [3]))
    const c = criarCliente({
      detalheConta: (id) => id === uid(1) ? { ...detalheApi(id), transaction_kind: 'NOME-SECRETO' }
        : id === uid(2) ? new ErroMonde(500, 'bill') : detalheApi(id),
    })
    const r = await rodar(t.db, c.cliente)
    const falhas = t.de('monde_ct_fila_falha').map((x) => [x.args.p_conta_id, x.args.p_erro])
    expect(falhas).toEqual([[uid(1), 'NATUREZA_INVALIDA'], [uid(2), 'HTTP 500']])
    const gravados = (t.de('monde_ct_contas_detalhe_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)
    expect(gravados).toEqual([uid(3)])
    expect(r.fila.falhas).toBe(2)
    expect(r.erros).toHaveLength(2)
    expect(JSON.stringify(r)).not.toContain('NOME-SECRETO')
  })

  it('o que já foi tentado no tick não volta (fila_proximos não tira da fila): conta ruim é chamada UMA vez e o laço termina', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({ detalheConta: () => new ErroMonde(500, 'bill') })
    await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(1)
  })

  it('conta travada (≥5 falhas) não gera novo erro e só 10 são re-tentadas por tick', async () => {
    const itens: [number, number, number][] = Array.from({ length: 12 }, (_, i) => [i + 1, 0, 5])
    const t = criarDb(BASE, {}, fila(...itens))
    const c = criarCliente({ detalheConta: () => new ErroMonde(500, 'bill') })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(10)
    expect(r.fila.travadas).toBe(2)
    expect(r.erros).toEqual([]) // já foram reportadas 5 vezes
  })

  it('lote recusado pela validação (22023) ⇒ regrava item a item; só o que falha SOZINHO vai para fila_falha', async () => {
    const ruim = uid(2)
    const t = criarDb(BASE, {
      monde_ct_contas_detalhe_upsert: (a) => (a.p_itens as { id: string }[]).some((i) => i.id === ruim)
        ? erroBanco('CHAVE_DESCONHECIDA: p_itens posicao 2 traz a chave "x", que nao e permitida', '22023') : { atualizadas: 1, excluidas: 0 },
    }, fila([1], [2], [3]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up.map((x) => (x.args.p_itens as { id: string }[]).map((i) => i.id))).toEqual([[uid(1), uid(2), uid(3)], [uid(1)], [uid(2)], [uid(3)]])
    expect(t.de('monde_ct_fila_falha').map((x) => [x.args.p_conta_id, x.args.p_erro])).toEqual([[ruim, 'CHAVE_DESCONHECIDA']])
    expect(r.detalhes).toBe(2)
  })

  it('22023 que NÃO é do item (LEITURA_NO_FUTURO) não vira fila_falha de ninguém', async () => {
    const t = criarDb(BASE, {
      monde_ct_contas_detalhe_upsert: () => erroBanco('LEITURA_NO_FUTURO: p_lido_antes_de adiante do relogio do banco', '22023'),
    }, fila([1], [2]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
    expect(t.de('monde_ct_contas_detalhe_upsert')).toHaveLength(1)
    expect(r.erros.join(' ')).toContain('LEITURA_NO_FUTURO')
  })

  it('OrcamentoEsgotado NÃO é erro: grava o lote já baixado antes de sair', async () => {
    const t = criarDb(BASE, {}, fila([1], [2], [3]))
    let n = 0
    const c = criarCliente({ detalheConta: (id) => (++n === 3 ? new OrcamentoEsgotado() : detalheApi(id)) })
    const r = await rodar(t.db, c.cliente)
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect((up[0].args.p_itens as unknown[]).length).toBe(2)
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
    expect(r.detalhes).toBe(2)
  })

  it('ErroTransitorio para o tick sem culpar a conta (nada de fila_falha) e grava o que já veio', async () => {
    const t = criarDb(BASE, {}, fila([1], [2]))
    let n = 0
    const c = criarCliente({ detalheConta: (id) => (++n === 2 ? new ErroTransitorio(503, 'bill') : detalheApi(id)) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
    expect(t.de('monde_ct_contas_detalhe_upsert')).toHaveLength(1)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toContain('API')
  })

  it('credencial recusada (403) para a fila inteira em vez de marcar cada conta como falha', async () => {
    const t = criarDb(BASE, {}, fila([1], [2]))
    const c = criarCliente({ detalheConta: () => new ErroMonde(403, 'bill') })
    await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(1)
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
  })

  it('sem orçamento (restaMs ≤ reserva) não pede a API nem a fila', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id), resta: () => 100 })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheConta).not.toHaveBeenCalled()
    expect(r.orcamento_esgotado).toBe(true)
  })
})

describe('b — descoberta', () => {
  it('lê liquidadas (settlement_date) e emitidas (issue_date, 4 status) de hoje; NÃO fecha hoje (só ontem), motivo descoberta/prioridade 0', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({ contas: (f) => pag(f.dateField === 'settlement_date' ? [contaApi(1)] : [contaApi(2)]) })
    // BASE tem fechada = ontem ⇒ de = hoje; precisa estar "devida" sem alterar o resto
    const r = await rodar(t.db, c.cliente)
    const filtros = c.listarContas.mock.calls.map((x) => x[0])
    expect(filtros).toEqual([
      { status: ['settled'], dateField: 'settlement_date', dateFrom: HOJE, dateTo: HOJE },
      { status: ['open', 'overdue', 'settled', 'canceled'], dateField: 'issue_date', dateFrom: HOJE, dateTo: HOJE },
    ])
    const ups = t.de('monde_ct_contas_lista_upsert')
    expect(ups).toHaveLength(2)
    for (const u of ups) {
      expect(u.args.p_motivo).toBe('descoberta')
      expect(u.args.p_prioridade).toBe(0)
      expect(u.args.p_varredura_id).toBeNull()
      expect((u.args.p_itens as { hash_lista: string }[])[0].hash_lista).toMatch(/^[0-9a-f]{64}$/)
    }
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-12-03') // ontem — hoje só fecha no tick de amanhã
    expect(r.descoberta.completa).toBe(true)
  })

  it('recupera atraso desde o último dia fechado e fecha até ontem', async () => {
    const t = criarDb({ ...BASE, [CT_DESCOBERTA_FECHADA]: '2026-12-01' })
    const c = criarCliente()
    await rodar(t.db, c.cliente)
    expect(c.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2026-12-02', dateTo: HOJE })
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-12-03')
  })

  it('atraso grande vai em fatias de 7 dias e fecha só até o fim da fatia', async () => {
    const t = criarDb({ ...BASE, [CT_DESCOBERTA_FECHADA]: '2026-11-01' })
    const c = criarCliente()
    await rodar(t.db, c.cliente)
    expect(c.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2026-11-02', dateTo: '2026-11-08' })
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-11-08')
  })

  it('sem estado: olha ontem e hoje', async () => {
    const t = criarDb(sem(CT_DESCOBERTA_FECHADA))
    const c = criarCliente()
    await rodar(t.db, c.cliente)
    expect(c.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2026-12-03', dateTo: HOJE })
  })

  it('lê todas as páginas; estourou o teto ⇒ erro e o dia NÃO é fechado', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({ contas: () => pag([contaApi(1)], 'sempre') })
    const r = await rodar(t.db, c.cliente)
    expect(c.listarContas).toHaveBeenCalledTimes(40)
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-12-03')
    expect(r.descoberta.completa).toBe(false)
    expect(r.erros.some((e) => e.startsWith('descoberta'))).toBe(true)
  })

  it('erro de conteúdo na descoberta não impede a fila de rodar', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({ contas: () => pag([{ id: 'nao-uuid' }]), detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.some((e) => e.startsWith('descoberta'))).toBe(true)
    expect(r.detalhes).toBe(1)
  })
})

describe('c — movimentos de hoje e pedido de releitura', () => {
  it('lê TODAS as páginas do dia e grava numa chamada só com p_dias_completos=[hoje]; carimba o instante', async () => {
    const t = criarDb(sem(CT_MOV_HOJE_EM))
    const c = criarCliente({ movs: (_d, _a, cur) => cur === null ? pag([movApi(1), movApi(2)], 'p2') : pag([movApi(3)]) })
    const r = await rodar(t.db, c.cliente)
    const ups = t.de('monde_ct_movimentacoes_upsert')
    expect(ups).toHaveLength(1)
    expect((ups[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(1), uid(2), uid(3)])
    expect(ups[0].args.p_dias_completos).toEqual([HOJE])
    expect(t.ctl.get(CT_MOV_HOJE_EM)).toBe(AGORA.toISOString())
    expect(r.paginas_lista).toBe(4) // 2 páginas de movimentos + 2 da descoberta (listas vazias)
  })

  it('no máximo 1×/h: lido há 10 min ⇒ não lê', async () => {
    const t = criarDb({ ...BASE, [CT_MOV_HOJE_EM]: new Date(AGORA.getTime() - 10 * 60_000).toISOString() })
    const c = criarCliente()
    await rodar(t.db, c.cliente)
    expect(c.listarMovimentacoes).not.toHaveBeenCalled()
  })

  it('dia que não termina (teto de páginas) ou interrompido no meio NÃO grava dia completo', async () => {
    const t1 = criarDb(sem(CT_MOV_HOJE_EM))
    const c1 = criarCliente({ movs: () => pag([movApi(1)], 'sempre') })
    const r1 = await rodar(t1.db, c1.cliente)
    expect(c1.listarMovimentacoes).toHaveBeenCalledTimes(TETO_PAGINAS_DIA)
    expect(t1.de('monde_ct_movimentacoes_upsert')).toHaveLength(0)
    expect(t1.ctl.get(CT_MOV_HOJE_EM)).toBeUndefined()
    expect(r1.erros.some((e) => e.startsWith('movimentos de hoje'))).toBe(true)

    const t2 = criarDb(sem(CT_MOV_HOJE_EM))
    const c2 = criarCliente({ movs: (_d, _a, cur) => (cur === null ? pag([movApi(1)], 'p2') : new OrcamentoEsgotado()) })
    const r2 = await rodar(t2.db, c2.cliente)
    expect(t2.de('monde_ct_movimentacoes_upsert')).toHaveLength(0)
    expect(r2.orcamento_esgotado).toBe(true)
    expect(r2.erros).toEqual([])
  })

  it('movimento com data fora do dia (filtro ignorado pela API) aborta ANTES de gravar com p_dias_completos', async () => {
    const t = criarDb(sem(CT_MOV_HOJE_EM))
    const c = criarCliente({ movs: () => pag([movApi(1, '2026-12-03')]) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(0)
    expect(r.erros.join(' ')).toContain('DATA_FORA_DO_DIA')
  })

  it('pedido: dia a dia, cada dia inteiro com p_dias_completos=[dia]; ao terminar limpa o pedido', async () => {
    const t = criarDb({ ...BASE, [CT_PEDIDO_MOVIMENTOS]: JSON.stringify({ de: '2026-11-01', ate: '2026-11-03' }) })
    const c = criarCliente({ movs: (de) => pag([movApi(Number(de.slice(-2)), de)]) })
    const r = await rodar(t.db, c.cliente)
    const ups = t.de('monde_ct_movimentacoes_upsert').filter((u) => (u.args.p_dias_completos as string[])[0] !== HOJE)
    expect(ups.map((u) => u.args.p_dias_completos)).toEqual([['2026-11-01'], ['2026-11-02'], ['2026-11-03']])
    for (const u of ups) expect(u.args.p_itens).toHaveLength(1)
    expect(t.ctl.get(CT_PEDIDO_MOVIMENTOS)).toBe('')
    expect(t.ctl.get(CT_PEDIDO_MOVIMENTOS_PROX)).toBe('')
    expect(r.pedido_movimentos).toEqual({ dias: 3, concluido: true })
  })

  it('pedido é retomável entre ticks (progresso amarrado ao {de, ate})', async () => {
    const pedido = JSON.stringify({ de: '2026-11-01', ate: '2026-11-03' })
    const t1 = criarDb({ ...BASE, [CT_PEDIDO_MOVIMENTOS]: pedido })
    const c1 = criarCliente({ movs: (de) => (de === '2026-11-02' ? new OrcamentoEsgotado() : pag([movApi(1, de)])) })
    const r1 = await rodar(t1.db, c1.cliente)
    expect(r1.orcamento_esgotado).toBe(true)
    expect(JSON.parse(t1.ctl.get(CT_PEDIDO_MOVIMENTOS_PROX) ?? '{}')).toEqual({ de: '2026-11-01', ate: '2026-11-03', prox: '2026-11-02' })
    expect(t1.ctl.get(CT_PEDIDO_MOVIMENTOS)).toBe(pedido)

    const t2 = criarDb(Object.fromEntries(t1.ctl))
    const c2 = criarCliente({ movs: (de) => pag([movApi(1, de)]) })
    const r2 = await rodar(t2.db, c2.cliente)
    expect(c2.listarMovimentacoes.mock.calls.map((x) => x[0])).toEqual(['2026-11-02', '2026-11-03'])
    expect(r2.pedido_movimentos.concluido).toBe(true)

    // pedido NOVO (outro {de, ate}) ignora o progresso do anterior
    const t3 = criarDb({ ...BASE, [CT_PEDIDO_MOVIMENTOS]: JSON.stringify({ de: '2026-10-01', ate: '2026-10-01' }), [CT_PEDIDO_MOVIMENTOS_PROX]: JSON.stringify({ de: '2026-11-01', ate: '2026-11-03', prox: '2026-11-02' }) })
    const c3 = criarCliente({ movs: (de) => pag([movApi(1, de)]) })
    await rodar(t3.db, c3.cliente)
    expect(c3.listarMovimentacoes.mock.calls.map((x) => x[0])).toEqual(['2026-10-01'])
  })

  it('pedido inválido é ignorado COM erro (não gira calado)', async () => {
    const t = criarDb({ ...BASE, [CT_PEDIDO_MOVIMENTOS]: '{"de":"x"}' })
    const r = await rodar(t.db, criarCliente().cliente)
    expect(r.erros.join(' ')).toContain('pedido de movimentos')
  })
})

describe('d — varredura das abertas', () => {
  const VELHA = { ...BASE, [CT_VARREDURA_INICIO]: '2026-12-03T10:00:00.000Z' } // > 24 h antes de AGORA
  const abertas = (f: FiltroContas) => Array.isArray(f.status) && f.status.join() === 'open,overdue'

  it('não é devida: começou há < 24 h, sem pedido e sem varredura em curso', async () => {
    const t = criarDb(BASE)
    await rodar(t.db, criarCliente().cliente)
    expect(t.de('monde_ct_varredura_abrir')).toHaveLength(0)
  })

  it('devida quando a última começou há ≥ 24 h, quando há pedido posterior ao início e quando está em curso', async () => {
    const a = criarDb(VELHA)
    await rodar(a.db, criarCliente().cliente)
    expect(a.de('monde_ct_varredura_abrir')).toHaveLength(1)

    const b = criarDb({ ...BASE, [CT_PEDIDO_ABERTAS]: new Date(AGORA.getTime() + 1000).toISOString() })
    await rodar(b.db, criarCliente().cliente)
    expect(b.de('monde_ct_varredura_abrir')).toHaveLength(1)

    const antigo = criarDb({ ...BASE, [CT_PEDIDO_ABERTAS]: new Date(AGORA.getTime() - 60_000).toISOString() })
    await rodar(antigo.db, criarCliente().cliente)
    expect(antigo.de('monde_ct_varredura_abrir')).toHaveLength(0) // pedido anterior ao início da última: já atendido

    const c = criarDb({ ...BASE, [CT_VARREDURA_ABERTA]: '1' })
    await rodar(c.db, criarCliente().cliente)
    expect(c.de('monde_ct_varredura_abrir')).toHaveLength(1)
  })

  it('retoma do cursor salvo no banco, upsert com p_varredura_id/lista/0, e SÓ conclui na última página (que mantém o próprio cursor)', async () => {
    const t = criarDb(VELHA, {
      monde_ct_varredura_abrir: () => ({ id: 7, cursor: 'c5', paginas: 5, iniciada_em: '2026-12-04T10:00:00+00:00', nova: false }),
    })
    const c = criarCliente({
      contas: (f, cur) => (!abertas(f) ? pag([]) : cur === 'c5' ? pag([contaApi(1), contaApi(2)], 'c6') : pag([contaApi(3)])),
    })
    const r = await rodar(t.db, c.cliente)
    const chamadasAbertas = c.listarContas.mock.calls.filter((x) => abertas(x[0])).map((x) => x[1])
    expect(chamadasAbertas).toEqual(['c5', 'c6'])
    const ups = t.de('monde_ct_contas_lista_upsert').filter((u) => u.args.p_varredura_id === 7)
    expect(ups).toHaveLength(2)
    expect(ups[0].args.p_motivo).toBe('lista')
    expect(ups[0].args.p_prioridade).toBe(0)
    const av = t.de('monde_ct_varredura_avancar').map((x) => [x.args.p_cursor, x.args.p_paginas, x.args.p_contas])
    expect(av).toEqual([['c6', 1, 2], ['c6', 1, 1]])
    const ordem = t.chamadas.map((x) => x.fn)
    expect(ordem.indexOf('monde_ct_varredura_concluir')).toBeGreaterThan(ordem.lastIndexOf('monde_ct_varredura_avancar'))
    expect(t.de('monde_ct_varredura_concluir')).toHaveLength(1)
    expect(t.ctl.get(CT_VARREDURA_ABERTA)).toBe('')
    expect(t.ctl.get(CT_VARREDURA_INICIO)).toBe('2026-12-04T10:00:00+00:00')
    expect(r.varredura).toMatchObject({ ativa: true, paginas: 2, concluida: true, sumidas: 0 })
  })

  it('orçamento esgotado no meio: o cursor da última página gravada fica salvo, NÃO conclui e NÃO é erro', async () => {
    const t = criarDb(VELHA)
    const c = criarCliente({ contas: (f, cur) => (!abertas(f) ? pag([]) : cur === null ? pag([contaApi(1)], 'c1') : new OrcamentoEsgotado()) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_varredura_avancar').map((x) => x.args.p_cursor)).toEqual(['c1'])
    expect(t.de('monde_ct_varredura_concluir')).toHaveLength(0)
    expect(t.ctl.get(CT_VARREDURA_ABERTA)).toBe('1') // o tick seguinte continua
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.erros).toEqual([])
  })

  it(`teto de ${TETO_PAGINAS_VARREDURA} páginas por tick`, async () => {
    const t = criarDb(VELHA)
    const c = criarCliente({ contas: (f) => (abertas(f) ? pag([contaApi(1)], 'sempre') : pag([])) })
    const r = await rodar(t.db, c.cliente)
    expect(c.listarContas.mock.calls.filter((x) => abertas(x[0]))).toHaveLength(TETO_PAGINAS_VARREDURA)
    expect(t.de('monde_ct_varredura_concluir')).toHaveLength(0)
    expect(r.varredura.concluida).toBe(false)
  })

  it('concluída, o tick seguinte NÃO abre outra (o início fica registrado)', async () => {
    const t1 = criarDb(VELHA)
    await rodar(t1.db, criarCliente().cliente)
    expect(t1.de('monde_ct_varredura_concluir')).toHaveLength(1)
    const t2 = criarDb(Object.fromEntries(t1.ctl))
    await rodar(t2.db, criarCliente().cliente)
    expect(t2.de('monde_ct_varredura_abrir')).toHaveLength(0)
  })
})

describe('e — histórico desde 2024-01', () => {
  const SEM_HIST = sem(CT_HISTORICO)

  it('respeita o teto de páginas de LISTA, usa motivo historico/prioridade 1 e grava o cursor a cada página', async () => {
    const t = criarDb(SEM_HIST)
    const c = criarCliente({ contas: (f) => (f.dateField === 'settlement_date' && f.dateFrom === '2024-01-01' ? pag([contaApi(1)], 'cx') : pag([])) })
    const r = await rodar(t.db, c.cliente, { historicoPaginas: 3 })
    const hist = c.listarContas.mock.calls.filter((x) => x[0].dateFrom === '2024-01-01' && x[0].dateTo === '2024-01-31' && x[0].dateField === 'settlement_date')
    expect(hist).toHaveLength(3)
    expect(r.historico.paginas).toBe(3)
    const ups = t.de('monde_ct_contas_lista_upsert').filter((u) => u.args.p_motivo === 'historico')
    expect(ups).toHaveLength(3)
    for (const u of ups) expect(u.args.p_prioridade).toBe(1)
    expect(JSON.parse(t.ctl.get(CT_HISTORICO) ?? '{}')).toMatchObject({ mes: '2024-01', etapa: 'liquidadas', cursor: 'cx' })
  })

  it('historicoPaginas=0 não roda o histórico', async () => {
    const t = criarDb(SEM_HIST)
    const c = criarCliente()
    await rodar(t.db, c.cliente, { historicoPaginas: 0 })
    expect(c.listarContas.mock.calls.filter((x) => x[0].dateFrom === '2024-01-01')).toHaveLength(0)
    expect(t.ctl.has(CT_HISTORICO)).toBe(false)
  })

  it('etapas do mês em ordem: liquidadas → a receber (credit por due_date, 4 status) → movimentos', async () => {
    const t = criarDb(SEM_HIST)
    const c = criarCliente()
    await rodar(t.db, c.cliente, { historicoPaginas: 2 })
    const hist = c.listarContas.mock.calls.map((x) => x[0]).filter((f) => f.dateFrom === '2024-01-01')
    expect(hist).toEqual([
      { status: ['settled'], dateField: 'settlement_date', dateFrom: '2024-01-01', dateTo: '2024-01-31' },
      { transactionKind: 'credit', dateField: 'due_date', dateFrom: '2024-01-01', dateTo: '2024-01-31', status: ['open', 'overdue', 'settled', 'canceled'] },
    ])
    expect(JSON.parse(t.ctl.get(CT_HISTORICO) ?? '{}')).toMatchObject({ mes: '2024-01', etapa: 'movimentos', dia: '2024-01-01' })
  })

  it('movimentos do histórico: cada dia inteiro com p_dias_completos=[dia]; fim do mês vira o mês seguinte', async () => {
    const t = criarDb({ ...BASE, [CT_HISTORICO]: JSON.stringify({ mes: '2024-01', etapa: 'movimentos', cursor: null, dia: '2024-01-30' }) })
    const c = criarCliente({ movs: (de) => pag([movApi(Number(de.slice(-2)), de)]) })
    await rodar(t.db, c.cliente, { historicoPaginas: 3 })
    const dias = t.de('monde_ct_movimentacoes_upsert').map((u) => (u.args.p_dias_completos as string[])[0]).filter((d) => d.startsWith('2024'))
    expect(dias).toEqual(['2024-01-30', '2024-01-31'])
    // dias 30 e 31 = 2 páginas; a 3ª (teto) foi a liquidada de fevereiro, que terminou e passou para o "a receber"
    expect(JSON.parse(t.ctl.get(CT_HISTORICO) ?? '{}')).toMatchObject({ mes: '2024-02', etapa: 'receber' })
  })

  it('mês futuro só tem "a receber"; passado o último (12 meses à frente) grava `concluido`', async () => {
    const t = criarDb({ ...BASE, [CT_HISTORICO]: JSON.stringify({ mes: '2027-12', etapa: 'receber', cursor: null, dia: null }) })
    const c = criarCliente()
    const r = await rodar(t.db, c.cliente, { historicoPaginas: 5 })
    expect(c.listarContas.mock.calls.map((x) => x[0].dateFrom).filter((d) => d?.startsWith('2027'))).toEqual(['2027-12-01'])
    expect(t.ctl.get(CT_HISTORICO)).toBe('concluido')
    expect(t.ctl.get(CT_HISTORICO_CONCLUIDO_EM)).toBe(AGORA.toISOString())
    expect(r.historico.concluido).toBe(true)
    // já concluído: não regrava o instante
    const t3 = criarDb({ ...BASE, [CT_HISTORICO_CONCLUIDO_EM]: '2026-12-01T00:00:00.000Z' })
    await rodar(t3.db, criarCliente().cliente)
    expect(t3.ctl.get(CT_HISTORICO_CONCLUIDO_EM)).toBe('2026-12-01T00:00:00.000Z')
    // antes de terminar não existe
    const t4 = criarDb(SEM_HIST)
    await rodar(t4.db, criarCliente().cliente, { historicoPaginas: 1 })
    expect(t4.ctl.get(CT_HISTORICO_CONCLUIDO_EM)).toBeUndefined()

    const t2 = criarDb({ ...BASE, [CT_HISTORICO]: JSON.stringify({ mes: '2027-01', etapa: 'liquidadas', cursor: null, dia: null }) })
    const c2 = criarCliente()
    await rodar(t2.db, c2.cliente, { historicoPaginas: 1 })
    const hist2 = c2.listarContas.mock.calls.map((x) => x[0]).filter((f) => f.dateFrom === '2027-01-01')
    expect(hist2).toHaveLength(1)
    expect(hist2[0]).toMatchObject({ transactionKind: 'credit', dateField: 'due_date' }) // pulou a liquidada futura
  })

  it('concluído não roda de novo', async () => {
    const t = criarDb(BASE)
    const c = criarCliente()
    const r = await rodar(t.db, c.cliente)
    expect(r.historico.concluido).toBe(true)
    expect(c.listarContas.mock.calls.filter((x) => !x[0].dateFrom?.startsWith('2026-12'))).toHaveLength(0)
  })
})

describe('a, g, h — categorias, movimentos soltos e poda', () => {
  it('categorias: 1×/dia; não conta como página de lista', async () => {
    const t = criarDb(sem(CT_CATEGORIAS_DIA))
    const c = criarCliente({ categorias: () => pag([{ id: uid(1), description: 'Receita', kind: 'revenue', pass_through: false }]) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_categorias_upsert')[0].args.p_itens).toEqual([{ id: uid(1), natureza: 'revenue', descricao: 'Receita', repasse: false }])
    expect(t.ctl.get(CT_CATEGORIAS_DIA)).toBe(HOJE)
    expect(r.paginas_lista).toBe(2) // só as 2 da descoberta (listas vazias): a página de /categories não conta
    const t2 = criarDb(BASE)
    const c2 = criarCliente()
    await rodar(t2.db, c2.cliente)
    expect(c2.listarCategorias).not.toHaveBeenCalled()
  })

  it('movimentos soltos: detalhe com as 4 chaves; 404 fica no resumo; só roda com folga de orçamento', async () => {
    const mk = () => criarDb(BASE, { monde_ct_movimentos_sem_detalhe: () => [{ id: uid(1), data: HOJE }, { id: uid(2), data: HOJE }] })
    const t = mk()
    const c = criarCliente({
      detalheMov: (id) => (id === uid(1)
        ? { ...movApi(1), account: { id: uid(90) }, bill: { id: uid(91) }, credit_card_invoice: null, counterpart_account: null }
        : null),
    })
    const r = await rodar(t.db, c.cliente)
    const up = t.de('monde_ct_movimentacoes_upsert')
    expect(up).toHaveLength(2) // o lote dos soltos + a releitura do dia do 404
    expect(up[0].args.p_itens).toEqual([{
      id: uid(1), data: HOJE, valor: -10, natureza: 'debit', descricao: 'x',
      conta_bancaria_id: uid(90), conta_id: uid(91), fatura_id: null, contrapartida_id: null,
    }])
    expect(up[0].args.p_dias_completos).toBeUndefined()
    expect(up[1].args.p_dias_completos).toEqual([HOJE])
    expect(r.movimentos_soltos).toBe(1)
    expect(r.movimentos_404).toBe(1)

    const t2 = mk()
    const c2 = criarCliente({ resta: () => 10_000 })
    await rodar(t2.db, c2.cliente)
    expect(t2.de('monde_ct_movimentos_sem_detalhe')).toHaveLength(0)
  })

  it('poda: 1×/dia', async () => {
    const t = criarDb(sem(CT_PODA_DIA))
    const r = await rodar(t.db, criarCliente().cliente)
    expect(t.de('monde_ct_podar')).toHaveLength(1)
    expect(r.podou).toBe(true)
    expect(t.ctl.get(CT_PODA_DIA)).toBe(HOJE)
    const t2 = criarDb(BASE)
    await rodar(t2.db, criarCliente().cliente)
    expect(t2.de('monde_ct_podar')).toHaveLength(0)
  })

  it('a poda roda mesmo com o orçamento da API esgotado', async () => {
    const t = criarDb(sem(CT_PODA_DIA, CT_MOV_HOJE_EM))
    const c = criarCliente({ movs: () => new OrcamentoEsgotado() })
    const r = await rodar(t.db, c.cliente)
    expect(r.orcamento_esgotado).toBe(true)
    expect(t.de('monde_ct_podar')).toHaveLength(1)
  })
})

describe('lerDetalhesDeContas / buscarContasPorNumero (reuso da conferência, M6)', () => {
  it('lê ids arbitrários: instante antes do 1º GET, 404 ⇒ excluída, falha ⇒ fila_falha; devolve contagens', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({
      detalheConta: (id) => (id === uid(2) ? null : id === uid(3) ? { ...detalheApi(id), transaction_kind: 'x' } : detalheApi(id)),
    })
    const r = await lerDetalhesDeContas({ db: t.db, cliente: c.cliente, ids: [uid(1), uid(2), uid(3), uid(1)], agora })
    expect(r).toEqual({ lidas: 1, excluidas: 1, falhas: 1 })
    expect(c.detalheConta).toHaveBeenCalledTimes(3) // id repetido lido uma vez
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect(up[0].args.p_lido_antes_de).toBe(AGORA.toISOString())
    expect(up[0].args.p_excluidas).toEqual([uid(2)])
  })

  it('fallback item a item quando o lote é recusado pela validação', async () => {
    const t = criarDb(BASE, {
      monde_ct_contas_detalhe_upsert: (a) => (a.p_itens as { id: string }[]).length > 1
        ? erroBanco('UUID_INVALIDO: p_itens posicao 1 traz a chave "x" que nao e um uuid', '22023') : { atualizadas: 1, excluidas: 0 },
    })
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await lerDetalhesDeContas({ db: t.db, cliente: c.cliente, ids: [uid(1), uid(2)], agora })
    expect(r.lidas).toBe(2)
    expect(t.de('monde_ct_contas_detalhe_upsert')).toHaveLength(3)
  })

  it('orçamento esgotado grava o que baixou e sobe OrcamentoEsgotado', async () => {
    const t = criarDb(BASE)
    let n = 0
    const c = criarCliente({ detalheConta: (id) => (++n === 2 ? new OrcamentoEsgotado() : detalheApi(id)) })
    await expect(lerDetalhesDeContas({ db: t.db, cliente: c.cliente, ids: [uid(1), uid(2)], agora })).rejects.toBeInstanceOf(OrcamentoEsgotado)
    expect(t.de('monde_ct_contas_detalhe_upsert')).toHaveLength(1)
  })

  it('buscarContasPorNumero: 1 página de lista com number e 4 status, lista_upsert conferencia/0, lê o detalhe dos achados', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({
      contas: () => pag([contaApi(1, { number: '900001-2' }), contaApi(2, { number: '900001-2' }), contaApi(3, { number: '900001-20' })]),
      detalheConta: (id) => detalheApi(id),
    })
    const ids = await buscarContasPorNumero({ db: t.db, cliente: c.cliente, numero: ' 900001-2 ', agora })
    expect(ids).toEqual([uid(1), uid(2)]) // o de número parecido (900001-20) não é "a conta"
    expect(c.listarContas).toHaveBeenCalledTimes(1)
    expect(c.listarContas.mock.calls[0][0]).toEqual({ number: '900001-2', status: ['open', 'overdue', 'settled', 'canceled'] })
    const up = t.de('monde_ct_contas_lista_upsert')
    expect(up[0].args).toMatchObject({ p_motivo: 'conferencia', p_prioridade: 0, p_varredura_id: null })
    expect(c.detalheConta).toHaveBeenCalledTimes(2)
    expect(t.de('monde_ct_contas_detalhe_upsert')).toHaveLength(1)
  })

  it('número sem conta: devolve [] e não chama o detalhe', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({ contas: () => pag([]) })
    expect(await buscarContasPorNumero({ db: t.db, cliente: c.cliente, numero: '1', agora })).toEqual([])
    expect(c.detalheConta).not.toHaveBeenCalled()
    expect(t.de('monde_ct_contas_lista_upsert')).toHaveLength(0)
  })
})

describe('a fila nunca fica sem tick e dia não lido não vira dia concluído', () => {
  it('dia com erro de conteúdo no HISTÓRICO: o estado fica parado nele, o erro se repete e nada é carimbado', async () => {
    const parado = JSON.stringify({ mes: '2024-01', etapa: 'movimentos', cursor: null, dia: '2024-01-30' })
    const t = criarDb({ ...BASE, [CT_HISTORICO]: parado })
    const c = criarCliente({ movs: (de) => pag([movApi(1, de === '2024-01-30' ? '2024-01-29' : de)]) })
    const r = await rodar(t.db, c.cliente, { historicoPaginas: 10 })
    expect(r.erros.join(' ')).toContain('DATA_FORA_DO_DIA')
    expect(t.ctl.get(CT_HISTORICO)).toBe(parado)
    expect(t.ctl.get(CT_HISTORICO_CONCLUIDO_EM)).toBeUndefined()
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(0)
    expect(r.historico.concluido).toBe(false)
  })

  it('dia com erro de conteúdo no PEDIDO: não avança o dia e não limpa o pedido', async () => {
    const pedido = JSON.stringify({ de: '2026-11-01', ate: '2026-11-02' })
    const t = criarDb({ ...BASE, [CT_PEDIDO_MOVIMENTOS]: pedido })
    const c = criarCliente({ movs: (de) => pag([movApi(1, de === '2026-11-01' ? '2026-10-31' : de)]) })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.join(' ')).toContain('DATA_FORA_DO_DIA')
    expect(t.ctl.get(CT_PEDIDO_MOVIMENTOS)).toBe(pedido)
    expect(t.ctl.get(CT_PEDIDO_MOVIMENTOS_PROX)).toBeUndefined()
    expect(r.pedido_movimentos.concluido).toBe(false)
  })

  it('erro 400/404 persistente numa lista de b–e NÃO impede a fila', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({ contas: () => new ErroMonde(400, 'bills'), detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.detalhes).toBe(1)
    expect(r.erros.some((e) => e.startsWith('descoberta'))).toBe(true)
  })

  it('com menos que a reserva da fila no orçamento: varredura, pedido e histórico não começam página nem dia novo; a fila roda', async () => {
    const t = criarDb({
      ...sem(CT_HISTORICO), [CT_VARREDURA_INICIO]: '2026-12-03T10:00:00.000Z',
      [CT_PEDIDO_MOVIMENTOS]: JSON.stringify({ de: '2026-11-01', ate: '2026-11-02' }),
    }, {}, fila([1]))
    const c = criarCliente({ resta: () => 50_000, detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_varredura_abrir')).toHaveLength(0)
    expect(c.listarMovimentacoes).not.toHaveBeenCalled()
    expect(c.listarContas.mock.calls.filter((x) => x[0].dateFrom === '2024-01-01')).toHaveLength(0)
    expect(r.detalhes).toBe(1)
  })
})

describe('correções do revisor (v6.6.2)', () => {
  it('corpo malformado de UMA conta (envelope) ⇒ fila_falha FORMATO só dela; as outras do lote são gravadas', async () => {
    const t = criarDb(BASE, {}, fila([1], [2], [3]))
    const c = criarCliente({
      detalheConta: (id) => (id === uid(2) ? new ErroFormato('[monde:bill] formato inesperado na resposta: NOME-SECRETO') : detalheApi(id)),
    })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_fila_falha').map((x) => [x.args.p_conta_id, x.args.p_erro])).toEqual([[uid(2), 'FORMATO']])
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect((up[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(1), uid(3)])
    expect(c.detalheConta).toHaveBeenCalledTimes(3)
    expect(r.fila.falhas).toBe(1)
    expect(JSON.stringify(r)).not.toContain('SECRETO')
  })

  it('descoberta: estourou o teto com 7 dias ⇒ a fatia do próximo tick encolhe; sucesso avança e volta a crescer', async () => {
    const base = { ...BASE, [CT_DESCOBERTA_FECHADA]: '2026-11-01' }
    const t1 = criarDb(base)
    const c1 = criarCliente({ contas: () => pag([contaApi(1)], 'sempre') })
    const r1 = await rodar(t1.db, c1.cliente)
    expect(c1.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2026-11-02', dateTo: '2026-11-08' })
    expect(t1.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-11-01')
    expect(t1.ctl.get(CT_DESCOBERTA_DIAS)).toBe('3')
    expect(r1.erros.some((e) => e.startsWith('descoberta'))).toBe(true)

    const t2 = criarDb(Object.fromEntries(t1.ctl))
    const c2 = criarCliente()
    const r2 = await rodar(t2.db, c2.cliente)
    expect(c2.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2026-11-02', dateTo: '2026-11-04' })
    expect(t2.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-11-04')
    expect(t2.ctl.get(CT_DESCOBERTA_DIAS)).toBe('4')
    expect(r2.descoberta.completa).toBe(true)
  })

  it('descoberta: fatia de 1 dia que ainda estoura segue como erro visível, sem encolher nem fechar', async () => {
    const t = criarDb(BASE) // de = hoje: 1 dia
    const c = criarCliente({ contas: () => pag([contaApi(1)], 'sempre') })
    const r = await rodar(t.db, c.cliente)
    expect(t.ctl.has(CT_DESCOBERTA_DIAS)).toBe(false)
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-12-03')
    expect(r.erros.some((e) => e.startsWith('descoberta'))).toBe(true)
  })

  it('movimento solto com 404 ⇒ o DIA dele é relido por inteiro (p_dias_completos), deduplicado e no máximo 2 dias por tick', async () => {
    const t = criarDb(BASE, {
      monde_ct_movimentos_sem_detalhe: () => [
        { id: uid(1), data: '2026-12-03' }, { id: uid(2), data: '2026-12-03' },
        { id: uid(3), data: '2026-12-02' }, { id: uid(4), data: '2026-12-01' },
      ],
    })
    const c = criarCliente({ detalheMov: () => null })
    const r = await rodar(t.db, c.cliente)
    expect(r.movimentos_404).toBe(4)
    expect(c.listarMovimentacoes.mock.calls.map((x) => x[0])).toEqual(['2026-12-03', '2026-12-02'])
    expect(t.de('monde_ct_movimentacoes_upsert').map((u) => u.args.p_dias_completos)).toEqual([['2026-12-03'], ['2026-12-02']])
  })

  it('movimento solto com 404 sem orçamento para a releitura: o dia fica para o próximo tick (sem erro)', async () => {
    let baixo = false
    const t = criarDb(BASE, { monde_ct_movimentos_sem_detalhe: () => [{ id: uid(1), data: '2026-12-03' }] })
    const c = criarCliente({ detalheMov: () => { baixo = true; return null }, resta: () => (baixo ? 10_000 : 120_000) })
    const r = await rodar(t.db, c.cliente)
    expect(r.movimentos_404).toBe(1)
    expect(c.listarMovimentacoes).not.toHaveBeenCalled()
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(0)
    expect(r.erros).toEqual([])
  })

  it('descoberta: se 1 dia leu muitas páginas e 2 dias não caberiam, a fatia NÃO cresce (sem oscilar 1↔2)', async () => {
    const t = criarDb({ ...BASE, [CT_DESCOBERTA_FECHADA]: '2026-11-01', [CT_DESCOBERTA_DIAS]: '1' })
    // 30 páginas por consulta: 30 × 2 / 1 = 60 > 40
    const c = criarCliente({ contas: (_f, cur) => (cur === null ? pag([contaApi(1)], 'c1') : cur === 'c29' ? pag([]) : pag([contaApi(1)], `c${Number(cur.slice(1)) + 1}`)) })
    const r = await rodar(t.db, c.cliente)
    expect(r.descoberta.completa).toBe(true)
    expect(t.ctl.get(CT_DESCOBERTA_FECHADA)).toBe('2026-11-02')
    expect(t.ctl.get(CT_DESCOBERTA_DIAS)).toBe('1')
  })

  it('descoberta: projeção que cabe (20 páginas × 2 / 1 = 40) ainda cresce', async () => {
    const t = criarDb({ ...BASE, [CT_DESCOBERTA_FECHADA]: '2026-11-01', [CT_DESCOBERTA_DIAS]: '1' })
    const c = criarCliente({ contas: (_f, cur) => (cur === null ? pag([contaApi(1)], 'c1') : cur === 'c19' ? pag([]) : pag([contaApi(1)], `c${Number(cur.slice(1)) + 1}`)) })
    await rodar(t.db, c.cliente)
    expect(t.ctl.get(CT_DESCOBERTA_DIAS)).toBe('2')
  })

  it('movimento solto com 404 e orçamento abaixo do pior caso do dia: NÃO relê (nenhuma lista de movimentos) e não há erro', async () => {
    const t = criarDb(BASE, { monde_ct_movimentos_sem_detalhe: () => [{ id: uid(1), data: '2026-12-03' }] })
    const c = criarCliente({ detalheMov: () => null, resta: () => RESERVA_RELEITURA_DIA_MS - 1 })
    const r = await rodar(t.db, c.cliente)
    expect(r.movimentos_404).toBe(1)
    expect(c.listarMovimentacoes).not.toHaveBeenCalled()
    expect(r.erros).toEqual([])
    expect(r.orcamento_esgotado).toBe(false)
  })

  it(`fila: ${FILA_FORMATO_CONSECUTIVOS_MAX} FORMATO seguidos param a fila com 1 erro de disjuntor; a conta seguinte não é tocada`, async () => {
    const t = criarDb(BASE, {}, fila([1], [2], [3], [4]))
    const c = criarCliente({ detalheConta: () => new ErroFormato('[monde:bill] formato inesperado: NOME-SECRETO') })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(FILA_FORMATO_CONSECUTIVOS_MAX)
    expect(t.de('monde_ct_fila_falha').map((x) => x.args.p_conta_id)).toEqual([uid(1), uid(2), uid(3)]) // só as lidas
    expect(r.erros.filter((e) => e.includes('interrompido'))).toHaveLength(1)
    expect(JSON.stringify(r)).not.toContain('SECRETO')
  })

  it('fila: FORMATO intercalado com detalhe lido com sucesso não dispara o disjuntor', async () => {
    const t = criarDb(BASE, {}, fila([1], [2], [3], [4], [5], [6]))
    const c = criarCliente({ detalheConta: (id) => ([uid(1), uid(2), uid(4), uid(5)].includes(id) ? new ErroFormato('x') : detalheApi(id)) })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(6)
    expect(r.erros.some((e) => e.includes('interrompido'))).toBe(false)
    expect(r.detalhes).toBe(2)
  })

  it('erro de banco: só o code e o identificador das nossas validações — nunca o resto da mensagem (eco de valor)', async () => {
    const t1 = criarDb(BASE, {
      monde_ct_contas_detalhe_upsert: () => erroBanco('invalid input syntax for type uuid: "SEGREDO-123"', '22P02'),
    }, fila([1]))
    const r1 = await rodar(t1.db, criarCliente({ detalheConta: (id) => detalheApi(id) }).cliente)
    expect(r1.erros.join(' ')).toContain('22P02')
    expect(r1.erros.join(' ')).not.toContain('SEGREDO')

    const t2 = criarDb(BASE, {
      monde_ct_contas_detalhe_upsert: () => erroBanco('LEITURA_NO_FUTURO: valor SEGREDO-456 adiante do relogio', '22023'),
    }, fila([1]))
    const r2 = await rodar(t2.db, criarCliente({ detalheConta: (id) => detalheApi(id) }).cliente)
    expect(r2.erros.join(' ')).toContain('LEITURA_NO_FUTURO')
    expect(r2.erros.join(' ')).not.toContain('SEGREDO')
  })
})

describe('referências ausentes do próprio espelho', () => {
  const pendentes = (contas: number[], movimentos: number[], ausentes = { contas: contas.length, movimentos: movimentos.length }) =>
    () => ({ contas: contas.map(uid), movimentos: movimentos.map(uid), ausentes })

  /** Detalhe de movimento válido (as 4 chaves de relação presentes). */
  const detMov = (n: number) => ({ ...movApi(n), account: { id: uid(90) }, bill: { id: uid(91) }, credit_card_invoice: null, counterpart_account: null })
  const tentadas = (t: ReturnType<typeof criarDb>) => t.de('monde_ct_referencias_tentadas').flatMap((x) => x.args.p_ids as string[])

  it('enfileira as contas devolvidas (motivo movimento, prioridade 1) ANTES da fila ler e as marca como tentadas', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([1, 2], [], { contas: 5, movimentos: 3 }) }, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    const enf = t.de('monde_ct_fila_enfileirar')
    expect(enf).toHaveLength(1)
    expect(enf[0].args).toEqual({ p_ids: [uid(1), uid(2)], p_motivo: 'movimento', p_prioridade: 1 })
    expect(t.de('monde_ct_referencias_pendentes')[0].args).toEqual({ p_limite: REFERENCIAS_MAX })
    expect(REFERENCIAS_MAX).toBe(60)
    const ordem = t.chamadas.map((x) => x.fn)
    expect(ordem.indexOf('monde_ct_fila_enfileirar')).toBeLessThan(ordem.indexOf('monde_ct_fila_proximos'))
    expect(ordem.indexOf('monde_ct_fila_enfileirar')).toBeLessThan(ordem.indexOf('monde_ct_referencias_tentadas'))
    expect(tentadas(t)).toEqual([uid(1), uid(2)])
    expect(r.referencias).toMatchObject({ contas: 2, movimentos: 0, ausentes_contas: 5, ausentes_movimentos: 3 })
  })

  it('lê e grava os movimentos devolvidos; 404 só conta, sem lançar; os dois (lido e 404) são marcados como tentados', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11]) })
    const c = criarCliente({
      detalheMov: (id) => (id === uid(10)
        ? { ...movApi(10), account: { id: uid(90) }, bill: { id: uid(91) }, credit_card_invoice: null, counterpart_account: null }
        : null),
    })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheMovimentacao).toHaveBeenCalledTimes(2)
    const up = t.de('monde_ct_movimentacoes_upsert')
    expect(up).toHaveLength(1)
    expect(up[0].args.p_dias_completos).toBeUndefined()
    expect((up[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(10)])
    expect(r.referencias).toMatchObject({ movimentos: 1, movimentos_404: 1 })
    expect(r.movimentos).toBe(1)
    expect(r.erros).toEqual([])
    expect(t.de('monde_ct_fila_enfileirar')).toHaveLength(0)
    expect(tentadas(t)).toEqual([uid(10), uid(11)])
  })

  it('pula sem folga de orçamento (nem chama a RPC)', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([1], [10]) })
    const c = criarCliente({ resta: () => 10_000 })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_referencias_pendentes')).toHaveLength(0)
    expect(c.detalheMovimentacao).not.toHaveBeenCalled()
    expect(r.referencias.ausentes_contas).toBeNull()
  })

  it('(k) o gate de entrada usa a reserva da fila: resta entre RESERVA_SOLTOS_MS e a nova margem pula SÓ este passo', async () => {
    const limite = RESERVA_PARA_FILA_MS + REFERENCIAS_MARGEM_MS
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([1], [10]) })
    const c = criarCliente({ resta: () => limite })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_referencias_pendentes')).toHaveLength(0)
    expect(t.de('monde_ct_referencias_tentadas')).toHaveLength(0)
    expect(c.detalheMovimentacao).not.toHaveBeenCalled()
    expect(t.de('monde_ct_movimentos_sem_detalhe')).toHaveLength(1) // o passo dos soltos (limite 20 s) ainda roda
    expect(r.orcamento_esgotado).toBe(false)

    // um milissegundo acima da margem, o passo entra
    const t2 = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], []) })
    await rodar(t2.db, criarCliente({ resta: () => limite + 1 }).cliente)
    expect(t2.de('monde_ct_referencias_pendentes')).toHaveLength(1)
  })

  it('(f) o laço de movimentos para ao atingir a reserva da fila: SEM orcamento_esgotado, só os consultados são tentados e a fila roda no mesmo tick', async () => {
    let gets = 0
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11, 12, 13]) }, fila([1]))
    const c = criarCliente({
      detalheMov: (id) => { gets++; return detMov(Number.parseInt(id.slice(-12), 16)) },
      detalheConta: (id) => detalheApi(id),
      resta: () => (gets >= 2 ? RESERVA_PARA_FILA_MS : 200_000),
    })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheMovimentacao).toHaveBeenCalledTimes(2)
    expect(tentadas(t)).toEqual([uid(10), uid(11)]) // 12 e 13 não foram consultados: não perdem tentativa
    expect((t.de('monde_ct_movimentacoes_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(10), uid(11)])
    expect(r.orcamento_esgotado).toBe(false)
    expect(r.erros).toEqual([])
    expect(c.detalheConta).toHaveBeenCalledTimes(1) // a fila ainda tinha orçamento
    expect(r.detalhes).toBe(1)
  })

  it('(g) ErroTransitorio no meio: o lote parcial é descarregado, só os consultados são tentados e o erro é relançado', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11, 12, 13]) }, fila([1]))
    let n = 0
    const c = criarCliente({
      detalheMov: (id) => (++n === 3 ? new ErroTransitorio(503, 'account_movement') : detMov(Number.parseInt(id.slice(-12), 16))),
      detalheConta: (id) => detalheApi(id),
    })
    const r = await rodar(t.db, c.cliente)
    const ups = t.de('monde_ct_movimentacoes_upsert')
    expect(ups).toHaveLength(1)
    expect((ups[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(10), uid(11)])
    expect(tentadas(t)).toEqual([uid(10), uid(11)]) // o 3º GET falhou e o 4º nem foi pedido
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toContain('API') // relançado: o passo o deixou subir e o tick parou
    expect(c.detalheConta).not.toHaveBeenCalled()
  })

  it('(l) 4xx persistente (ErroMonde não transitório) em UM movimento é do item: erro registrado, tentado, o laço segue', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11, 12]) }, fila([1]))
    const c = criarCliente({
      detalheMov: (id) => (id === uid(11) ? new ErroMonde(400, 'account_movement') : detMov(Number.parseInt(id.slice(-12), 16))),
      detalheConta: (id) => detalheApi(id),
    })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheMovimentacao).toHaveBeenCalledTimes(3)
    expect((t.de('monde_ct_movimentacoes_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(10), uid(12)])
    expect(tentadas(t)).toEqual([uid(10), uid(11), uid(12)]) // o 11 não volta no próximo tick na frente dos outros
    expect(r.erros).toEqual(['referências: detalhe de movimento recusado (HTTP 400)'])
    expect(c.detalheConta).toHaveBeenCalledTimes(1) // a fila roda
  })

  it('(l) 401/403 no detalhe do movimento NÃO é do item: sobe e para o tick', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11]) }, fila([1]))
    const c = criarCliente({
      detalheMov: (id) => (id === uid(11) ? new ErroMonde(403, 'account_movement') : detMov(10)),
      detalheConta: (id) => detalheApi(id),
    })
    const r = await rodar(t.db, c.cliente)
    expect(tentadas(t)).toEqual([uid(10)])
    expect(c.detalheConta).not.toHaveBeenCalled()
    expect(r.erros).toHaveLength(1)
  })

  it('(m) lote que NÃO chegou a ser gravado no caminho de erro não conta como tentativa', async () => {
    const t = criarDb(BASE, {
      monde_ct_referencias_pendentes: pendentes([], [10, 11, 12]),
      monde_ct_movimentacoes_upsert: () => erroBanco('boom', '57014'),
    })
    let n = 0
    const c = criarCliente({
      detalheMov: (id) => (++n === 3 ? new ErroTransitorio(503, 'account_movement') : detMov(Number.parseInt(id.slice(-12), 16))),
    })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(1) // tentou gravar 10 e 11 e falhou
    expect(tentadas(t)).toEqual([]) // 10 e 11 consultados, mas não gravados: voltam no próximo tick sem esperar 1 h
    expect(r.erros.some((e) => e.startsWith('referências'))).toBe(true)
  })

  it('(g) falha ao MARCAR no caminho de erro vira erro registrado e NÃO engole o erro original', async () => {
    const t = criarDb(BASE, {
      monde_ct_referencias_pendentes: pendentes([], [10, 11]),
      monde_ct_referencias_tentadas: () => erroBanco('boom', '57014'),
    })
    let n = 0
    const c = criarCliente({
      detalheMov: (id) => (++n === 2 ? new ErroTransitorio(503, 'account_movement') : detMov(Number.parseInt(id.slice(-12), 16))),
    })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.some((e) => e.includes('tentativas não marcadas'))).toBe(true)
    expect(r.erros.some((e) => e.startsWith('API'))).toBe(true)
  })

  it('(h) ErroContas em UM movimento: erro registrado (só o código), o tick segue e o item é tentado', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [10, 11]) }, fila([1]))
    const c = criarCliente({
      detalheMov: (id) => (id === uid(10) ? { ...movApi(10), description: 'MOV-SECRETO', amount: null } : detMov(11)),
      detalheConta: (id) => detalheApi(id),
    })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toMatch(/^referências: (VALOR_INVALIDO|FORMATO_INVALIDO)$/) // só o código, nunca o conteúdo
    expect(JSON.stringify(r)).not.toContain('SECRETO')
    expect((t.de('monde_ct_movimentacoes_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(11)])
    expect(tentadas(t)).toEqual([uid(10), uid(11)])
    expect(r.detalhes).toBe(1) // a fila rodou
  })

  it('(i) ErroRpc da própria monde_ct_referencias_pendentes (ex.: migration não aplicada): erro registrado e a fila ainda roda', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: () => erroBanco('function does not exist', '42883') }, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toContain('monde_ct_referencias_pendentes')
    expect(r.erros[0]).toContain('42883')
    expect(t.de('monde_ct_referencias_tentadas')).toHaveLength(0)
    expect(r.detalhes).toBe(1)
  })

  it('(j) o lote de movimentos é descarregado ao atingir SOLTOS_LOTE (e o resto no fim)', async () => {
    const ns = Array.from({ length: SOLTOS_LOTE + 1 }, (_, i) => 100 + i)
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], ns) })
    const c = criarCliente({ detalheMov: (id) => detMov(Number.parseInt(id.slice(-12), 16)) })
    const r = await rodar(t.db, c.cliente)
    const ups = t.de('monde_ct_movimentacoes_upsert')
    expect(ups.map((u) => (u.args.p_itens as unknown[]).length)).toEqual([SOLTOS_LOTE, 1])
    expect(r.referencias.movimentos).toBe(SOLTOS_LOTE + 1)
    expect(tentadas(t)).toHaveLength(SOLTOS_LOTE + 1)
  })

  it('retorno malformado da RPC: erro registrado e o tick segue (a fila ainda roda)', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: () => ({ contas: 'x', movimentos: [], ausentes: {} }) }, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.join(' ')).toContain('referências')
    expect(t.de('monde_ct_fila_enfileirar')).toHaveLength(0)
    expect(c.detalheConta).toHaveBeenCalledTimes(1)
  })

  it('lista vazia: não enfileira nem lê detalhe de movimento', async () => {
    const t = criarDb(BASE, { monde_ct_referencias_pendentes: pendentes([], [], { contas: 0, movimentos: 0 }) })
    const c = criarCliente()
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_fila_enfileirar')).toHaveLength(0)
    expect(c.detalheMovimentacao).not.toHaveBeenCalled()
    expect(r.referencias).toEqual({ contas: 0, movimentos: 0, movimentos_404: 0, ausentes_contas: 0, ausentes_movimentos: 0 })
  })
})

describe('resumo', () => {
  it('só contagens e rótulos: nenhum conteúdo de campo no resumo nem nos erros', async () => {
    const t = criarDb(sem(CT_MOV_HOJE_EM), {}, fila([1]))
    const c = criarCliente({
      contas: () => pag([contaApi(1, { description: 'DESCRICAO-SECRETA', transaction_kind: 'NOME-SECRETO' })]),
      movs: () => pag([{ ...movApi(1), description: 'MOV-SECRETO', amount: null }]),
      detalheConta: () => ({ id: uid(1), transaction_kind: 'NOME-SECRETO', kind: 'x', description: 'DESCRICAO-SECRETA' }),
    })
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.length).toBeGreaterThan(0)
    const texto = JSON.stringify(r)
    for (const s of ['SECRETO', 'SECRETA']) expect(texto).not.toContain(s)
    expect(t.de('monde_ct_fila_falha').map((x) => String(x.args.p_erro)).join()).not.toContain('SECRET')
  })
})

describe('janela das referências (0317) × início do histórico', () => {
  it('a data da janela no SQL é o 1º dia de HISTORICO_INICIO_MES — mudar um exige mudar o outro', () => {
    const sql = readFileSync(
      join(__dirname, '..', '..', '..', '..', 'supabase/migrations/0317_monde_contas_referencias_janela.sql'),
      'utf8',
    )
    const m = sql.match(/v_desde\s+CONSTANT\s+date\s*:=\s*DATE\s+'(\d{4}-\d{2}-\d{2})'/)
    expect(m?.[1]).toBe(`${HISTORICO_INICIO_MES}-01`)
  })
})

// ── v6.6.3: sombra das bases financeiras ───────────────────────────────────────────────────────
const U_PESSOA = uid(900)
const U_BANCO = uid(901)
const U_OPER = uid(902)
const U_CC = uid(903)

const detalheComNomes = (id: string, extra: Record<string, unknown> = {}) => ({
  ...detalheApi(id),
  person: { id: U_PESSOA, name: ' PESSOA-SECRETA ' },
  account: { id: U_BANCO, name: 'BANCO-SECRETO' },
  operation: { id: U_OPER, name: 'OPERACAO-SECRETA' },
  apportionments: { per_cost_center: [{ percentage: 100, amount: 10, cost_center: { id: U_CC, name: 'CENTRO-SECRETO' } }] },
  ...extra,
})
const movComConta = (id: string) => ({ id, date: HOJE, amount: -10, transaction_kind: 'debit', description: 'x', account: { id: U_BANCO, name: 'BANCO-SECRETO' } })
const pendPessoas = (itens: [string, string][]) => () => ({ itens: itens.map(([p, c]) => ({ pessoa_id: p, conta_id: c })), pendentes: itens.length + 5, travados: 2 })
const pendMovs = (ids: string[]) => () => ({ itens: ids.map((id) => ({ id, data: HOJE })), pendentes: ids.length + 7, travados: 1 })
const falhasMarcadas = (t: ReturnType<typeof criarDb>) =>
  t.de('monde_sb_pendencia_falha').map((x) => [x.args.p_tipo, x.args.p_motivo, x.args.p_ids] as const)
const nomesGravados = (t: ReturnType<typeof criarDb>, tipo: string) =>
  t.de('monde_sb_nomes_upsert').filter((x) => x.args.p_tipo === tipo).map((x) => x.args.p_itens)

describe('sombra — extração de nomes dos detalhes lidos', () => {
  it('fila: 1 chamada de nomes por tipo, deduplicada, SEM `extra`, com trim; o raw continua sem nome', async () => {
    const t = criarDb(BASE, {}, fila([1], [2]))
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id) })
    const r = await rodar(t.db, c.cliente)
    const chamadas = t.de('monde_sb_nomes_upsert')
    expect(chamadas.map((x) => x.args.p_tipo)).toEqual(['conta_bancaria', 'centro_custo', 'operacao', 'pessoa'])
    expect(nomesGravados(t, 'pessoa')).toEqual([[{ id: U_PESSOA, nome: 'PESSOA-SECRETA' }]])
    expect(nomesGravados(t, 'conta_bancaria')).toEqual([[{ id: U_BANCO, nome: 'BANCO-SECRETO' }]])
    expect(nomesGravados(t, 'centro_custo')).toEqual([[{ id: U_CC, nome: 'CENTRO-SECRETO' }]])
    expect(nomesGravados(t, 'operacao')).toEqual([[{ id: U_OPER, nome: 'OPERACAO-SECRETA' }]])
    expect(r.sombra.nomes).toEqual({ conta_bancaria: 1, centro_custo: 1, operacao: 1, pessoa: 1 })
    // o `raw` guardado nunca leva nome
    expect(JSON.stringify(t.de('monde_ct_contas_detalhe_upsert').map((x) => x.args))).not.toContain('SECRET')
    expect(r.erros).toEqual([])
  })

  it('objeto sem `name`, com name vazio ou sem objeto não gera nome nem chamada', async () => {
    const t = criarDb(BASE, {}, fila([1]))
    const c = criarCliente({
      detalheConta: (id) => ({
        ...detalheApi(id), person: { id: U_PESSOA }, account: { id: U_BANCO, name: '   ' }, operation: null,
        apportionments: { per_cost_center: [{ percentage: 100, amount: 10, cost_center: { id: U_CC, name: 5 } }] },
      }),
    })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_sb_nomes_upsert')).toHaveLength(0)
    expect(r.detalhes).toBe(1)
  })

  it('falha do upsert de nomes NÃO derruba o lote nem o passo: vira contagem tipo:CÓDIGO, sem o nome', async () => {
    const t = criarDb(BASE, {
      monde_sb_nomes_upsert: (a) => (a.p_tipo === 'pessoa' ? erroBanco('NOME_INVALIDO: PESSOA-SECRETA', '22023') : { recebidos: 1 }),
    }, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.detalhes).toBe(1)
    expect(r.erros).toEqual([])
    expect(r.sombra.erros_nome).toEqual({ 'pessoa:NOME_INVALIDO': 1 })
    expect(r.sombra.nomes.pessoa).toBe(0)
    expect(r.sombra.nomes.conta_bancaria).toBe(1)
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('movimento solto: a conta bancária do detalhe vai para os nomes', async () => {
    const t = criarDb(BASE, {
      monde_ct_movimentos_sem_detalhe: () => [{ id: uid(5), data: HOJE }],
    })
    const c = criarCliente({ detalheMov: (id) => movComConta(id) })
    const r = await rodar(t.db, c.cliente)
    expect(nomesGravados(t, 'conta_bancaria')).toEqual([[{ id: U_BANCO, nome: 'BANCO-SECRETO' }]])
    expect(r.movimentos_soltos).toBe(1)
  })

  it('movimento de referência (passoReferencias): a conta bancária do detalhe vai para os nomes', async () => {
    const t = criarDb(BASE, {
      monde_ct_referencias_pendentes: () => ({ contas: [], movimentos: [uid(6)], ausentes: { contas: 0, movimentos: 1 } }),
    })
    const c = criarCliente({ detalheMov: (id) => movComConta(id) })
    const r = await rodar(t.db, c.cliente)
    expect(r.referencias.movimentos).toBe(1)
    expect(nomesGravados(t, 'conta_bancaria')).toEqual([[{ id: U_BANCO, nome: 'BANCO-SECRETO' }]])
  })

  it('a conferência (lerDetalhesDeContas) NÃO grava nomes: a extração é só do tick', async () => {
    const t = criarDb(BASE)
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id) })
    const r = await lerDetalhesDeContas({ db: t.db, cliente: c.cliente, ids: [uid(1)], agora })
    expect(r.lidas).toBe(1)
    expect(t.de('monde_sb_nomes_upsert')).toHaveLength(0)
  })
})

describe('sombra — privacidade (D6)', () => {
  it('resumo, erros, log e chamadas de falha nunca carregam nome', async () => {
    const logs: string[] = []
    const t = criarDb(BASE, {
      monde_sb_nomes_upsert: () => erroBanco('NOME_INVALIDO: BANCO-SECRETO PESSOA-SECRETA', '22023'),
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)], [uid(910), uid(2)]]),
      monde_sb_movimentos_pendentes: pendMovs([uid(5)]),
    }, fila([3, 0, 0]))
    const c = criarCliente({
      detalheConta: (id) => id === uid(3) ? detalheComNomes(id, { transaction_kind: 'NOME-SECRETO' })
        : id === uid(2) ? new ErroMonde(500, 'bill') : detalheComNomes(id),
      detalheMov: (id) => movComConta(id),
    })
    const r = await executarCargaContas({ db: t.db, cliente: c.cliente, agora, onLog: (m) => logs.push(m) })
    const tudo = JSON.stringify({ r, logs, falhas: t.de('monde_ct_fila_falha'), pend: t.de('monde_sb_pendencia_falha') })
    expect(tudo).not.toContain('SECRET')
    expect(Object.keys(r.sombra.erros_nome).length).toBeGreaterThan(0)
  })

  it('pessoa só vai a `monde_sb_nomes_upsert` como {id, nome}', async () => {
    const t = criarDb(BASE, { monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)]]) })
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id, { person: { id: U_PESSOA, name: 'Fulano', email: 'f@x.com', document: '1' } }) })
    await rodar(t.db, c.cliente)
    expect(nomesGravados(t, 'pessoa')).toEqual([[{ id: U_PESSOA, nome: 'Fulano' }]])
  })
})

describe('sombra — nomes do dia', () => {
  const lista = (id: number, descricao: string, kind = 'checking', active = true) => ({ id: uid(id), description: descricao, kind, active })

  it('lista /accounts e /cost_centers (todas as páginas), grava com extra só nas contas, chama o relatório de operações e marca o dia', async () => {
    const t = criarDb(sem(CT_NOMES_DIA), { monde_sb_nomes_operacao_relatorio: () => ({ recebidos: 12, inseridos: 0, atualizados: 0, inalterados: 12 }) })
    const c = criarCliente({
      contasBancarias: (cur) => (cur === null ? pag([lista(1, 'Banco A')], 'p2') : pag([lista(2, 'Caixa', 'cash', false), { id: 'x', description: 'id ruim' }, { id: uid(7), description: '  ' }])),
      centrosCusto: () => pag([{ id: uid(3), description: 'Centro Y' }]),
    })
    const r = await rodar(t.db, c.cliente)
    expect(c.listarContasBancarias).toHaveBeenCalledTimes(2)
    expect(c.listarCentrosCusto).toHaveBeenCalledTimes(1)
    // as 3 páginas entram no contador de páginas de lista (as outras vêm da descoberta, igual nas duas execuções)
    const semNomes = await rodar(criarDb(BASE).db, criarCliente().cliente)
    expect(r.paginas_lista - semNomes.paginas_lista).toBe(3)
    expect(nomesGravados(t, 'conta_bancaria')).toEqual([[
      { id: uid(1), nome: 'Banco A', extra: { tipo: 'checking', ativa: true } },
      { id: uid(2), nome: 'Caixa', extra: { tipo: 'cash', ativa: false } },
    ]])
    expect(nomesGravados(t, 'centro_custo')).toEqual([[{ id: uid(3), nome: 'Centro Y' }]])
    expect(t.de('monde_sb_nomes_operacao_relatorio')).toHaveLength(1)
    expect(t.ctl.get(CT_NOMES_DIA)).toBe(HOJE)
    expect(r.sombra.nomes_do_dia).toEqual({ feito: true, contas_bancarias: 2, centros_custo: 1, operacoes: 12, descartados: 2, em_espera: false })
    expect(r.erros).toEqual([])
  })

  it('lista com itens mas nenhum válido (a forma da API mudou): erro do passo, nada gravado, dia não marcado', async () => {
    const t = criarDb(sem(CT_NOMES_DIA))
    const c = criarCliente({ contasBancarias: () => pag([{ id: uid(1), name: 'campo errado' }, { id: uid(2) }]) })
    const r = await rodar(t.db, c.cliente)
    expect(t.ctl.has(CT_NOMES_DIA)).toBe(false)
    expect(t.de('monde_sb_nomes_upsert')).toHaveLength(0)
    expect(t.de('monde_sb_nomes_operacao_relatorio')).toHaveLength(0)
    expect(r.sombra.nomes_do_dia.descartados).toBe(2)
    expect(r.erros.join(' ')).toContain('nomes do dia')
    expect(JSON.stringify(r)).not.toContain('campo errado')
  })

  it('falha ⇒ espera de 2 h: +15 min não relista, +2 h tenta de novo e o sucesso marca o dia', async () => {
    const t = criarDb(sem(CT_NOMES_DIA))
    let falhar = true
    const c = criarCliente({ contasBancarias: () => (falhar ? new ErroMonde(500, 'accounts') : pag([{ id: uid(1), description: 'Banco A', kind: 'checking', active: true }])) })
    const em = (min: number) => () => new Date(AGORA.getTime() + min * 60_000)
    const r0 = await executarCargaContas({ db: t.db, cliente: c.cliente, agora })
    expect(c.listarContasBancarias).toHaveBeenCalledTimes(1)
    expect(r0.sombra.nomes_do_dia.em_espera).toBe(false)
    expect(t.ctl.get(CT_NOMES_FALHA_EM)).toBe(AGORA.toISOString())
    expect(t.ctl.has(CT_NOMES_DIA)).toBe(false)

    const r1 = await executarCargaContas({ db: t.db, cliente: c.cliente, agora: em(15) })
    expect(c.listarContasBancarias).toHaveBeenCalledTimes(1)
    expect(r1.sombra.nomes_do_dia.em_espera).toBe(true)

    falhar = false
    const r2 = await executarCargaContas({ db: t.db, cliente: c.cliente, agora: em(120) })
    expect(c.listarContasBancarias).toHaveBeenCalledTimes(2)
    expect(r2.sombra.nomes_do_dia.feito).toBe(true)
    expect(t.ctl.get(CT_NOMES_DIA)).toBe(HOJE)
  })

  it('falha de gravação e lista sem item válido também entram na espera', async () => {
    const t = criarDb(sem(CT_NOMES_DIA), { monde_sb_nomes_upsert: () => erroBanco('X_ERRO: y', '22023') })
    const c = criarCliente({ contasBancarias: () => pag([{ id: uid(1), description: 'Banco A' }]) })
    await rodar(t.db, c.cliente)
    expect(t.ctl.get(CT_NOMES_FALHA_EM)).toBe(AGORA.toISOString())
    const t2 = criarDb(sem(CT_NOMES_DIA))
    await rodar(t2.db, criarCliente({ contasBancarias: () => pag([{ id: uid(1) }]) }).cliente)
    expect(t2.ctl.get(CT_NOMES_FALHA_EM)).toBe(AGORA.toISOString())
  })

  it('lista vazia é legítima: marca o dia', async () => {
    const t = criarDb(sem(CT_NOMES_DIA))
    await rodar(t.db, criarCliente().cliente)
    expect(t.ctl.get(CT_NOMES_DIA)).toBe(HOJE)
  })

  it('1×/dia no fuso de São Paulo: 23:30 de 04/12 (02:30Z de 05/12) ainda é o mesmo dia; 00:30 de 05/12 lista de novo', async () => {
    const a = criarCliente()
    const antes = new Date('2026-12-05T02:30:00Z') // 23:30 em SP de 04/12
    await executarCargaContas({ db: criarDb({ ...BASE, [CT_NOMES_DIA]: HOJE }).db, cliente: a.cliente, agora: () => antes })
    expect(a.listarContasBancarias).not.toHaveBeenCalled()
    const b = criarCliente()
    const depois = new Date('2026-12-05T03:30:00Z') // 00:30 em SP de 05/12
    const t = criarDb({ ...BASE, [CT_NOMES_DIA]: HOJE })
    await executarCargaContas({ db: t.db, cliente: b.cliente, agora: () => depois })
    expect(b.listarContasBancarias).toHaveBeenCalledTimes(1)
    expect(t.ctl.get(CT_NOMES_DIA)).toBe('2026-12-05')
  })

  it('segunda execução no mesmo dia não lista de novo', async () => {
    const t = criarDb(sem(CT_NOMES_DIA))
    const c = criarCliente({ contasBancarias: () => pag([lista(1, 'Banco A')]) })
    await rodar(t.db, c.cliente)
    await rodar(t.db, c.cliente)
    expect(c.listarContasBancarias).toHaveBeenCalledTimes(1)
  })

  it('sem saldo de tempo: não lista e NÃO marca o dia', async () => {
    const t = criarDb(sem(CT_NOMES_DIA))
    const c = criarCliente({ resta: () => RESERVA_SOMBRA_MS })
    await rodar(t.db, c.cliente)
    expect(c.listarContasBancarias).not.toHaveBeenCalled()
    expect(t.ctl.has(CT_NOMES_DIA)).toBe(false)
  })

  it('falha na gravação dos nomes: não chama o relatório, não marca o dia e vira erro do passo (sem nome)', async () => {
    const t = criarDb(sem(CT_NOMES_DIA), { monde_sb_nomes_upsert: () => erroBanco('X_ERRO: Banco A', '22023') })
    const c = criarCliente({ contasBancarias: () => pag([lista(1, 'Banco A')]) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_sb_nomes_operacao_relatorio')).toHaveLength(0)
    expect(t.ctl.has(CT_NOMES_DIA)).toBe(false)
    expect(r.erros.join(' ')).toContain('nomes do dia')
    expect(JSON.stringify(r)).not.toContain('Banco A')
  })

  it('falha do relatório de operações ou da API: o dia não é marcado', async () => {
    const t = criarDb(sem(CT_NOMES_DIA), { monde_sb_nomes_operacao_relatorio: () => erroBanco('RELATORIO_FALHOU: x', '22023') })
    await rodar(t.db, criarCliente({ contasBancarias: () => pag([lista(1, 'Banco A')]) }).cliente)
    expect(t.ctl.has(CT_NOMES_DIA)).toBe(false)
    const t2 = criarDb(sem(CT_NOMES_DIA))
    const r2 = await rodar(t2.db, criarCliente({ centrosCusto: () => new ErroMonde(500, 'cost_centers') }).cliente)
    expect(t2.ctl.has(CT_NOMES_DIA)).toBe(false)
    expect(r2.erros.join(' ')).toContain('nomes do dia')
  })
})

describe('sombra — pessoas', () => {
  it('pede PESSOAS_MAX; sem nome ⇒ sem_nome, 404 ⇒ nao_encontrado, outro erro ⇒ erro; nada entra na fila de contas', async () => {
    const t = criarDb(BASE, {
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)], [uid(911), uid(2)], [uid(912), uid(3)], [uid(913), uid(4)]]),
    })
    const c = criarCliente({
      detalheConta: (id) => id === uid(1) ? detalheComNomes(id) : id === uid(2) ? detalheApi(id) : id === uid(3) ? null : new ErroMonde(500, 'bill'),
    })
    const r = await rodar(t.db, c.cliente)
    expect(PESSOAS_MAX).toBe(40)
    expect(t.de('monde_sb_pessoas_pendentes')[0].args).toEqual({ p_limite: 40 })
    expect(falhasMarcadas(t)).toEqual([
      ['pessoa_nome', 'sem_nome', [uid(911)]],
      ['pessoa_nome', 'nao_encontrado', [uid(912)]],
      ['pessoa_nome', 'erro', [uid(913)]],
    ])
    expect(nomesGravados(t, 'pessoa')).toEqual([[{ id: U_PESSOA, nome: 'PESSOA-SECRETA' }]])
    // gravou como a fila: mesma RPC de upsert do espelho, instante tomado antes do 1º GET, sem excluir a conta do 404
    const up = t.de('monde_ct_contas_detalhe_upsert')
    expect(up).toHaveLength(1)
    expect((up[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(1), uid(2)])
    expect(up[0].args.p_excluidas).toEqual([])
    expect(up[0].args.p_lido_antes_de).toBe(AGORA.toISOString())
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
    expect(t.de('monde_ct_fila_enfileirar')).toHaveLength(0)
    expect(r.sombra.pessoas).toEqual({ lidas: 1, sem_nome: 1, nao_encontradas: 1, erros: 1, pendentes: 9, travadas: 2 })
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('nome que não conseguiu gravar NÃO vira sem_nome nem lida: a pessoa continua pendente', async () => {
    const t = criarDb(BASE, {
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)]]),
      monde_sb_nomes_upsert: (a) => (a.p_tipo === 'pessoa' ? erroBanco('FALHOU_X: y', '22023') : { recebidos: 1 }),
    })
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_sb_pendencia_falha')).toHaveLength(0)
    expect(r.sombra.pessoas.lidas).toBe(0)
    expect(r.sombra.pessoas.sem_nome).toBe(0)
    expect(r.sombra.erros_nome).toEqual({ 'pessoa:FALHOU_X': 1 })
  })

  it('item recusado sozinho pela validação do lote vira erro da PESSOA, nunca fila_falha', async () => {
    const t = criarDb(BASE, {
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)], [uid(911), uid(2)]]),
      monde_ct_contas_detalhe_upsert: (a) => ((a.p_itens as { id: string }[]).some((i) => i.id === uid(1))
        ? erroBanco('CHAVE_DESCONHECIDA: x', '22023') : { atualizadas: 1, excluidas: 0 }),
    })
    const c = criarCliente({
      detalheConta: (id) => (id === uid(2) ? detalheComNomes(id, { person: { id: uid(911), name: 'Outra' } }) : detalheComNomes(id)),
    })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
    expect(falhasMarcadas(t)).toEqual([['pessoa_nome', 'erro', [U_PESSOA]]])
    expect(r.sombra.pessoas.erros).toBe(1)
  })

  it('sem saldo de tempo não roda; orçamento esgotado antes (fila) também não', async () => {
    const t = criarDb(BASE, { monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)]]) })
    await rodar(t.db, criarCliente({ resta: () => RESERVA_SOMBRA_MS }).cliente)
    expect(t.de('monde_sb_pessoas_pendentes')).toHaveLength(0)

    const t2 = criarDb(BASE, { monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)]]) }, fila([1]))
    const r2 = await rodar(t2.db, criarCliente({ detalheConta: () => new OrcamentoEsgotado() }).cliente)
    expect(r2.orcamento_esgotado).toBe(true)
    expect(t2.chamadas.filter((x) => x.fn.startsWith('monde_sb_'))).toHaveLength(0)
  })

  it('gravarLote lançando CONFLITO: as pessoas do lote ganham `erro` e o passo segue sem relançar', async () => {
    const t = criarDb(BASE, {
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(1)], [uid(911), uid(2)]]),
      monde_ct_contas_detalhe_upsert: () => erroBanco('CONFLITO: x', '22023'),
    })
    const c = criarCliente({
      detalheConta: (id) => (id === uid(2) ? detalheComNomes(id, { person: { id: uid(911), name: 'Outra' } }) : detalheComNomes(id)),
    })
    const r = await rodar(t.db, c.cliente)
    expect(falhasMarcadas(t)).toEqual([['pessoa_nome', 'erro', [U_PESSOA, uid(911)]]])
    expect(r.sombra.pessoas.erros).toBe(2)
    expect(r.sombra.pessoas.lidas).toBe(0)
    expect(nomesGravados(t, 'pessoa')).toHaveLength(0)
    expect(t.de('monde_ct_fila_falha')).toHaveLength(0)
    expect(r.erros.join(' ')).toContain('pessoas')
  })

  it('teto por tick: 41 pendentes devolvidos ⇒ só 40 GETs', async () => {
    const itens: [string, string][] = Array.from({ length: PESSOAS_MAX + 1 }, (_, i) => [uid(2000 + i), uid(3000 + i)])
    const t = criarDb(BASE, { monde_sb_pessoas_pendentes: pendPessoas(itens) })
    const c = criarCliente({ detalheConta: (id) => detalheApi(id) })
    await rodar(t.db, c.cliente)
    expect(c.detalheConta).toHaveBeenCalledTimes(PESSOAS_MAX)
  })

  it('sombra em regeneração (ocupada, contagens NULL): fila vazia neste tick, sem erro', async () => {
    const t = criarDb(BASE, { monde_sb_pessoas_pendentes: () => ({ itens: [], pendentes: null, travados: null, ocupada: true }) })
    const c = criarCliente()
    const r = await rodar(t.db, c.cliente)
    expect(r.erros).toEqual([])
    expect(c.detalheConta).not.toHaveBeenCalled()
    expect(r.sombra.pessoas.pendentes).toBeNull()
  })

  it('formato inesperado da RPC vira erro do passo e nada é lido', async () => {
    const t = criarDb(BASE, { monde_sb_pessoas_pendentes: () => ({ itens: [{ pessoa_id: 'x', conta_id: 'y' }], pendentes: 1, travados: 0 }) })
    const c = criarCliente()
    const r = await rodar(t.db, c.cliente)
    expect(r.erros.join(' ')).toContain('pessoas')
    expect(c.detalheConta).not.toHaveBeenCalled()
  })
})

describe('sombra — detalhe de movimentos', () => {
  it('pede MOVIMENTOS_SOMBRA_MAX; grava como as referências (sem dias completos) + nomes; 404 ⇒ nao_encontrado; erro ⇒ erro', async () => {
    const t = criarDb(BASE, { monde_sb_movimentos_pendentes: pendMovs([uid(1), uid(2), uid(3), uid(4)]) })
    const c = criarCliente({
      detalheMov: (id) => id === uid(1) ? movComConta(id) : id === uid(2) ? null : id === uid(3) ? new ErroMonde(500, 'account_movement')
        : { ...movComConta(id), amount: null },
    })
    const r = await rodar(t.db, c.cliente)
    expect(MOVIMENTOS_SOMBRA_MAX).toBe(150)
    expect(t.de('monde_sb_movimentos_pendentes')[0].args).toEqual({ p_limite: 150 })
    const up = t.de('monde_ct_movimentacoes_upsert')
    expect(up).toHaveLength(1)
    expect(up[0].args.p_dias_completos).toBeUndefined()
    expect(up[0].args.p_itens).toEqual([expect.objectContaining({ id: uid(1), conta_bancaria_id: U_BANCO })])
    expect(nomesGravados(t, 'conta_bancaria')).toEqual([[{ id: U_BANCO, nome: 'BANCO-SECRETO' }]])
    expect(falhasMarcadas(t)).toEqual([
      ['movimento_detalhe', 'nao_encontrado', [uid(2)]],
      ['movimento_detalhe', 'erro', [uid(3), uid(4)]],
    ])
    expect(r.sombra.movimentos).toEqual({ lidos: 1, nao_encontrados: 1, erros: 2, pendentes: 11, travados: 1 })
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('lote recusado pela validação: regrava item a item; só o item ruim ganha `erro`, os demais são gravados', async () => {
    const t = criarDb(BASE, {
      monde_sb_movimentos_pendentes: pendMovs([uid(1), uid(2), uid(3)]),
      monde_ct_movimentacoes_upsert: (a) => ((a.p_itens as { id: string }[]).some((i) => i.id === uid(2))
        ? erroBanco('CHAVE_DESCONHECIDA: x', '22023') : { inseridas: 1 }),
    })
    const c = criarCliente({ detalheMov: (id) => movComConta(id) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_movimentacoes_upsert').map((x) => (x.args.p_itens as { id: string }[]).map((i) => i.id)))
      .toEqual([[uid(1), uid(2), uid(3)], [uid(1)], [uid(2)], [uid(3)]])
    expect(falhasMarcadas(t)).toEqual([['movimento_detalhe', 'erro', [uid(2)]]])
    expect(r.sombra.movimentos.lidos).toBe(2)
    expect(r.sombra.movimentos.erros).toBe(1)
    expect(nomesGravados(t, 'conta_bancaria')).toHaveLength(1)
  })

  it('lote recusado por erro que não é de validação (CONFLITO): todos os ids do lote ganham `erro` e o passo encerra sem lançar', async () => {
    const t = criarDb(BASE, {
      monde_sb_movimentos_pendentes: pendMovs([uid(1), uid(2), uid(3)]),
      monde_ct_movimentacoes_upsert: () => erroBanco('CONFLITO: x', '22023'),
    })
    const c = criarCliente({ detalheMov: (id) => movComConta(id) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(1)
    expect(falhasMarcadas(t)).toEqual([['movimento_detalhe', 'erro', [uid(1), uid(2), uid(3)]]])
    expect(r.sombra.movimentos.lidos).toBe(0)
    expect(r.erros.join(' ')).toContain('movimentos da sombra')
  })

  it('teto por tick: 151 pendentes devolvidos ⇒ só 150 GETs', async () => {
    const ids = Array.from({ length: MOVIMENTOS_SOMBRA_MAX + 1 }, (_, i) => uid(4000 + i))
    const t = criarDb(BASE, { monde_sb_movimentos_pendentes: pendMovs(ids) })
    const c = criarCliente({ detalheMov: (id) => movComConta(id) })
    await rodar(t.db, c.cliente)
    expect(c.detalheMovimentacao).toHaveBeenCalledTimes(MOVIMENTOS_SOMBRA_MAX)
  })

  it('respeita a reserva final: para (sem marcar orçamento esgotado) quando o saldo chega em RESERVA_SOMBRA_MS', async () => {
    const t = criarDb(BASE, { monde_sb_movimentos_pendentes: pendMovs([uid(1), uid(2), uid(3), uid(4), uid(5)]) })
    let gets = 0
    const c = criarCliente({ detalheMov: (id) => { gets++; return movComConta(id) }, resta: () => (gets >= 2 ? RESERVA_SOMBRA_MS : 120_000) })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheMovimentacao).toHaveBeenCalledTimes(2)
    expect(r.orcamento_esgotado).toBe(false)
    expect((t.de('monde_ct_movimentacoes_upsert')[0].args.p_itens as unknown[]).length).toBe(2)
  })

  it('sem saldo de tempo não roda', async () => {
    const t = criarDb(BASE, { monde_sb_movimentos_pendentes: pendMovs([uid(1)]) })
    await rodar(t.db, criarCliente({ resta: () => RESERVA_SOMBRA_MS }).cliente)
    expect(t.de('monde_sb_movimentos_pendentes')).toHaveLength(0)
  })

  it('OrcamentoEsgotado no meio: grava o que já baixou e marca as falhas conhecidas antes de sair', async () => {
    const t = criarDb(BASE, { monde_sb_movimentos_pendentes: pendMovs([uid(1), uid(2), uid(3)]) })
    const c = criarCliente({ detalheMov: (id) => id === uid(1) ? movComConta(id) : id === uid(2) ? null : new OrcamentoEsgotado() })
    const r = await rodar(t.db, c.cliente)
    expect(r.orcamento_esgotado).toBe(true)
    expect(t.de('monde_ct_movimentacoes_upsert')).toHaveLength(1)
    expect(falhasMarcadas(t)).toEqual([['movimento_detalhe', 'nao_encontrado', [uid(2)]]])
  })
})

describe('sombra — vendas ausentes (operação da venda)', () => {
  const pendVendas = (ids: string[]) => () => ({ itens: ids.map((id) => ({ sale_id: id })), pendentes: ids.length + 3, travados: 2 })
  const vendaApi = (id: string, numero: unknown, operation?: unknown) => ({
    detalhe: { id, sale_number: numero },
    raw: { id, sale_number: numero, ...(operation === undefined ? {} : { operation }) },
  })
  const OP = { id: U_OPER, name: 'OPERACAO-SECRETA' }
  const itensUpsert = (t: ReturnType<typeof criarDb>) => t.de('monde_sb_vendas_operacao_upsert').map((x) => x.args.p_itens)

  it('caminho feliz: pede VENDAS_AUSENTES_MAX; grava {sale_id, venda_numero, operacao_id} (objeto ou id puro), nomeia a operação e resume só contagens', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2)]) })
    const c = criarCliente({
      detalheVenda: (id) => id === uid(1) ? vendaApi(id, '12345', OP) : vendaApi(id, '678', U_OPER),
    })
    const r = await rodar(t.db, c.cliente)
    expect(VENDAS_AUSENTES_MAX).toBe(20)
    expect(t.de('monde_sb_vendas_ausentes_pendentes')[0].args).toEqual({ p_limite: 20 })
    expect(c.detalheVenda).toHaveBeenCalledTimes(2)
    expect(itensUpsert(t)).toEqual([[
      { sale_id: uid(1), venda_numero: '12345', operacao_id: U_OPER },
      { sale_id: uid(2), venda_numero: '678', operacao_id: U_OPER },
    ]])
    expect(nomesGravados(t, 'operacao')).toEqual([[{ id: U_OPER, nome: 'OPERACAO-SECRETA' }]])
    expect(falhasMarcadas(t)).toEqual([])
    expect(r.sombra.vendas).toEqual({ lidas: 2, sem_operacao: 0, nao_encontradas: 0, erros: 0, pendentes: 5, travadas: 2 })
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('venda sem operação no detalhe (ausente, null ou {id: null}) é gravada com operacao_id null — dado, não erro', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]) })
    const c = criarCliente({
      detalheVenda: (id) => id === uid(1) ? vendaApi(id, '1') : id === uid(2) ? vendaApi(id, '2', null) : vendaApi(id, '3', { id: null, name: null }),
    })
    const r = await rodar(t.db, c.cliente)
    expect(itensUpsert(t)).toEqual([[
      { sale_id: uid(1), venda_numero: '1', operacao_id: null },
      { sale_id: uid(2), venda_numero: '2', operacao_id: null },
      { sale_id: uid(3), venda_numero: '3', operacao_id: null },
    ]])
    expect(nomesGravados(t, 'operacao')).toEqual([])
    expect(falhasMarcadas(t)).toEqual([])
    expect(r.sombra.vendas).toMatchObject({ lidas: 3, sem_operacao: 3, erros: 0, nao_encontradas: 0 })
    expect(r.erros).toEqual([])
  })

  it('404 ⇒ nao_encontrado; erro HTTP persistente, corpo fora da forma, sale_number vazio e operation inválida ⇒ erro; as boas são gravadas', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3), uid(4), uid(5), uid(6)]) })
    const c = criarCliente({
      detalheVenda: (id) => id === uid(1) ? vendaApi(id, '1', OP)
        : id === uid(2) ? new ErroMonde(404, 'sale')
          : id === uid(3) ? new ErroMonde(400, 'sale')
            : id === uid(4) ? new ErroFormato('[monde:sale] formato inesperado')
              : id === uid(5) ? vendaApi(id, '  ', OP)
                : vendaApi(id, '6', { id: 'nao-e-uuid', name: 'OPERACAO-SECRETA' }),
    })
    const r = await rodar(t.db, c.cliente)
    expect(itensUpsert(t)).toEqual([[{ sale_id: uid(1), venda_numero: '1', operacao_id: U_OPER }]])
    expect(falhasMarcadas(t)).toEqual([
      ['venda_operacao', 'nao_encontrado', [uid(2)]],
      ['venda_operacao', 'erro', [uid(3), uid(4), uid(5), uid(6)]],
    ])
    expect(r.sombra.vendas).toMatchObject({ lidas: 1, nao_encontradas: 1, erros: 4 })
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('lote recusado pela validação: regrava item a item; só o item ruim ganha `erro`, os demais são gravados', async () => {
    const t = criarDb(BASE, {
      monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]),
      monde_sb_vendas_operacao_upsert: (a) => ((a.p_itens as { sale_id: string }[]).some((i) => i.sale_id === uid(2))
        ? erroBanco('CHAVE_DESCONHECIDA: x', '22023') : { recebidos: 1 }),
    })
    const c = criarCliente({ detalheVenda: (id) => vendaApi(id, id === uid(3) ? '3' : '1', id === uid(3) ? null : OP) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_sb_vendas_operacao_upsert').map((x) => (x.args.p_itens as { sale_id: string }[]).map((i) => i.sale_id)))
      .toEqual([[uid(1), uid(2), uid(3)], [uid(1)], [uid(2)], [uid(3)]])
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'erro', [uid(2)]]])
    expect(r.sombra.vendas).toMatchObject({ lidas: 2, sem_operacao: 1, erros: 1 })
    expect(nomesGravados(t, 'operacao')).toHaveLength(1)
  })

  it('erro geral do lote (CONFLITO): todas as vendas do lote ganham `erro`, o passo encerra sem lançar e não tenta item a item', async () => {
    const t = criarDb(BASE, {
      monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]),
      monde_sb_vendas_operacao_upsert: () => erroBanco('CONFLITO: x', '22023'),
    })
    const c = criarCliente({ detalheVenda: (id) => vendaApi(id, '1', OP) })
    const r = await rodar(t.db, c.cliente)
    expect(t.de('monde_sb_vendas_operacao_upsert')).toHaveLength(1)
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'erro', [uid(1), uid(2), uid(3)]]])
    expect(r.sombra.vendas).toMatchObject({ lidas: 0, erros: 3 })
    expect(r.erros.join(' ')).toContain('vendas ausentes')
    expect(JSON.stringify(r)).not.toContain('SECRET')
  })

  it('erro de conexão no upsert (sem SQLSTATE de validação): idem — `erro` para o lote e o passo encerra', async () => {
    const t = criarDb(BASE, {
      monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2)]),
      monde_sb_vendas_operacao_upsert: () => erroBanco('connection reset', '57P01'),
    })
    const r = await rodar(t.db, criarCliente({ detalheVenda: (id) => vendaApi(id, '1', OP) }).cliente)
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'erro', [uid(1), uid(2)]]])
    expect(r.sombra.vendas.erros).toBe(2)
  })

  it('OrcamentoEsgotado no meio: grava o que já baixou, marca só as falhas conhecidas (a venda interrompida não ganha tentativa)', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]) })
    const c = criarCliente({ detalheVenda: (id) => id === uid(1) ? vendaApi(id, '1', OP) : id === uid(2) ? new ErroMonde(404, 'sale') : new OrcamentoEsgotado() })
    const r = await rodar(t.db, c.cliente)
    expect(r.orcamento_esgotado).toBe(true)
    expect(itensUpsert(t)).toEqual([[{ sale_id: uid(1), venda_numero: '1', operacao_id: U_OPER }]])
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'nao_encontrado', [uid(2)]]])
  })

  it('chave antiga `operation_id` (id puro) vale quando `operation` não vem; inválida ⇒ erro', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]) })
    const c = criarCliente({
      detalheVenda: (id) => {
        const v = vendaApi(id, '1')
        const extra = id === uid(1) ? { operation_id: U_OPER } : id === uid(2) ? { operation: null, operation_id: U_OPER } : { operation_id: 'nao-e-uuid' }
        return { detalhe: v.detalhe, raw: { ...(v.raw as object), ...extra } }
      },
    })
    const r = await rodar(t.db, c.cliente)
    expect(itensUpsert(t)).toEqual([[
      { sale_id: uid(1), venda_numero: '1', operacao_id: U_OPER },
      { sale_id: uid(2), venda_numero: '1', operacao_id: U_OPER },
    ]])
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'erro', [uid(3)]]])
    expect(r.sombra.vendas).toMatchObject({ lidas: 2, sem_operacao: 0, erros: 1 })
  })

  it('nomes ANTES das vendas; nome da operação que não gravou ⇒ essas vendas NÃO são gravadas e ganham `erro` (as sem operação seguem)', async () => {
    const t = criarDb(BASE, {
      monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3)]),
      monde_sb_nomes_upsert: (a) => (a.p_tipo === 'operacao' ? erroBanco('NOME_INVALIDO: OPERACAO-SECRETA', '22023') : { recebidos: 1 }),
    })
    const c = criarCliente({
      detalheVenda: (id) => id === uid(1) ? vendaApi(id, '1', OP) : id === uid(2) ? vendaApi(id, '2', U_OPER) : vendaApi(id, '3'),
    })
    const r = await rodar(t.db, c.cliente)
    // uid(1) e uid(2) apontam para a operação cujo nome não gravou ⇒ bloqueadas; uid(3) (sem operação) é gravada.
    expect(itensUpsert(t)).toEqual([[{ sale_id: uid(3), venda_numero: '3', operacao_id: null }]])
    expect(falhasMarcadas(t)).toEqual([['venda_operacao', 'erro', [uid(1), uid(2)]]])
    expect(r.sombra.vendas).toMatchObject({ lidas: 1, sem_operacao: 1, erros: 2 })
    expect(JSON.stringify(r)).not.toContain('SECRET')
    const ordem = t.chamadas.map((x) => x.fn)
    expect(ordem.indexOf('monde_sb_nomes_upsert')).toBeLessThan(ordem.indexOf('monde_sb_vendas_operacao_upsert'))
  })

  it('nome gravado: vendas gravadas depois dele (ordem nomes → vendas) e todas entram', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1)]) })
    await rodar(t.db, criarCliente({ detalheVenda: (id) => vendaApi(id, '1', OP) }).cliente)
    const ordem = t.chamadas.map((x) => x.fn)
    expect(ordem.indexOf('monde_sb_nomes_upsert')).toBeGreaterThan(-1)
    expect(ordem.indexOf('monde_sb_nomes_upsert')).toBeLessThan(ordem.indexOf('monde_sb_vendas_operacao_upsert'))
    expect(itensUpsert(t)).toHaveLength(1)
  })

  it('respeita a reserva: para (sem marcar orçamento esgotado) ao chegar em RESERVA_SOMBRA_MS; sem saldo nem consulta a fila', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1), uid(2), uid(3), uid(4)]) })
    let gets = 0
    const c = criarCliente({ detalheVenda: (id) => { gets++; return vendaApi(id, '1', OP) }, resta: () => (gets >= 2 ? RESERVA_SOMBRA_MS : 120_000) })
    const r = await rodar(t.db, c.cliente)
    expect(c.detalheVenda).toHaveBeenCalledTimes(2)
    expect(r.orcamento_esgotado).toBe(false)
    expect((itensUpsert(t)[0] as unknown[]).length).toBe(2)

    const t2 = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas([uid(1)]) })
    await rodar(t2.db, criarCliente({ resta: () => RESERVA_SOMBRA_MS }).cliente)
    expect(t2.de('monde_sb_vendas_ausentes_pendentes')).toHaveLength(0)
  })

  it('teto por tick: mais que VENDAS_AUSENTES_MAX devolvidos ⇒ só VENDAS_AUSENTES_MAX GETs', async () => {
    const ids = Array.from({ length: VENDAS_AUSENTES_MAX + 1 }, (_, i) => uid(5000 + i))
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: pendVendas(ids) })
    const c = criarCliente({ detalheVenda: (id) => vendaApi(id, '1', OP) })
    await rodar(t.db, c.cliente)
    expect(c.detalheVenda).toHaveBeenCalledTimes(VENDAS_AUSENTES_MAX)
  })

  it('formato inesperado da fila (itens sem uuid, pendentes não numérico, itens não-lista): erro, nenhum GET, nada marcado', async () => {
    const formatos: unknown[] = [
      { itens: [{ sale_id: 'x' }], pendentes: 1, travados: 0 },
      { itens: [{ id: uid(1) }], pendentes: 1, travados: 0 },
      { itens: [], pendentes: 'a', travados: 0 },
      { itens: [], pendentes: 0 },
      { itens: 'x', pendentes: 0, travados: 0 },
      null,
    ]
    for (const f of formatos) {
      const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: () => f })
      const c = criarCliente()
      const r = await rodar(t.db, c.cliente)
      expect(r.erros.join(' ')).toContain('vendas ausentes: monde_sb_vendas_ausentes_pendentes devolveu formato inesperado')
      expect(c.detalheVenda).not.toHaveBeenCalled()
      expect(t.de('monde_sb_pendencia_falha')).toHaveLength(0)
      expect(t.de('monde_sb_vendas_operacao_upsert')).toHaveLength(0)
    }
  })

  it('banco ocupado (pendentes/travados null): fila vazia neste tick, sem erro', async () => {
    const t = criarDb(BASE, { monde_sb_vendas_ausentes_pendentes: () => ({ itens: [], pendentes: null, travados: null, ocupada: true }) })
    const r = await rodar(t.db, criarCliente().cliente)
    expect(r.erros).toEqual([])
    expect(r.sombra.vendas).toMatchObject({ lidas: 0, pendentes: null, travadas: null })
  })

  it('ordem: pessoas → vendas ausentes → movimentos da sombra', async () => {
    const t = criarDb(BASE, {
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(2)]]),
      monde_sb_vendas_ausentes_pendentes: pendVendas([uid(7)]),
      monde_sb_movimentos_pendentes: pendMovs([uid(5)]),
    })
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id), detalheVenda: (id) => vendaApi(id, '1', OP), detalheMov: (id) => movComConta(id) })
    await rodar(t.db, c.cliente)
    const ordem = t.chamadas.map((x) => x.fn)
    const i = (fn: string) => ordem.indexOf(fn)
    expect(i('monde_sb_pessoas_pendentes')).toBeLessThan(i('monde_sb_vendas_ausentes_pendentes'))
    expect(i('monde_sb_vendas_ausentes_pendentes')).toBeLessThan(i('monde_sb_movimentos_pendentes'))
  })
})

describe('sombra — ordem dos passos', () => {
  it('depois da fila e dos soltos, antes da poda: nomes do dia → pessoas → movimentos', async () => {
    const t = criarDb(sem(CT_NOMES_DIA, CT_PODA_DIA), {
      monde_ct_movimentos_sem_detalhe: () => [{ id: uid(8), data: HOJE }],
      monde_sb_pessoas_pendentes: pendPessoas([[U_PESSOA, uid(2)]]),
      monde_sb_movimentos_pendentes: pendMovs([uid(5)]),
    }, fila([1]))
    const c = criarCliente({ detalheConta: (id) => detalheComNomes(id), detalheMov: (id) => movComConta(id) })
    await rodar(t.db, c.cliente)
    const ordem = t.chamadas.map((x) => x.fn)
    const i = (fn: string) => ordem.indexOf(fn)
    expect(i('monde_ct_fila_proximos')).toBeGreaterThan(-1)
    expect(i('monde_ct_fila_proximos')).toBeLessThan(i('monde_ct_movimentos_sem_detalhe'))
    expect(i('monde_ct_movimentos_sem_detalhe')).toBeLessThan(i('monde_sb_nomes_operacao_relatorio'))
    expect(i('monde_sb_nomes_operacao_relatorio')).toBeLessThan(i('monde_sb_pessoas_pendentes'))
    expect(i('monde_sb_pessoas_pendentes')).toBeLessThan(i('monde_sb_movimentos_pendentes'))
    expect(i('monde_sb_movimentos_pendentes')).toBeLessThan(i('monde_ct_podar'))
  })
})

describe('carga avulsa anterior a 2024-01 (contas-anterior, D9)', () => {
  const numerosDo = (...n: string[]): Handler => () => ({ numeros: n, total: n.length })
  const rodarAnterior = (db: MondeDb, cliente: ClienteMonde, paginas?: number) =>
    executarCargaContasAnterior({ db, cliente, paginas, agora })
  const comNome = (id: string) => ({ ...detalheApi(id), person: { id: uid(900), name: 'PESSOA-SECRETA' } })

  it('filtra pelos números (trim), lê só o detalhe dos achados e NUNCA grava lista nem fila', async () => {
    const t = criarDb({ ...BASE, [CT_ANTERIOR]: '' }, { monde_sb_operacao_numeros: numerosDo(' 2 ') })
    const c = criarCliente({
      contas: (f) => (f.dateFrom === '2022-10-01' ? pag([contaApi(1), contaApi(2, { number: ' 2' }), contaApi(3)]) : pag([])),
      detalheConta: comNome,
    })
    const r = await rodarAnterior(t.db, c.cliente)
    expect(c.detalheConta.mock.calls.map((x) => x[0])).toEqual([uid(2)])
    expect(c.listarContas.mock.calls[0][0]).toEqual({ status: ['settled'], dateField: 'settlement_date', dateFrom: '2022-10-01', dateTo: expect.any(String) })
    expect((t.de('monde_ct_contas_detalhe_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(2)])
    expect(t.de('monde_ct_contas_lista_upsert')).toHaveLength(0)
    expect(t.de('monde_ct_fila_enfileirar')).toHaveLength(0)
    expect(t.de('monde_ct_fila_proximos')).toHaveLength(0)
    expect(t.de('monde_sb_operacao_numeros')[0].args).toEqual({ p_de: '2022-10-01', p_ate: '2024-01-01' })
    expect(r).toMatchObject({ achadas: 1, lidas: 1, excluidas: 0, falhas: 0, numeros_total: 1, concluido: true, paginas_lista: 15 })
  })

  it('nomes gravados (pessoa → Operação) e a resposta/estado nunca levam nome', async () => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1') })
    const c = criarCliente({ contas: (f) => (f.dateFrom === '2022-10-01' ? pag([contaApi(1)]) : pag([])), detalheConta: comNome })
    const r = await rodarAnterior(t.db, c.cliente)
    expect(t.de('monde_sb_nomes_upsert').map((x) => [x.args.p_tipo, x.args.p_itens])).toEqual([['pessoa', [{ id: uid(900), nome: 'PESSOA-SECRETA' }]]])
    expect(JSON.stringify(r)).not.toContain('SECRET')
    expect(JSON.stringify(t.de('monde_ct_contas_detalhe_upsert'))).not.toContain('SECRET')
  })

  it('resume do cursor gravado (mês + cursor da próxima página)', async () => {
    const t = criarDb({ ...BASE, [CT_ANTERIOR]: JSON.stringify({ mes: '2023-03', cursor: 'c9' }) }, { monde_sb_operacao_numeros: numerosDo('1') })
    const c = criarCliente({ contas: () => pag([]) })
    await rodarAnterior(t.db, c.cliente)
    expect(c.listarContas.mock.calls[0][0]).toMatchObject({ dateFrom: '2023-03-01' })
    expect(c.listarContas.mock.calls[0][1]).toBe('c9')
    expect(c.listarContas.mock.calls[1][1]).toBeNull() // mês seguinte recomeça sem cursor
  })

  it('teto de páginas: para, grava o cursor da próxima página e não marca concluído', async () => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1') })
    let n = 0
    const c = criarCliente({ contas: () => pag([], `c${++n}`) })
    const r = await rodarAnterior(t.db, c.cliente, 2)
    expect(c.listarContas).toHaveBeenCalledTimes(2)
    expect(JSON.parse(t.ctl.get(CT_ANTERIOR) as string)).toEqual({ mes: '2022-10', cursor: 'c2' })
    expect(r).toMatchObject({ paginas_lista: 2, mes: '2022-10', concluido: false })
  })

  it('marca `concluido` depois de 2023-12; chamada seguinte não lista nada nem consulta números', async () => {
    const t = criarDb({ ...BASE, [CT_ANTERIOR]: JSON.stringify({ mes: '2023-12', cursor: null }) }, { monde_sb_operacao_numeros: numerosDo('1') })
    const c = criarCliente({ contas: () => pag([]) })
    const r = await rodarAnterior(t.db, c.cliente)
    expect(r.concluido).toBe(true)
    expect(t.ctl.get(CT_ANTERIOR)).toBe('concluido')
    const t2 = criarDb(t.ctl.size ? Object.fromEntries(t.ctl) : BASE)
    const c2 = criarCliente()
    const r2 = await rodarAnterior(t2.db, c2.cliente)
    expect(r2).toMatchObject({ concluido: true, paginas_lista: 0 })
    expect(c2.listarContas).not.toHaveBeenCalled()
    expect(t2.de('monde_sb_operacao_numeros')).toHaveLength(0)
  })

  it('orçamento esgotado grava o que já baixou, devolve parcial (sem erro) e não avança o estado', async () => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1', '2', '3') })
    let n = 0
    const c = criarCliente({
      contas: () => pag([contaApi(1), contaApi(2), contaApi(3)]),
      detalheConta: (id) => (++n === 3 ? new OrcamentoEsgotado() : comNome(id)),
    })
    const r = await rodarAnterior(t.db, c.cliente)
    expect(r.orcamento_esgotado).toBe(true)
    expect(r.concluido).toBe(false)
    expect((t.de('monde_ct_contas_detalhe_upsert')[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([uid(1), uid(2)])
    expect(t.ctl.has(CT_ANTERIOR)).toBe(false)
  })

  it('404 ⇒ excluída; validação ⇒ falha: grava o resto, NÃO avança o estado (nem concluído) e avisa em `erros`', async () => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1', '2', '3') })
    const c = criarCliente({
      contas: (f) => (f.dateFrom === '2022-10-01' ? pag([contaApi(1), contaApi(2), contaApi(3)], 'c1') : pag([])),
      detalheConta: (id) => (id === uid(1) ? null : id === uid(2) ? { ...detalheApi(id), transaction_kind: 'x' } : detalheApi(id)),
    })
    const r = await rodarAnterior(t.db, c.cliente)
    expect(r).toMatchObject({ achadas: 3, lidas: 1, excluidas: 1, falhas: 1, concluido: false })
    expect(r.erros).toEqual(['detalhe de 1 conta(s) falhou; a página será relida — estado não avançou'])
    expect(t.ctl.has(CT_ANTERIOR)).toBe(false)
    expect(c.listarContas).toHaveBeenCalledTimes(1) // não segue para a próxima página nem para o mês seguinte
  })

  it('falha de detalhe por HTTP persistente e por formato também trava a página', async () => {
    for (const falha of [new ErroMonde(400, 'bill'), new ErroFormato('[monde:bill] formato inesperado')]) {
      const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1', '2') })
      const c = criarCliente({
        contas: (f) => (f.dateFrom === '2022-10-01' ? pag([contaApi(1), contaApi(2)]) : pag([])),
        detalheConta: (id) => (id === uid(1) ? falha : detalheApi(id)),
      })
      const r = await rodarAnterior(t.db, c.cliente)
      expect(r.erros).toHaveLength(1)
      expect(r.concluido).toBe(false)
      expect(t.ctl.has(CT_ANTERIOR)).toBe(false)
    }
  })

  it('página só com 404 (excluída é dado) e sem falha avança o estado normalmente', async () => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: numerosDo('1', '2') })
    const c = criarCliente({
      contas: (f) => (f.dateFrom === '2022-10-01' ? pag([contaApi(1), contaApi(2)], 'c1') : pag([])),
      detalheConta: (id) => (id === uid(1) ? null : detalheApi(id)),
    })
    const r = await rodarAnterior(t.db, c.cliente, 1)
    expect(r).toMatchObject({ achadas: 2, lidas: 1, excluidas: 1, falhas: 0, erros: [] })
    expect(JSON.parse(t.ctl.get(CT_ANTERIOR) as string)).toEqual({ mes: '2022-10', cursor: 'c1' })
  })

  it.each([
    ['json inválido', 'isto-nao-e-json'],
    ['mês antes da faixa', JSON.stringify({ mes: '2022-09', cursor: null })],
    ['mês depois da faixa', JSON.stringify({ mes: '2024-01', cursor: null })],
    ['sem mês', JSON.stringify({ cursor: 'c' })],
  ])('estado `ct_anterior` presente mas inválido (%s): erro de conteúdo, não lista, não consulta números e não grava estado', async (_nome, estado) => {
    const t = criarDb({ ...BASE, [CT_ANTERIOR]: estado }, { monde_sb_operacao_numeros: numerosDo('1') })
    const c = criarCliente()
    const r = await rodarAnterior(t.db, c.cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.concluido).toBe(false)
    expect(c.listarContas).not.toHaveBeenCalled()
    expect(t.de('monde_sb_operacao_numeros')).toHaveLength(0)
    expect(t.ctl.get(CT_ANTERIOR)).toBe(estado)
    expect(t.de('monde_ct_controle_gravar')).toHaveLength(0)
  })

  it.each([
    ['total 0', () => ({ numeros: [], total: 0 })],
    ['total diverge da lista', () => ({ numeros: ['1', '2'], total: 3 })],
    ['formato inesperado', () => ({ numeros: 'x' })],
    ['sem total', () => ({ numeros: ['1'] })],
  ])('numeros do robô inválidos (%s): erro de conteúdo, não lista, não avança nem conclui', async (_nome, handler) => {
    const t = criarDb(BASE, { monde_sb_operacao_numeros: handler })
    const c = criarCliente()
    const r = await rodarAnterior(t.db, c.cliente)
    expect(r.erros).toHaveLength(1)
    expect(r.concluido).toBe(false)
    expect(c.listarContas).not.toHaveBeenCalled()
    expect(t.ctl.has(CT_ANTERIOR)).toBe(false)
  })
})
