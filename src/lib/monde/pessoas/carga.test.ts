import { describe, it, expect, vi } from 'vitest'

// carga.ts importa `client` (server-only) — mock vazio, como em demonstrativo/carga.test.ts.
vi.mock('server-only', () => ({}))

import { OrcamentoEsgotado, ErroMonde, ErroTransitorio, ErroFormato, type ClienteMonde } from '../client'
import type { MondeDb } from '../ingest'
import {
  executarCargaPessoas, mapearPessoa, instanteDeControle,
  CONTROLE_PESSOA_PASSADA, CONTROLE_PESSOA_CURSOR, CONTROLE_PESSOA_PAGINAS, CONTROLE_PESSOA_INICIADA_EM,
  CONTROLE_PESSOA_COMPLETA_EM, CONTROLE_PESSOA_ENCOLHEU_EM,
} from './carga'

const AGORA = new Date('2026-12-21T15:00:00Z')
const UUID = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const CIDADE = UUID(900)
const SEGREDO = 'NOME-SECRETO-DA-PESSOA'
const CURSOR_SECRETO = 'Q1VSU09SLVNFQ1JFVE8='

type Pagina = { data: unknown[]; pagination: { has_next_page: boolean; next_cursor: string | null } }
const pag = (data: unknown[], proximo: string | null = null): Pagina => ({ data, pagination: { has_next_page: proximo !== null, next_cursor: proximo } })

function pessoa(n: number, over: Record<string, unknown> = {}) {
  return {
    id: UUID(n), code: 1000 + n, person_kind: 'company', name: `${SEGREDO} ${n}`, legal_name: 'RAZAO LTDA', cpf_cnpj: '12.345.678/0001-90',
    email: 'a@b.com', phone_number: '1133334444', mobile_number: null, rg_ie: '123456', city_inscription: '777',
    created_at: '2025-01-02T10:00:00', address: { street: 'Rua A', street_number: '10', additional_info: null, neighborhood: 'Centro', postal_code: '01000-000', city: { id: CIDADE } },
    // campos que NUNCA podem sair:
    passport: 'XX123', birth_date: '1980-01-01', gender: 'f', mother_name: 'MAE', notes: 'obs',
    ...over,
  }
}

type Handler = (args: Record<string, unknown>) => unknown
function criarDb(inicial: Record<string, string> = {}, handlers: Record<string, Handler> = {}) {
  const controle = new Map(Object.entries(inicial))
  const chamadas: { fn: string; args: Record<string, unknown> }[] = []
  const db: MondeDb = {
    rpc: async (fn, args = {}) => {
      chamadas.push({ fn, args })
      if (handlers[fn]) {
        const r = handlers[fn](args)
        return r instanceof Error ? { data: null, error: { message: r.message } } : { data: r, error: null }
      }
      switch (fn) {
        case 'monde_ingest_control_get': return { data: controle.get(String(args.p_chave)) ?? null, error: null }
        case 'monde_ingest_control_set': controle.set(String(args.p_chave), String(args.p_valor)); return { data: null, error: null }
        case 'monde_pessoa_pendencias': return { data: { ids: [], total: 0 }, error: null }
        case 'monde_cidade_pendentes': return { data: { ids: [], total: 0 }, error: null }
        case 'monde_cidade_gravar': {
          const itens = args.p_itens as Record<string, unknown>[]
          const aus = itens.filter((i) => i.ausente === true).length
          return { data: { gravadas: itens.length - aus, ausentes: aus }, error: null }
        }
        case 'monde_pessoa_gravar': {
          const n = (args.p_itens as unknown[]).length
          return { data: { gravados: n, novos: n, mudados: 0, inalterados: 0 }, error: null }
        }
        case 'monde_pessoa_aplicar': return { data: { novos: 0, mudados: 0, inalterados: 0, removidos: 0, pendencias_limpas: 0 }, error: null }
        case 'monde_pessoa_fechar_passada': return { data: { situacao: 'ok', removidos: 0, faltaram: 0, vistos: 3, total: 3, vinculos: { situacao: 'ok' } }, error: null }
        default: return { data: null, error: { message: `rpc inesperada ${fn}` } }
      }
    },
  }
  const de = (fn: string) => chamadas.filter((c) => c.fn === fn)
  return { db, controle, chamadas, de }
}

interface ClienteFalso {
  lista?: (cursor: string | null) => Pagina | Error
  porId?: (id: string) => Record<string, unknown> | null | Error
  cidade?: (id: string) => Record<string, unknown> | null | Error
  resta?: () => number
}
function criarCliente(f: ClienteFalso = {}) {
  const lista = vi.fn(async (cursor: string | null) => {
    const r = (f.lista ?? (() => pag([])))(cursor)
    if (r instanceof Error) throw r
    return r
  })
  const porId = vi.fn(async (id: string) => {
    const r = (f.porId ?? (() => null))(id)
    if (r instanceof Error) throw r
    return r
  })
  const cidade = vi.fn(async (id: string) => {
    const r = (f.cidade ?? (() => null))(id)
    if (r instanceof Error) throw r
    return r
  })
  const cliente = { listarPessoas: lista, pessoaPorId: porId, cidade, restaMs: f.resta ?? (() => 170_000) } as unknown as ClienteMonde
  return { cliente, lista, porId, cidade }
}

const rodar = (db: MondeDb, cliente: ClienteMonde) => executarCargaPessoas({ db, cliente, agora: () => AGORA })

describe('mapearPessoa — lista fechada (D2)', () => {
  it('mapeia só as 18 chaves e nunca vaza passaporte, nascimento, gênero, mãe ou observações', () => {
    const m = mapearPessoa(pessoa(1))!
    expect(Object.keys(m).sort()).toEqual([
      'bairro', 'celular', 'cep', 'cidade_id', 'codigo', 'complemento', 'criado_em', 'documento', 'email', 'endereco', 'id',
      'inscricao_estadual', 'inscricao_municipal', 'nome', 'numero', 'razao_social', 'telefone', 'tipo',
    ])
    expect(JSON.stringify(m)).not.toMatch(/XX123|1980|MAE|obs/)
    expect(m).toMatchObject({ id: UUID(1), codigo: 1001, tipo: 'company', documento: '12.345.678/0001-90', cidade_id: CIDADE, inscricao_estadual: '123456', celular: null, complemento: null })
  })
  it('IE só de PJ: em PF o rg_ie é RG e fica fora', () => {
    expect(mapearPessoa(pessoa(1, { person_kind: 'individual', rg_ie: '12.345.678-9' }))!.inscricao_estadual).toBeNull()
  })
  it('sem id ou sem name ⇒ null; endereço ausente ⇒ campos nulos; uuid/data inválidos viram null', () => {
    expect(mapearPessoa({ ...pessoa(1), id: undefined })).toBeNull()
    expect(mapearPessoa({ ...pessoa(1), name: null })).toBeNull()
    expect(mapearPessoa({ ...pessoa(1), name: '  ' })).toBeNull()
    expect(mapearPessoa(pessoa(1, { address: null }))).toMatchObject({ endereco: null, cep: null, cidade_id: null })
    const m = mapearPessoa(pessoa(1, { created_at: 'ontem', code: 'abc', address: { city: { id: 'nao-uuid' } } }))!
    expect(m).toMatchObject({ criado_em: null, codigo: null, cidade_id: null })
  })
  it('id fora da forma uuid ⇒ null (o banco recusaria o lote inteiro)', () => {
    expect(mapearPessoa({ ...pessoa(1), id: 'abc-123' })).toBeNull()
  })
  it('texto que chega como número (rua, CEP, documento, telefone) é coagido — a pessoa não cai fora', () => {
    const m = mapearPessoa(pessoa(1, { cpf_cnpj: 12345678000190, phone_number: 1133334444, address: { street_number: 120, postal_code: 1310100 } }))
    expect(m).toMatchObject({ documento: '12345678000190', telefone: '1133334444', numero: '120', cep: '1310100' })
  })
})

describe('passo 1 — pendências do webhook', () => {
  it('relê cada id, aplica itens e excluídos (404) com o início da leitura', async () => {
    const { db, de } = criarDb({}, { monde_pessoa_pendencias: () => ({ ids: [UUID(1), UUID(2)], total: 2 }) })
    const { cliente, porId } = criarCliente({ porId: (id) => (id === UUID(1) ? pessoa(1) : null) })
    const r = await rodar(db, cliente)
    expect(porId).toHaveBeenCalledTimes(2)
    const a = de('monde_pessoa_aplicar')
    expect(a).toHaveLength(1)
    expect(a[0].args).toMatchObject({ p_excluidos: [UUID(2)], p_inicio_leitura: AGORA.toISOString() })
    expect((a[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([UUID(1)])
    expect(r.webhook).toEqual({ pendentes: 2, lidos: 1, excluidos: 1, ignorados: 0 })
    expect(r.erros).toEqual([])
  })
  it('orçamento esgotado no meio: aplica o que leu e para o tick', async () => {
    const { db, de } = criarDb({}, { monde_pessoa_pendencias: () => ({ ids: [UUID(1), UUID(2)], total: 2 }) })
    const { cliente, porId, lista } = criarCliente({ porId: (id) => (id === UUID(1) ? pessoa(1) : new OrcamentoEsgotado()) })
    const r = await rodar(db, cliente)
    expect(porId).toHaveBeenCalledTimes(2)
    expect((de('monde_pessoa_aplicar')[0].args.p_itens as unknown[])).toHaveLength(1)
    expect(r.orcamento_esgotado).toBe(true)
    expect(lista).not.toHaveBeenCalled()
  })
  it('item sem nome: sai da fila como excluído, contado em ignorados, com UMA linha de erro só com o id (antes: erro eterno)', async () => {
    const { db, de } = criarDb({}, { monde_pessoa_pendencias: () => ({ ids: [UUID(1), UUID(2)], total: 2 }) })
    const { cliente } = criarCliente({ porId: (id) => (id === UUID(1) ? pessoa(1, { name: null }) : pessoa(2)) })
    const r = await rodar(db, cliente)
    const a = de('monde_pessoa_aplicar')
    expect(a).toHaveLength(1)
    expect(a[0].args.p_excluidos).toEqual([UUID(1)])
    expect((a[0].args.p_itens as { id: string }[]).map((i) => i.id)).toEqual([UUID(2)])
    expect(r.webhook).toEqual({ pendentes: 2, lidos: 1, excluidos: 0, ignorados: 1 })
    expect(r.erros).toHaveLength(1)
    expect(r.erros[0]).toContain(UUID(1))
    expect(r.erros[0]).toMatch(/fora da forma/)
  })
  it('API fora do ar (5xx): para o tick, nada de passada', async () => {
    const { db } = criarDb({}, { monde_pessoa_pendencias: () => ({ ids: [UUID(1)], total: 1 }) })
    const { cliente, lista } = criarCliente({ porId: () => new ErroTransitorio(503, 'people') })
    const r = await rodar(db, cliente)
    expect(lista).not.toHaveBeenCalled()
    expect(r.erros[0]).toMatch(/HTTP 503/)
  })
  it('ErroFormato de um id não impede os outros', async () => {
    const { db, de } = criarDb({}, { monde_pessoa_pendencias: () => ({ ids: [UUID(1), UUID(2)], total: 2 }) })
    const { cliente } = criarCliente({ porId: (id) => (id === UUID(1) ? new ErroFormato(`x ${SEGREDO}`) : pessoa(2)) })
    const r = await rodar(db, cliente)
    expect((de('monde_pessoa_aplicar')[0].args.p_itens as unknown[])).toHaveLength(1)
    expect(JSON.stringify(r)).not.toContain(SEGREDO)
  })
})

describe('passo 2 — cidades', () => {
  it('lê as pendentes e grava no formato do cache', async () => {
    const { db, de } = criarDb({}, { monde_cidade_pendentes: () => ({ ids: [CIDADE, UUID(901)], total: 2 }) })
    const { cliente } = criarCliente({
      cidade: (id) => (id === CIDADE
        ? { id, name: 'São Paulo', ibge: '3550308', siafi: '7107', state: { acronym: 'SP', name: 'São Paulo' }, country: { name: 'Brasil', code: 'BR' } }
        : null),
    })
    const r = await rodar(db, cliente)
    // 404 vira `{ id, ausente: true }`: o banco tira a cidade da fila por 7 dias (senão seria pedida a cada tick).
    expect(de('monde_cidade_gravar')[0].args.p_itens).toEqual([
      { id: CIDADE, nome: 'São Paulo', ibge: '3550308', uf: 'SP', pais: 'Brasil' },
      { id: UUID(901), ausente: true },
    ])
    expect(r.cidades).toEqual({ pendentes: 2, lidas: 2, gravadas: 1, sem_dados: 1, ausentes: 1 })
  })
  it('forma inesperada de UMA cidade: marcada ausente (sai da fila), sem erro, e as outras seguem', async () => {
    const { db, de } = criarDb({}, { monde_cidade_pendentes: () => ({ ids: [UUID(901), CIDADE], total: 2 }) })
    const { cliente } = criarCliente({
      cidade: (id) => (id === UUID(901) ? new ErroFormato('cities') : { id, name: 'Campinas', state: { acronym: 'SP' }, country: null }),
    })
    const r = await rodar(db, cliente)
    expect(de('monde_cidade_gravar')[0].args.p_itens).toEqual([
      { id: UUID(901), ausente: true },
      { id: CIDADE, nome: 'Campinas', ibge: null, uf: 'SP', pais: null },
    ])
    expect(r.erros).toEqual([])
  })
  it('pede no máximo o limite configurado de cidades ao banco', async () => {
    const { db, de } = criarDb()
    await executarCargaPessoas({ db, cliente: criarCliente().cliente, agora: () => AGORA, limiteCidades: 7 })
    expect(de('monde_cidade_pendentes')[0].args).toEqual({ p_limite: 7 })
  })
  it('passa de 30% do orçamento: para as cidades e a passada segue', async () => {
    let resta = 170_000
    const { db } = criarDb({}, { monde_cidade_pendentes: () => ({ ids: [UUID(901), UUID(902), UUID(903)], total: 3 }) })
    const { cliente, cidade, lista } = criarCliente({
      resta: () => resta,
      cidade: (id) => { resta -= 30_000; return { id, name: 'X', state: null, country: null } },
      lista: () => pag([]),
    })
    await rodar(db, cliente)
    expect(cidade).toHaveBeenCalledTimes(2)   // 170→140 (ok, > 119) →110 (para antes da 3ª)
    expect(lista).toHaveBeenCalledTimes(1)
  })
})

describe('passo 3 — passada diária', () => {
  it('passada nova: grava cada página, guarda cursor DEPOIS e fecha na última', async () => {
    const { db, de, controle } = criarDb()
    const { cliente, lista } = criarCliente({
      lista: (c) => (c === null ? pag([pessoa(1), pessoa(2)], CURSOR_SECRETO) : pag([pessoa(3)])),
    })
    const r = await rodar(db, cliente)
    expect(lista.mock.calls).toEqual([[null], [CURSOR_SECRETO]])
    const g = de('monde_pessoa_gravar')
    expect(g.map((x) => (x.args.p_itens as unknown[]).length)).toEqual([2, 1])
    expect(g.every((x) => x.args.p_passada === 1)).toBe(true)
    expect(de('monde_pessoa_fechar_passada')[0].args).toEqual({ p_passada: 1, p_paginas: 2 })
    expect(r.passada).toMatchObject({ paginas: 2, itens: 3, concluida: 1, numero: 2, adiada: false, encolheu: false })
    expect(r.passada.fechamento).toMatchObject({ situacao: 'ok', vistos: 3, total: 3 })
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe('')
    expect(controle.get(CONTROLE_PESSOA_INICIADA_EM)).toBe('')
    expect(r.erros).toEqual([])
    // PII: nem nome, nem documento, nem cursor no resumo
    const s = JSON.stringify(r)
    expect(s).not.toContain(SEGREDO)
    expect(s).not.toContain('12.345.678')
    expect(s).not.toContain(CURSOR_SECRETO)
  })

  it('orçamento acaba no meio: cursor e páginas guardados; o tick seguinte retoma dali', async () => {
    let chamadas = 0
    const { db, controle, de } = criarDb()
    const { cliente } = criarCliente({
      resta: () => (chamadas >= 1 ? 0 : 170_000),
      lista: () => { chamadas++; return pag([pessoa(1)], 'c1') },
    })
    const r1 = await rodar(db, cliente)
    expect(r1.orcamento_esgotado).toBe(true)
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe('c1')
    expect(controle.get(CONTROLE_PESSOA_PAGINAS)).toBe('1')
    expect(de('monde_pessoa_fechar_passada')).toHaveLength(0)

    const { cliente: c2, lista } = criarCliente({ lista: () => pag([pessoa(2)]) })
    const r2 = await rodar(db, c2)
    expect(lista.mock.calls[0]).toEqual(['c1'])
    expect(de('monde_pessoa_fechar_passada')[0].args).toEqual({ p_passada: 1, p_paginas: 2 })
    expect(r2.passada.concluida).toBe(1)
  })

  it('usa o nº da passada guardado (o banco o incrementa no fechamento)', async () => {
    const { db, de } = criarDb({ [CONTROLE_PESSOA_PASSADA]: '5' })
    await rodar(db, criarCliente({ lista: () => pag([pessoa(1)]) }).cliente)
    expect(de('monde_pessoa_gravar')[0].args.p_passada).toBe(5)
  })

  it('passada completa há menos de 20 h ⇒ passada_adiada, sem chamar a lista', async () => {
    const { db } = criarDb({ [CONTROLE_PESSOA_COMPLETA_EM]: '2026-12-21 08:00:00.123456+00' })
    const { cliente, lista } = criarCliente()
    const r = await rodar(db, cliente)
    expect(r.passada.adiada).toBe(true)
    expect(lista).not.toHaveBeenCalled()
  })

  it('passada completa há 20 h ou mais ⇒ começa nova e marca o início', async () => {
    const { db, controle } = criarDb({ [CONTROLE_PESSOA_COMPLETA_EM]: '2026-12-20 10:00:00.5-03' })   // 13:00Z de 20/12 = 26 h antes
    // restaMs: 1ª chamada = início do tick; 2ª = topo do laço da passada; depois acaba (uma página só).
    const resta = vi.fn().mockReturnValueOnce(170_000).mockReturnValueOnce(170_000).mockReturnValue(0)
    const { cliente, lista } = criarCliente({ lista: () => pag([pessoa(1)], 'c1'), resta })
    await executarCargaPessoas({ db, cliente, agora: () => AGORA })
    expect(lista).toHaveBeenCalledTimes(1)
    expect(controle.get(CONTROLE_PESSOA_INICIADA_EM)).toBe(AGORA.toISOString())
  })

  it('passada em curso nunca é adiada, mesmo com a última completa recente', async () => {
    const { db } = criarDb({ [CONTROLE_PESSOA_COMPLETA_EM]: '2026-12-21 14:00:00+00', [CONTROLE_PESSOA_CURSOR]: 'c9', [CONTROLE_PESSOA_PAGINAS]: '4' })
    const { cliente, lista } = criarCliente({ lista: () => pag([]) })
    const r = await rodar(db, cliente)
    expect(lista.mock.calls[0]).toEqual(['c9'])
    expect(r.passada.adiada).toBe(false)
    expect(r.passada.concluida).toBe(1)
  })

  it('nunca completou (sem controle) ⇒ começa', async () => {
    const { cliente, lista } = criarCliente()
    await rodar(criarDb().db, cliente)
    expect(lista).toHaveBeenCalledTimes(1)
  })

  it('"encolheu": limpa o cursor, registra, não avança a passada e marca o instante', async () => {
    const { db, controle } = criarDb({}, { monde_pessoa_fechar_passada: () => ({ situacao: 'encolheu', vistos: 1, total: 100 }) })
    const r = await rodar(db, criarCliente({ lista: () => pag([pessoa(1)]) }).cliente)
    expect(r.passada.encolheu).toBe(true)
    expect(r.passada.concluida).toBeNull()
    expect(r.passada.numero).toBe(1)
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe('')
    expect(controle.get(CONTROLE_PESSOA_ENCOLHEU_EM)).toBe(AGORA.toISOString())
    expect(r.erros.some((e) => /encolheu/.test(e))).toBe(true)
  })

  it('depois de um "encolheu" recente, a próxima passada espera 20 h (não relê a lista sem parar)', async () => {
    const recente = new Date(AGORA.getTime() - 2 * 3_600_000).toISOString()
    const { cliente, lista } = criarCliente()
    const r = await rodar(criarDb({ [CONTROLE_PESSOA_ENCOLHEU_EM]: recente }).db, cliente)
    expect(r.passada.adiada).toBe(true)
    expect(lista).not.toHaveBeenCalled()
  })

  it('"encolheu" há mais de 20 h: tenta de novo', async () => {
    const velho = new Date(AGORA.getTime() - 21 * 3_600_000).toISOString()
    const { cliente, lista } = criarCliente()
    await rodar(criarDb({ [CONTROLE_PESSOA_ENCOLHEU_EM]: velho }).db, cliente)
    expect(lista).toHaveBeenCalledTimes(1)
  })

  it('cursor recusado (4xx no meio): recomeça sem vazar o cursor', async () => {
    const { db, controle } = criarDb({ [CONTROLE_PESSOA_CURSOR]: CURSOR_SECRETO, [CONTROLE_PESSOA_PAGINAS]: '3' })
    const r = await rodar(db, criarCliente({ lista: () => new ErroMonde(400, 'people') }).cliente)
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe('')
    expect(controle.get(CONTROLE_PESSOA_PAGINAS)).toBe('0')
    expect(JSON.stringify(r)).not.toContain(CURSOR_SECRETO)
  })
  it('401/403 na lista (chave expirada, sem permissão): erro comum, a passada NÃO recomeça', async () => {
    const { db, controle } = criarDb({ [CONTROLE_PESSOA_CURSOR]: CURSOR_SECRETO, [CONTROLE_PESSOA_PAGINAS]: '3' })
    const r = await rodar(db, criarCliente({ lista: () => new ErroMonde(403, 'people') }).cliente)
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe(CURSOR_SECRETO)
    expect(controle.get(CONTROLE_PESSOA_PAGINAS)).toBe('3')
    expect(r.erros).toEqual(['pessoas (lista): ErroMonde (HTTP 403)'])
    expect(JSON.stringify(r)).not.toContain(CURSOR_SECRETO)
  })

  it('falha de API (5xx) na lista: erro sem detalhe, cursor intacto', async () => {
    const { db, controle } = criarDb({ [CONTROLE_PESSOA_CURSOR]: 'c1' })
    const r = await rodar(db, criarCliente({ lista: () => new ErroTransitorio(502, 'people') }).cliente)
    expect(r.erros).toEqual(['pessoas (lista): ErroTransitorio (HTTP 502)'])
    expect(controle.get(CONTROLE_PESSOA_CURSOR)).toBe('c1')
  })

  it('has_next_page sem next_cursor ⇒ erro, nada de fechar', async () => {
    const { db, de } = criarDb()
    const r = await rodar(db, criarCliente({ lista: () => ({ data: [], pagination: { has_next_page: true, next_cursor: null } }) }).cliente)
    expect(r.erros.some((e) => /next_cursor/.test(e))).toBe(true)
    expect(de('monde_pessoa_fechar_passada')).toHaveLength(0)
  })

  it('itens sem id/nome ficam fora e são contados; banco gravando menos é erro', async () => {
    const { db } = criarDb({}, { monde_pessoa_gravar: () => ({ gravados: 0 }) })
    const r = await rodar(db, criarCliente({ lista: () => pag([pessoa(1), { id: UUID(2) }, { name: 'x' }]) }).cliente)
    expect(r.passada.itens).toBe(1)
    expect(r.passada.ignorados).toBe(2)
    expect(r.erros.some((e) => /gravou 0/.test(e))).toBe(true)
    expect(r.erros.some((e) => /2 item\(ns\) da listagem fora da forma/.test(e))).toBe(true)
  })

  it('erro de RPC não lança: vai para erros', async () => {
    const { db } = criarDb({}, { monde_pessoa_gravar: () => new Error('boom') })
    const r = await rodar(db, criarCliente({ lista: () => pag([pessoa(1)]) }).cliente)
    expect(r.erros.some((e) => /monde_pessoa_gravar/.test(e))).toBe(true)
  })
})

describe('instanteDeControle', () => {
  it('lê timestamptz do Postgres', () => {
    expect(instanteDeControle('2026-12-21 12:23:21.787991-03')).toBe(Date.parse('2026-12-21T15:23:21.787Z'))
    expect(instanteDeControle('lixo')).toBeNull()
    expect(instanteDeControle(null)).toBeNull()
  })
})
