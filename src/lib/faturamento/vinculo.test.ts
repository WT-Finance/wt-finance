import { describe, it, expect } from 'vitest'
import {
  chaveEmpresa, situacaoConhecida, rotuloSituacao, permiteEscolher, permiteDesfazer,
  cidadeUf, detalhePessoa, textoPessoa,
} from './vinculo'
import { faturamentoVinculosSchema, faturamentoPessoaCandidatosSchema, vinculoClienteSchema } from '@/lib/schemas-rpc'

describe('chaveEmpresa (espelho de app.norm_nome)', () => {
  it('minúsculas, trim e espaços colapsados', () => {
    expect(chaveEmpresa('  ACME   Viagens \t LTDA ')).toBe('acme viagens ltda')
  })
  it('null/undefined viram vazio', () => {
    expect(chaveEmpresa(null)).toBe('')
    expect(chaveEmpresa(undefined)).toBe('')
  })
  it('não remove acento (como o banco)', () => {
    expect(chaveEmpresa('Ação  Ltda')).toBe('ação ltda')
  })
})

describe('situação → rótulo / ações', () => {
  it('rótulos', () => {
    expect(rotuloSituacao('sem_par')).toBe('Sem par no Monde')
    expect(rotuloSituacao('homonimo', 3)).toBe('3 pessoas com esse nome')
    expect(rotuloSituacao('homonimo')).toBe('Várias pessoas com esse nome')
    expect(rotuloSituacao('aguardando_passada')).toBe('Aguardando a 1ª leitura do Monde')
  })
  it('valor novo/desconhecido é neutro e sem ação', () => {
    expect(situacaoConhecida('algo_novo')).toBe('desconhecida')
    expect(rotuloSituacao('algo_novo')).toBe('—')
    expect(permiteEscolher('algo_novo')).toBe(false)
    expect(permiteDesfazer('algo_novo')).toBe(false)
    expect(situacaoConhecida(null)).toBe('desconhecida')
  })
  it('escolher: tudo menos aguardando_passada; desfazer: só manual', () => {
    for (const s of ['manual', 'auto', 'homonimo', 'sem_par', 'pessoa_ausente']) expect(permiteEscolher(s)).toBe(true)
    expect(permiteEscolher('aguardando_passada')).toBe(false)
    expect(permiteDesfazer('manual')).toBe(true)
    expect(permiteDesfazer('auto')).toBe(false)
  })
})

describe('texto da pessoa', () => {
  const p = { codigo: 123, nome: 'ACME LTDA', documento: '12.345.***/0001-**', cidade: 'São Paulo', uf: 'SP' }
  it('cidade/UF', () => {
    expect(cidadeUf(p)).toBe('São Paulo/SP')
    expect(cidadeUf({ cidade: 'Rio', uf: null })).toBe('Rio')
    expect(cidadeUf({ cidade: null, uf: 'RJ' })).toBe('RJ')
    expect(cidadeUf({})).toBe('')
  })
  it('detalhe e texto completo', () => {
    expect(detalhePessoa(p)).toBe('cód. 123 · 12.345.***/0001-** · São Paulo/SP')
    expect(textoPessoa(p)).toBe('ACME LTDA · cód. 123 · 12.345.***/0001-** · São Paulo/SP')
    expect(textoPessoa({ nome: 'Só nome' })).toBe('Só nome')
  })
})

describe('schemas de leitura (não estritos)', () => {
  it('aceita situacao/origem novos e chaves extras (sem derrubar o payload)', () => {
    const r = faturamentoVinculosSchema.safeParse({
      fonte: 'upload', passada_completa_em: null, extra: 1,
      clientes: [
        { empresa: 'A', situacao: 'valor_futuro', origem: 'outra', candidatos: 0, pessoa: null, novo: true },
        { empresa: 'B', situacao: 'auto', origem: 'auto', definido_em: null, candidatos: 1,
          pessoa: { id: 'x', codigo: 1, nome: 'B', documento: null, cidade: null, uf: null } },
      ],
    })
    expect(r.success).toBe(true)
  })
  it('clientes NULL vira lista vazia; candidatos NULL vira []', () => {
    const r = faturamentoVinculosSchema.safeParse({ fonte: 'api', clientes: null })
    expect(r.success && r.data.clientes).toEqual([])
    const c = faturamentoPessoaCandidatosSchema.safeParse(null)
    expect(c.success && c.data).toEqual([])
  })
  it('item sem chaves opcionais passa', () => {
    expect(vinculoClienteSchema.safeParse({ empresa: 'A', situacao: 'sem_par' }).success).toBe(true)
  })
})
