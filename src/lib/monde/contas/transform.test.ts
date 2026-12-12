import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import {
  transformarContaLista, transformarListaContas, transformarDetalheConta, transformarMovimentacao,
  transformarMovimentacaoDetalhe, transformarMovimentosDoDia, transformarCategoria, hashLista, instanteMonde,
  ErroContas, nomesDoDetalheConta, nomesDoDetalheMovimento, itemNomeContaBancaria, itemNomeCentroCusto, novosNomes,
} from './transform'

// Fixture SINTÉTICA (ids e valores inventados, nenhum nome real) montada a partir do schema do OpenAPI.
const detalhe = JSON.parse(readFileSync(
  fileURLToPath(new URL('./__fixtures__/conta-detalhe-sintetica.json', import.meta.url)), 'utf8',
)) as Record<string, unknown>
const clone = <T,>(v: T): T => JSON.parse(JSON.stringify(v)) as T

const ID = '00000000-0000-4000-8000-0000000000a1'
const itemLista = () => ({
  id: ID, number: ' 900001-2 ', transaction_kind: 'debit', kind: 'normal', currency: 'BRL', amount: 1500.5,
  final_amount: 1500.5, issue_date: '2026-11-20', due_date: '2026-12-05', settlement_date: null,
  created_at: '2026-11-20T09:15:30', canceled: false, checked: true, invoice_closed: false, system_generated: false,
  description: 'texto livre',
})

describe('instanteMonde', () => {
  it('sem fuso = relógio de Brasília (−03:00); com fuso respeita; inválido = NaN', () => {
    expect(new Date(instanteMonde('2026-12-04T09:00:00')).toISOString()).toBe('2026-12-04T12:00:00.000Z')
    expect(new Date(instanteMonde('2026-12-04T09:00:00-03:00')).toISOString()).toBe('2026-12-04T12:00:00.000Z')
    expect(new Date(instanteMonde('2026-12-04T12:00:00Z')).toISOString()).toBe('2026-12-04T12:00:00.000Z')
    expect(Number.isNaN(instanteMonde('ontem'))).toBe(true)
  })
})

describe('lista de contas → payload + hash_lista', () => {
  it('só as chaves que a RPC aceita; número aparado; created_at em UTC; cancelada boolean', () => {
    const p = transformarContaLista(itemLista(), 1)
    expect(Object.keys(p).sort()).toEqual([
      'cancelada', 'conferida_monde', 'criada_monde_em', 'descricao', 'emissao', 'fatura_fechada', 'gerada_sistema',
      'hash_lista', 'id', 'liquidacao', 'moeda', 'natureza', 'numero', 'tipo', 'valor', 'valor_final', 'vencimento',
    ])
    expect(p.numero).toBe('900001-2')
    expect(p.natureza).toBe('debit')
    expect(p.tipo).toBe('normal')
    expect(p.criada_monde_em).toBe('2026-11-20T12:15:30.000Z')
    expect(p.valor).toBe(1500.5)
    expect(p.liquidacao).toBeNull()
    expect(p.hash_lista).toMatch(/^[0-9a-f]{64}$/)
  })

  it('hash ESTÁVEL: o mesmo item sempre gera o mesmo hash, e normalização não oscila', () => {
    const a = transformarContaLista(itemLista(), 1).hash_lista
    expect(transformarContaLista(itemLista(), 7).hash_lista).toBe(a)
    // número como texto numérico, nulo ≡ ausente, ordem das chaves, chave extra da API: nada disso muda o hash
    const b = { ...itemLista(), amount: '1500.50', description: '  texto livre  ', nova_chave_da_api: { x: 1 } }
    expect(transformarContaLista(b, 1).hash_lista).toBe(a)
    const c = itemLista() as Record<string, unknown>
    delete c.currency
    delete c.checked
    const d = { ...itemLista(), currency: null, checked: null }
    expect(transformarContaLista(c, 1).hash_lista).toBe(transformarContaLista(d, 1).hash_lista)
    const reordenado = Object.fromEntries(Object.entries(itemLista()).reverse())
    expect(transformarContaLista(reordenado, 1).hash_lista).toBe(a)
  })

  it('hash SENSÍVEL: mudar qualquer campo de lista muda o hash', () => {
    const base = transformarContaLista(itemLista(), 1).hash_lista
    const mudancas: Record<string, unknown>[] = [
      { number: '900002' }, { transaction_kind: 'credit' }, { kind: 'credit_card_invoice' }, { currency: 'USD' },
      { amount: 1500.51 }, { final_amount: 1400 }, { issue_date: '2026-11-21' }, { due_date: '2026-12-06' },
      { settlement_date: '2026-12-04' }, { created_at: '2026-11-20T09:15:31' }, { canceled: true }, { checked: false },
      { invoice_closed: true }, { system_generated: true }, { description: 'outro texto' },
    ]
    const vistos = new Set<string>([base])
    for (const m of mudancas) {
      const h = transformarContaLista({ ...itemLista(), ...m }, 1).hash_lista
      expect(vistos.has(h), `mudança ${JSON.stringify(Object.keys(m))} não mudou o hash`).toBe(false)
      vistos.add(h)
    }
    expect(transformarContaLista({ ...itemLista(), id: '00000000-0000-4000-8000-0000000000a9' }, 1).hash_lista).not.toBe(base)
  })

  it('hashLista é função dos campos normalizados (dois itens iguais depois de normalizar ⇒ mesmo hash)', () => {
    const p = transformarContaLista(itemLista(), 1)
    const { hash_lista, ...campos } = p
    expect(hashLista(campos)).toBe(hash_lista)
  })

  it('natureza fora de credit/debit e id inválido são recusados SEM ecoar o valor', () => {
    expect(() => transformarContaLista({ ...itemLista(), transaction_kind: 'SEGREDO' }, 3)).toThrow(/posição 3.*transaction_kind/)
    try { transformarContaLista({ ...itemLista(), transaction_kind: 'SEGREDO' }, 3) } catch (e) {
      expect(String((e as Error).message)).not.toContain('SEGREDO')
    }
    expect(() => transformarContaLista({ ...itemLista(), id: 'nao-uuid' }, 1)).toThrow(ErroContas)
  })

  it('id repetido na mesma página aborta', () => {
    expect(() => transformarListaContas([itemLista(), itemLista()])).toThrow(/ID_REPETIDO/)
  })
})

describe('detalhe de conta → payload de monde_ct_contas_detalhe_upsert', () => {
  const p = transformarDetalheConta(detalhe)

  it('os 5 filhos SEMPRE presentes — inclusive vazios', () => {
    const vazio = transformarDetalheConta({
      id: ID, transaction_kind: 'credit', kind: 'normal',
    })
    for (const k of ['categorias', 'rateios', 'itens', 'cartao_itens', 'movimentos'] as const) {
      expect(Array.isArray(vazio[k]), k).toBe(true)
      expect(vazio[k]).toHaveLength(0)
      expect(Array.isArray(p[k]), k).toBe(true)
    }
    // os 7 ids e `conferido`/`raw` sempre (null quando não há) — "chave ausente" na RPC significa "não mexe"
    for (const k of ['venda_id', 'pessoa_id', 'empresa_id', 'conta_bancaria_id', 'forma_pagamento_id', 'operacao_id', 'regra_fatura_id', 'conferido'] as const) {
      expect(k in vazio, k).toBe(true)
      expect(vazio[k]).toBeNull()
    }
    expect(vazio.raw).toBeTypeOf('object')
  })

  it('ids de vínculo, conferido (campo 25) e filhos mapeados', () => {
    expect(p.venda_id).toBe('00000000-0000-4000-8000-0000000000b1')
    expect(p.pessoa_id).toBe('00000000-0000-4000-8000-0000000000b2')
    expect(p.empresa_id).toBe('00000000-0000-4000-8000-0000000000b3')
    expect(p.conta_bancaria_id).toBe('00000000-0000-4000-8000-0000000000b4')
    expect(p.forma_pagamento_id).toBe('00000000-0000-4000-8000-0000000000b5')
    expect(p.operacao_id).toBe('00000000-0000-4000-8000-0000000000b6')
    expect(p.regra_fatura_id).toBeNull()
    expect(p.conferido).toBe('Sim')
    expect(p.categorias).toEqual([
      { categoria_id: '00000000-0000-4000-8000-0000000000e1', valor: 1000 },
      { categoria_id: '00000000-0000-4000-8000-0000000000e2', valor: 500.5 },
    ])
    expect(p.rateios.map((r) => [r.tipo, r.alvo_id, r.percentual, r.valor])).toEqual([
      ['empresa', '00000000-0000-4000-8000-0000000000b3', 100, 1500.5],
      ['centro_custo', '00000000-0000-4000-8000-0000000000d1', 60, 900.3],
      ['centro_custo', '00000000-0000-4000-8000-0000000000d2', 40, 600.2],
    ])
    expect(p.itens).toEqual([{
      item_id: '00000000-0000-4000-8000-0000000000f2', lado: 'supplier', tipo: 'invoice', valor: 1500.5,
      venda_id: '00000000-0000-4000-8000-0000000000b1', venda_produto_id: '00000000-0000-4000-8000-0000000000b7',
    }])
    expect(p.movimentos).toEqual(['00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000c2'])
  })

  it('cartao_itens: data, valor COM O SINAL CRU, movimento e a conta (compra) que a linha liquida', () => {
    expect(p.cartao_itens).toEqual([{
      data: '2026-12-01', valor: -120.35,
      movimento_id: '00000000-0000-4000-8000-0000000000c3', conta_id: '00000000-0000-4000-8000-0000000000a2',
    }])
  })

  it('valores de categoria ficam como a API devolve (positivos): o sinal é do banco', () => {
    expect(p.categorias.every((c) => c.valor > 0)).toBe(true)
  })

  it('leva natureza/tipo (conta nova pelo webhook) e os campos de lista que a resposta traz, mas NUNCA hash_lista', () => {
    expect(p.natureza).toBe('debit')
    expect(p.tipo).toBe('normal')
    expect(p.liquidacao).toBe('2026-12-04')
    expect(p.numero).toBe('900001-2')
    expect('hash_lista' in p).toBe(false)
    const sem = clone(detalhe)
    delete sem.settlement_date
    delete sem.description
    const q = transformarDetalheConta(sem)
    expect('liquidacao' in q).toBe(false) // chave ausente: a RPC não mexe
    expect('descricao' in q).toBe(false)
    expect(transformarDetalheConta({ ...clone(detalhe), settlement_date: null }).liquidacao).toBeNull() // null explícito = NULL
  })

  it('campos de lista do detalhe batem com os da lista da mesma conta (mesma normalização)', () => {
    const lista = transformarContaLista(detalhe, 1)
    const { hash_lista, id, ...campos } = lista
    void hash_lista
    expect(id).toBe(p.id)
    for (const [k, v] of Object.entries(campos)) expect((p as unknown as Record<string, unknown>)[k], k).toEqual(v)
  })

  it('raw por ALLOWLIST: nenhuma chave proibida em qualquer profundidade e nenhum nome/descrição', () => {
    const texto = JSON.stringify(p.raw)
    const proibidas = ['document', 'observations', 'billet', 'check', 'card', 'attachments', 'description', 'name']
    const chaves: string[] = []
    const varrer = (v: unknown) => {
      if (Array.isArray(v)) v.forEach(varrer)
      else if (typeof v === 'object' && v !== null) for (const [k, x] of Object.entries(v)) { chaves.push(k); varrer(x) }
    }
    varrer(p.raw)
    for (const k of proibidas) expect(chaves, k).not.toContain(k)
    for (const lixo of [
      'DESCRICAO-SINTETICA', 'DOCUMENTO-SINTETICO', 'OBSERVACAO-SINTETICA', 'ANEXO-SINTETICO', 'VENDA-SINTETICA',
      'PESSOA-SINTETICA', 'EMPRESA-SINTETICA', 'CONTA-SINTETICA', 'FORMA-SINTETICA', 'OPERACAO-SINTETICA',
      'CENTRO-SINTETICO', 'CATEGORIA-SINTETICA', 'ITEM-SINTETICO', 'NOME-SINTETICO', 'DOC-ITEM', '0000000000000000000000',
    ]) expect(texto, lixo).not.toContain(lixo)
    // custom_fields: só o 25
    expect(p.raw.custom_fields).toEqual([{ id: 25, value: 'Sim' }])
    // objetos aninhados reduzidos a ids/valores
    expect(p.raw.sale).toBe('00000000-0000-4000-8000-0000000000b1')
    expect(p.raw.apportionments).toEqual({
      per_company: [{ id: '00000000-0000-4000-8000-0000000000b3', percentage: 100, amount: 1500.5 }],
      per_cost_center: [
        { id: '00000000-0000-4000-8000-0000000000d1', percentage: 60, amount: 900.3 },
        { id: '00000000-0000-4000-8000-0000000000d2', percentage: 40, amount: 600.2 },
      ],
    })
  })

  it('o que não é allowlist não entra: campo novo e desconhecido da API fica de fora do raw', () => {
    const q = transformarDetalheConta({ ...clone(detalhe), campo_novo_da_api: 'x', commissions: [{ nome: 'ALGUEM' }] })
    expect(JSON.stringify(q.raw)).not.toContain('campo_novo_da_api')
    expect(JSON.stringify(q.raw)).not.toContain('ALGUEM')
  })

  it('referência sem id num filho aborta com código, sem ecoar conteúdo', () => {
    const ruim = clone(detalhe) as { apportionments: { per_cost_center: { cost_center: unknown }[] } }
    ruim.apportionments.per_cost_center[0].cost_center = null
    expect(() => transformarDetalheConta(ruim)).toThrow(/REFERENCIA_AUSENTE/)
  })
})

describe('movimentações', () => {
  const DIA = '2026-12-04'
  const mov = (id: string, extra: Record<string, unknown> = {}) => ({
    id, date: DIA, amount: -50.25, transaction_kind: 'debit', description: 'texto livre', check: null, card: null, ...extra,
  })
  const M1 = '00000000-0000-4000-8000-0000000000c1'
  const M2 = '00000000-0000-4000-8000-0000000000c2'

  it('lista: id, data, valor com sinal, natureza, descrição — e NENHUMA chave de detalhe', () => {
    const p = transformarMovimentacao(mov(M1), 1)
    expect(p).toEqual({ id: M1, data: DIA, valor: -50.25, natureza: 'debit', descricao: 'texto livre' })
    expect('conta_id' in p).toBe(false)
    expect('conta_bancaria_id' in p).toBe(false)
  })

  it('detalhe: as 4 chaves SEMPRE (null legítimo)', () => {
    const p = transformarMovimentacaoDetalhe(mov(M1, {
      account: { id: '00000000-0000-4000-8000-0000000000b4' }, bill: { id: ID }, credit_card_invoice: null,
    }))
    expect(p.conta_bancaria_id).toBe('00000000-0000-4000-8000-0000000000b4')
    expect(p.conta_id).toBe(ID)
    expect('fatura_id' in p && p.fatura_id === null).toBe(true)
    expect('contrapartida_id' in p && p.contrapartida_id === null).toBe(true)
  })

  it('movimentos do dia: data fora do dia pedido e id repetido abortam (p_dias_completos exclui o que não veio)', () => {
    expect(transformarMovimentosDoDia([mov(M1), mov(M2)], DIA)).toHaveLength(2)
    expect(() => transformarMovimentosDoDia([mov(M1, { date: '2026-12-05' })], DIA)).toThrow(/DATA_FORA_DO_DIA/)
    expect(() => transformarMovimentosDoDia([mov(M1), mov(M1)], DIA)).toThrow(/ID_REPETIDO/)
  })

  it('valor ausente e natureza inválida são recusados', () => {
    expect(() => transformarMovimentacao(mov(M1, { amount: null }), 1)).toThrow(/VALOR_INVALIDO/)
    expect(() => transformarMovimentacao(mov(M1, { transaction_kind: 'x' }), 1)).toThrow(/NATUREZA_INVALIDA/)
  })
})

describe('categorias', () => {
  it('mapeia kind → natureza, pass_through → repasse', () => {
    expect(transformarCategoria({ id: '00000000-0000-4000-8000-0000000000e1', description: 'Rec', kind: 'revenue', pass_through: true }, 1))
      .toEqual({ id: '00000000-0000-4000-8000-0000000000e1', natureza: 'revenue', descricao: 'Rec', repasse: true })
    expect(() => transformarCategoria({ id: '00000000-0000-4000-8000-0000000000e1', kind: 'outra' }, 1)).toThrow(/NATUREZA_INVALIDA/)
  })
})

describe('nomes da sombra (v6.6.3)', () => {
  const U1 = '00000000-0000-4000-8000-0000000000b2'
  const U2 = '00000000-0000-4000-8000-0000000000b4'
  const U3 = '00000000-0000-4000-8000-0000000000b6'
  const lista = (m: ReturnType<typeof novosNomes>, t: 'pessoa' | 'conta_bancaria' | 'operacao' | 'centro_custo') => [...m[t]]

  it('do detalhe de conta: pessoa, conta bancária, operação e cada centro de custo, com trim', () => {
    const n = nomesDoDetalheConta(detalhe)
    expect(lista(n, 'pessoa')).toEqual([[U1, 'PESSOA-SINTETICA']])
    expect(lista(n, 'conta_bancaria')).toEqual([[U2, 'CONTA-SINTETICA']])
    expect(lista(n, 'operacao')).toEqual([[U3, 'OPERACAO-SINTETICA']])
    expect(lista(n, 'centro_custo')).toEqual([
      ['00000000-0000-4000-8000-0000000000d1', 'CENTRO-SINTETICO-1'],
      ['00000000-0000-4000-8000-0000000000d2', 'CENTRO-SINTETICO-2'],
    ])
    expect(lista(nomesDoDetalheConta({ person: { id: U1, name: '  Maria  ' } }), 'pessoa')).toEqual([[U1, 'Maria']])
  })

  it('ignora objeto sem name, name vazio/não texto, id que não é uuid, null e formas inesperadas', () => {
    const n = nomesDoDetalheConta({
      person: { id: U1 }, account: { id: U2, name: '   ' }, operation: { id: 'nao-e-uuid', name: 'X' },
      apportionments: { per_cost_center: [{ cost_center: { id: U3, name: 7 } }, { cost_center: null }, null, 'x'] },
    })
    for (const t of ['pessoa', 'conta_bancaria', 'operacao', 'centro_custo'] as const) expect(lista(n, t)).toEqual([])
    for (const lixo of [null, undefined, 'x', 5, [], { apportionments: 'x' }, { apportionments: { per_cost_center: 'x' } }]) {
      expect(() => nomesDoDetalheConta(lixo)).not.toThrow()
    }
  })

  it('deduplica por tipo e id (o último vence; id em maiúsculas = o mesmo id)', () => {
    const a = nomesDoDetalheConta({ person: { id: U1, name: 'Um' } })
    nomesDoDetalheConta({ person: { id: U1.toUpperCase(), name: 'Dois' } }, a)
    expect(lista(a, 'pessoa')).toEqual([[U1, 'Dois']])
  })

  it('do detalhe de movimento: só a conta bancária', () => {
    const n = nomesDoDetalheMovimento({ id: ID, account: { id: U2, name: 'Banco X' }, bill: { id: ID, name: 'Y' }, counterpart_account: { id: U3, name: 'Z' } })
    expect(lista(n, 'conta_bancaria')).toEqual([[U2, 'Banco X']])
    expect(lista(n, 'pessoa')).toEqual([])
  })

  it('itens das listas: /accounts leva extra {tipo, ativa}; /cost_centers só {id, nome}; inválidos = null', () => {
    expect(itemNomeContaBancaria({ id: U2, description: ' Banco A ', kind: 'checking', active: true }))
      .toEqual({ id: U2, nome: 'Banco A', extra: { tipo: 'checking', ativa: true } })
    expect(itemNomeContaBancaria({ id: U2, description: 'B' })).toEqual({ id: U2, nome: 'B', extra: { tipo: null, ativa: null } })
    expect(itemNomeContaBancaria({ id: U2, description: '' })).toBeNull()
    expect(itemNomeContaBancaria({ id: 'x', description: 'B' })).toBeNull()
    expect(itemNomeContaBancaria(null)).toBeNull()
    expect(itemNomeCentroCusto({ id: U3, description: 'Centro' })).toEqual({ id: U3, nome: 'Centro' })
    expect(itemNomeCentroCusto({ id: U3 })).toBeNull()
  })

  it('o transform do espelho não muda: o raw continua sem nome mesmo com nomes extraídos do mesmo corpo', () => {
    nomesDoDetalheConta(detalhe)
    expect(JSON.stringify(transformarDetalheConta(detalhe).raw)).not.toContain('SINTETIC')
  })
})
