'use server'

// Faturamento Corporativo — Fase 3 (v4.33.0). Server Actions do CADASTRO de clientes
// corporativos (aba "Cadastro de Clientes"). CRUD + import, gated financeiro/faturamento-corp,
// via getServerClient (sessão → as RPCs exigem exigir_acesso no banco: defesa em profundidade).
// O cadastro é REFERÊNCIA (Visão A) — só guarda os dados; a Emissão NÃO consome isto ainda.

import { revalidatePath } from 'next/cache'
import { getServerClient } from '@/lib/supabase/server'
import { requireAreaAction } from '@/lib/auth/sessao'
import type { ClienteCorpRaw } from '@/lib/faturamento/parse-clientes-corp'
import { normalizarSituacaoCliente, normalizarContrato } from '@/lib/faturamento/situacao-cliente'
import { normalizarPctEntrada } from '@/lib/faturamento/juros-multa'
import {
  parseRpc, faturamentoVinculosSchema, faturamentoPessoaCandidatosSchema, vinculoClienteSchema,
  type FaturamentoVinculos, type VinculoPessoa, type VinculoCliente,
} from '@/lib/schemas-rpc'

/* eslint-disable @typescript-eslint/no-explicit-any */ // RPCs fora dos tipos gerados (padrão do projeto)

async function rpc(fn: string, args?: Record<string, unknown>) {
  const db = await getServerClient()
  return (db.rpc as any)(fn, args) as Promise<{ data: any; error: { message: string } | null }>
}

function revalidar() { revalidatePath('/financeiro/faturamento-corp') }

// Normalização NA FRONTEIRA (v6.5.2, revisor): o navegador já normaliza (parser/selects), mas a
// action não confia no payload — reaplica as MESMAS regras isomórficas. Assim situação desconhecida
// vira NULL (fail-closed para o envio de e-mail), contrato nunca viola o CHECK da 0307 e juros/multa
// digitados à mão ("1% ao mês") chegam ao boleto no formato do contrato, como no import.
function normalizarCliente(d: ClienteCorpRaw): ClienteCorpRaw {
  return {
    ...d,
    situacao:  normalizarSituacaoCliente(d.situacao),
    contrato:  normalizarContrato(d.contrato),
    pct_juros: normalizarPctEntrada(d.pct_juros),
    pct_multa: normalizarPctEntrada(d.pct_multa),
  }
}
function normalizarCampo(campo: string, valor: string): string {
  if (campo === 'situacao') return normalizarSituacaoCliente(valor) ?? ''
  if (campo === 'contrato') return normalizarContrato(valor) ?? ''
  if (campo === 'pct_juros' || campo === 'pct_multa') return normalizarPctEntrada(valor)
  return valor
}

/** Campos de negócio do cadastro (o que o form/import enviam). */
export type ClienteCorpInput = ClienteCorpRaw

export interface ResultadoImportClientes {
  ok: boolean
  inseridos: number
  colisoesManual: string[]      // nomes que já existem como MANUAL (não sobrescritos)
  duplicadasPlanilha: string[]  // nomes repetidos DENTRO da própria planilha
  erro?: string
}

export async function importarClientesCorp(linhas: ClienteCorpInput[]): Promise<ResultadoImportClientes> {
  await requireAreaAction('financeiro/faturamento-corp')
  try {
    const { data, error } = await rpc('importar_clientes_corp', { p_linhas: linhas.map(normalizarCliente) })
    if (error) return { ok: false, inseridos: 0, colisoesManual: [], duplicadasPlanilha: [], erro: error.message }
    revalidar()
    return {
      ok: true,
      inseridos: Number(data?.inseridos ?? 0),
      colisoesManual: Array.isArray(data?.colisoes_manual) ? data.colisoes_manual : [],
      duplicadasPlanilha: Array.isArray(data?.duplicadas_planilha) ? data.duplicadas_planilha : [],
    }
  } catch (e) {
    return { ok: false, inseridos: 0, colisoesManual: [], duplicadasPlanilha: [], erro: e instanceof Error ? e.message : 'Erro ao importar' }
  }
}

export async function inserirClienteCorp(dados: ClienteCorpInput): Promise<{ ok: boolean; id?: number; motivo?: string }> {
  await requireAreaAction('financeiro/faturamento-corp')
  try {
    const { data, error } = await rpc('inserir_cliente_corp', { p_dados: normalizarCliente(dados) })
    if (error) return { ok: false, motivo: error.message }
    if (!data?.ok) return { ok: false, motivo: data?.motivo ?? 'erro' }
    revalidar()
    return { ok: true, id: Number(data.id) }
  } catch (e) {
    return { ok: false, motivo: e instanceof Error ? e.message : 'Erro ao inserir' }
  }
}

// 'contrato' (v6.5.2) exige a migration 0307 aplicada ANTES do deploy (a RPC recusa campo desconhecido).
const CAMPOS_PERMITIDOS = ['empresa','situacao','faturar_em','vencimento','obs','pct_juros','pct_multa','destinatarios','forma_pgto','contato_whats','contrato']

export async function atualizarClienteCorp(id: number, campo: string, valor: string): Promise<{ ok: boolean; motivo?: string }> {
  await requireAreaAction('financeiro/faturamento-corp')
  if (!CAMPOS_PERMITIDOS.includes(campo)) return { ok: false, motivo: 'campo_invalido' }
  try {
    const { data, error } = await rpc('atualizar_cliente_corp', { p_id: id, p_campo: campo, p_valor: normalizarCampo(campo, valor) })
    if (error) return { ok: false, motivo: error.message }
    if (!data?.ok) return { ok: false, motivo: data?.motivo ?? 'erro' }
    revalidar()
    return { ok: true }
  } catch (e) {
    return { ok: false, motivo: e instanceof Error ? e.message : 'Erro ao atualizar' }
  }
}

export async function excluirClienteCorp(id: number): Promise<{ ok: boolean }> {
  await requireAreaAction('financeiro/faturamento-corp')
  try {
    const { error } = await rpc('excluir_cliente_corp', { p_id: id })
    if (error) return { ok: false }
    revalidar()
    return { ok: true }
  } catch { return { ok: false } }
}

// ── Vínculo Cadastro × pessoa do Monde (v6.6.5, D7; RPCs da migration 0332) ─────────────────────
// Retorno em { ok, motivo } (nunca lança para a UI). Erro de RPC vira mensagem amigável em pt-BR; o log
// leva só o CÓDIGO do erro — nada de nome de cliente/pessoa nem documento no console.

type RespostaVinculo<T> = ({ ok: true } & T) | { ok: false; motivo: string }

const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

function motivoVinculo(msg: string | undefined): string {
  const m = msg ?? ''
  if (m.includes('BUSCA_INVALIDA')) return 'Digite de 3 a 120 caracteres para buscar.'
  if (m.includes('CLIENTE_INEXISTENTE')) return 'Esse cliente não está mais no Cadastro. Recarregue a página.'
  if (m.includes('PESSOA_INEXISTENTE')) return 'Essa pessoa não está mais no espelho do Monde. Busque de novo.'
  if (m.includes('EMPRESA_INVALIDA')) return 'Nome de cliente inválido.'
  return 'Não foi possível concluir agora. Tente de novo.'
}

function codigoErro(msg: string | undefined): string {
  return /^[A-Z_]{4,}/.exec(msg ?? '')?.[0] ?? 'ERRO'
}

export async function listarVinculosPessoa(): Promise<RespostaVinculo<{ dados: FaturamentoVinculos }>> {
  await requireAreaAction('financeiro/faturamento-corp')
  try {
    const db = await getServerClient()
    const res = await db.rpc('faturamento_vinculos')
    if (res.error) {
      console.error(`[faturamento_vinculos] ${codigoErro(res.error.message)}`)
      return { ok: false, motivo: motivoVinculo(res.error.message) }
    }
    const dados = parseRpc(faturamentoVinculosSchema, res, 'faturamento_vinculos')
    if (!dados) return { ok: false, motivo: 'Resposta inesperada do servidor.' }
    return { ok: true, dados }
  } catch (e) {
    console.error(`[faturamento_vinculos] exceção: ${e instanceof Error ? e.name : 'desconhecida'}`)
    return { ok: false, motivo: 'Não foi possível carregar os vínculos.' }
  }
}

export async function buscarPessoasMonde(busca: string): Promise<RespostaVinculo<{ pessoas: VinculoPessoa[] }>> {
  await requireAreaAction('financeiro/faturamento-corp')
  const termo = typeof busca === 'string' ? busca.trim() : ''
  if (termo.length < 3 || termo.length > 120) return { ok: false, motivo: motivoVinculo('BUSCA_INVALIDA') }
  try {
    const db = await getServerClient()
    const res = await db.rpc('faturamento_pessoa_candidatos', { p_busca: termo })
    if (res.error) {
      console.error(`[faturamento_pessoa_candidatos] ${codigoErro(res.error.message)}`)
      return { ok: false, motivo: motivoVinculo(res.error.message) }
    }
    const pessoas = parseRpc(faturamentoPessoaCandidatosSchema, res, 'faturamento_pessoa_candidatos')
    if (!pessoas) return { ok: false, motivo: 'Resposta inesperada do servidor.' }
    return { ok: true, pessoas }
  } catch (e) {
    console.error(`[faturamento_pessoa_candidatos] exceção: ${e instanceof Error ? e.name : 'desconhecida'}`)
    return { ok: false, motivo: 'Não foi possível buscar agora.' }
  }
}

/** pessoaId = uuid da pessoa escolhida; null/omitido = DESFAZ o vínculo manual (o automático volta, se houver). */
export async function definirVinculoPessoa(empresa: string, pessoaId?: string | null): Promise<RespostaVinculo<{ item: VinculoCliente }>> {
  await requireAreaAction('financeiro/faturamento-corp')
  if (typeof empresa !== 'string' || !empresa.trim() || empresa.length > 300) return { ok: false, motivo: motivoVinculo('EMPRESA_INVALIDA') }
  if (pessoaId != null && !RE_UUID.test(pessoaId)) return { ok: false, motivo: motivoVinculo('PESSOA_INEXISTENTE') }
  try {
    const db = await getServerClient()
    const res = await db.rpc('faturamento_vinculo_definir', pessoaId ? { p_empresa: empresa, p_pessoa_id: pessoaId } : { p_empresa: empresa })
    if (res.error) {
      console.error(`[faturamento_vinculo_definir] ${codigoErro(res.error.message)}`)
      return { ok: false, motivo: motivoVinculo(res.error.message) }
    }
    const item = parseRpc(vinculoClienteSchema, res, 'faturamento_vinculo_definir')
    if (!item) return { ok: false, motivo: 'Resposta inesperada do servidor.' }
    return { ok: true, item }
  } catch (e) {
    console.error(`[faturamento_vinculo_definir] exceção: ${e instanceof Error ? e.name : 'desconhecida'}`)
    return { ok: false, motivo: 'Não foi possível salvar o vínculo agora.' }
  }
}

export async function apagarClientesCorp(ids: number[]): Promise<{ ok: boolean; removidos: number }> {
  await requireAreaAction('financeiro/faturamento-corp')
  if (!Array.isArray(ids) || ids.length === 0) return { ok: false, removidos: 0 }
  try {
    const { data, error } = await rpc('apagar_clientes_corp', { p_ids: ids })
    if (error) return { ok: false, removidos: 0 }
    revalidar()
    return { ok: true, removidos: Number(data?.removidos ?? 0) }
  } catch { return { ok: false, removidos: 0 } }
}
