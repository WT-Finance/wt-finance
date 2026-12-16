'use server'

import { getAdminClient } from '@/lib/supabase/admin'
import { requireAreaAction } from '@/lib/auth/sessao'
import { parseRpc, statusDemonstrativoCompetenciaSchema } from '@/lib/schemas-rpc'
import { lerUltimaCargaAplicada } from '@/lib/ingestao/log'
import type { PessoaRaw } from '@/lib/carga/parse-pessoas'
import { lerFontesBases } from '@/lib/ingestao/fonte-bases-servidor'
import type { FontesBases } from '@/lib/ingestao/fonte-bases'

type BoundRpc = (fn: string, args?: Record<string, unknown>) => Promise<{ data: unknown; error: { message: string } | null }>

// ---------------------------------------------------------------------------
// v6.0.0/M4 — as CINCO bases do contrato de ingestão (`docs/contratos/ingestao-v1.md`)
// migraram para `POST /api/ingestao/{base}` (upload do arquivo CRU pelo card + parse no
// SERVIDOR). As Server Actions de inserir/finalizar em lote que existiam aqui para Vendas,
// Lançamentos por Operação, Lançamentos por Movimentação, Títulos em Aberto e Demonstrativo
// de Competência SAÍRAM — o card não parseia mais essas cinco no navegador (anexo
// `docs/briefings/anexo-v6-0-0-m4-desenho-da-rota.md` §5).
//
// FICAM neste arquivo: as ações de STATUS de todas as bases (o card continua mostrando
// "última atualização · N registros" lendo direto do banco — nenhuma delas processa arquivo)
// e o fluxo completo de Pessoas (fora do contrato — decisão 11 do briefing da versão: "parada,
// viva"). A leitura de sincronização do Monde (não é upload) foi para o Log de Ingestão na
// v6.1.1 — ver `src/app/admin/ingestao/actions.ts`.
// ---------------------------------------------------------------------------

/** Fonte vigente das bases financeiras (v6.6.3/M6c) — mesmo helper de servidor das telas (um só caminho de dado).
 *  Fail-safe: nunca rejeita; erro ⇒ todas em `upload`. O painel mostra "Fonte vigente: API Monde" onde for `api`. */
export async function getFontesBasesAction(): Promise<FontesBases> {
  await requireAreaAction('admin/uploads')
  return lerFontesBases()
}

export async function getLancamentosStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  // Guard ANTES do try: negação de permissão deve lançar, não virar erro amigável.
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const { data, error } = await (supabase.rpc as unknown as BoundRpc).bind(supabase)('get_upload_status')
    if (error) return { error: error.message }
    // v4.20.1: surfaceia ultima_atualizacao (MAX(importado_em)) — antes era descartada,
    // então o card mostrava "Nunca"/valor velho mesmo com o dado fresco no banco.
    const status = data as { lancamentos: { total: number; ultima_atualizacao: string | null } } | null
    return {
      total: status?.lancamentos?.total ?? 0,
      ultima_atualizacao: status?.lancamentos?.ultima_atualizacao ?? null,
    }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

export async function getVendasStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const { data, error } = await (supabase.rpc as unknown as BoundRpc).bind(supabase)('get_upload_status')
    if (error) return { error: error.message }
    const status = data as { vendas: { total: number; ultima_atualizacao: string | null } } | null
    return {
      total: status?.vendas?.total ?? 0,
      ultima_atualizacao: status?.vendas?.ultima_atualizacao ?? null,
    }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// ---------------------------------------------------------------------------
// Pessoas (v4.29.0) — cadastro fiscal do Monde. FORA do contrato de ingestão v1 (decisão 11
// do briefing: "parada, viva" — não é uma das cinco bases). Continua com o pipeline ATÔMICO
// de sempre (0116): limpar_staging_pessoas → inserir_lote_staging_pessoas → validar →
// promover (swap numa transação; o Faturamento depende, a base não pode ficar vazia no meio).
// ---------------------------------------------------------------------------

export async function getPessoasStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const { data, error } = await (supabase.rpc as unknown as BoundRpc).bind(supabase)('status_pessoas')
    if (error) return { error: error.message }
    const status = data as { total: number; ultima_atualizacao: string | null } | null
    return { total: status?.total ?? 0, ultima_atualizacao: status?.ultima_atualizacao ?? null }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

export async function inserirLotePessoasAction(
  lote: PessoaRaw[],
  isFirst: boolean,
): Promise<{ inseridas: number } | { error: string }> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const bound = (supabase.rpc as unknown as BoundRpc).bind(supabase)

    // 1º lote: limpa a STAGING (não-destrutivo; a base viva fica intacta até o swap).
    if (isFirst) {
      const { error: limpErr } = await bound('limpar_staging_pessoas')
      if (limpErr) return { error: `Erro ao preparar a carga: ${limpErr.message}` }
    }

    const { error } = await bound('inserir_lote_staging_pessoas', { p_linhas: lote })
    if (error) return { error: `Erro ao inserir lote: ${error.message}` }

    return { inseridas: lote.length }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

export async function finalizarPessoasAction(
  totalAntes: number,
  totalInseridas: number,
): Promise<{ sucesso: boolean; total_linhas: number; pessoas_count: number; erros: string[] } | { error: string }> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const bound = (supabase.rpc as unknown as BoundRpc).bind(supabase)

    // Pré-validação NÃO-destrutiva (staging tem linhas?). Base atual intacta se reprovar.
    const valRes = await bound('validar_carga_pessoas')
    if (valRes.error) return { error: `Erro na validação da carga: ${valRes.error.message}. A base atual foi preservada.` }
    const validacao = valRes.data as { ok: boolean; total: number; erros: string[] } | null
    if (!validacao?.ok) {
      const msgs = validacao?.erros?.length ? validacao.erros : ['Validação da carga falhou.']
      return { error: `${msgs.join(' ')} A base atual foi preservada.` }
    }

    // Swap ATÔMICO: truncate raw.pessoas + copia staging→raw numa transação. Falha → ROLLBACK.
    const promRes = await bound('promover_carga_pessoas')
    if (promRes.error) return { error: `Erro ao promover a carga (base preservada): ${promRes.error.message}` }
    const promocao = promRes.data as { pessoas_count: number } | null

    return {
      sucesso: true,
      total_linhas: totalInseridas,
      pessoas_count: promocao?.pessoas_count ?? totalInseridas,
      erros: [],
    }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// ---------------------------------------------------------------------------
// Lançamentos por Movimentação / Títulos em Aberto — só STATUS (a carga migrou para
// `POST /api/ingestao/{base}`, v6.0.0/M4; o aplicador do servidor chama
// `regenerar_fluxo_caixa` no fim, lendo as duas bases, como a Server Action já fazia).
// ---------------------------------------------------------------------------

export async function getLancamentosMovimentacaoStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const bound = (supabase.rpc as unknown as BoundRpc).bind(supabase)
    const { data, error } = await bound('status_lancamentos_movimentacao')
    if (error) return { error: error.message }
    const status = data as { total: number; ultima_atualizacao: string | null } | null
    return { total: status?.total ?? 0, ultima_atualizacao: status?.ultima_atualizacao ?? null }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

export async function getTitulosEmAbertoStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const supabase = getAdminClient()
    const bound = (supabase.rpc as unknown as BoundRpc).bind(supabase)
    const { data, error } = await bound('status_titulos_em_aberto')
    if (error) return { error: error.message }
    const status = data as { total: number; ultima_atualizacao: string | null } | null
    return { total: status?.total ?? 0, ultima_atualizacao: status?.ultima_atualizacao ?? null }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// ---------------------------------------------------------------------------
// Demonstrativo de Resultado por COMPETÊNCIA (raw.demonstrativo_competencia) — só STATUS
// (a carga migrou para `POST /api/ingestao/{base}`, v6.0.0/M4; o "alarme de ingestão" —
// contagem e soma do arquivo × gravadas — passou a rodar dentro do aplicador do servidor,
// `src/lib/ingestao/aplicar.ts`).
// ---------------------------------------------------------------------------

/**
 * Status da base de competência, no formato que a UI consome. `soma_centavos` é inteiro
 * (ver o header da 0255).
 *
 * É uma interface EXPLÍCITA, e não o `z.infer` do schema, de propósito: o schema é
 * `.passthrough()` (convenção do projeto — chave extra da RPC não pode falsear o parse),
 * e `passthrough` traz um índice `[k: string]: unknown` que contamina o consumidor —
 * `'error' in status` deixa de estreitar o union e `status.error` vira `unknown`.
 * Tolerância na LEITURA, tipo limpo na FRONTEIRA.
 */
export interface StatusDemonstrativoCompetencia {
  total:              number
  soma_centavos:      number
  pares:              number
  cobertura_de:       string | null
  cobertura_ate:      string | null
  ultima_atualizacao: string | null
}

/**
 * Lê o status pela RPC, validando o SHAPE com Zod.
 *
 * Diferente dos outros `status_*` de upload (cast direto), aqui o retorno alimenta um
 * gate financeiro — então contrato divergente tem de FECHAR o alarme, não abri-lo.
 * `parseRpc` devolve `null` tanto em erro quanto em shape inesperado, e os dois casos
 * viram erro para o chamador: ninguém declara upload conferido sem ter conferido.
 */
async function lerStatusDemonstrativoCompetencia(): Promise<StatusDemonstrativoCompetencia | { error: string }> {
  const supabase = getAdminClient()
  const bound = (supabase.rpc as unknown as BoundRpc).bind(supabase)
  const res = await bound('status_demonstrativo_competencia')
  const status = parseRpc(
    statusDemonstrativoCompetenciaSchema,
    res,
    'status_demonstrativo_competencia',
  )
  if (!status) {
    return { error: 'não foi possível ler o status da base de competência (erro na RPC ou contrato divergente — ver log do servidor)' }
  }
  return {
    total:              status.total,
    soma_centavos:      status.soma_centavos,
    pares:              status.pares,
    cobertura_de:       status.cobertura_de,
    cobertura_ate:      status.cobertura_ate,
    ultima_atualizacao: status.ultima_atualizacao,
  }
}

export async function getDemonstrativoCompetenciaStatusAction(): Promise<
  StatusDemonstrativoCompetencia | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    return await lerStatusDemonstrativoCompetencia()
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// ---------------------------------------------------------------------------
// Contas a receber (v6.4.0) — só STATUS (a carga é `POST /api/ingestao/contas-receber`). Não há RPC
// `status_*` para esta base: o card mostra a contagem e a data da ÚLTIMA CARGA APLICADA
// (`ingestao_carga_ultima`, a mesma fonte do Log de Ingestão). A base é substituída inteira a cada
// carga, então `linhas` da carga = linhas na base. Falha de leitura vira `{ error }` aqui; como nas outras
// bases, quem decide o que mostrar é a página — `statusAntesDoUpload` (upload/page.tsx) usa 0 no "antes"
// quando a leitura falha — e a conferência do servidor, no envio, degrada com aviso.
// ---------------------------------------------------------------------------

export async function getContasReceberStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const r = await lerUltimaCargaAplicada('contas-receber')
    if (!r.ok) return { error: r.erro }
    return { total: r.linha?.linhas ?? 0, ultima_atualizacao: r.linha?.concluido_em ?? null }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// ---------------------------------------------------------------------------
// Lançamentos por Centro de Custo (v6.5.1) — só STATUS (a carga é `POST /api/ingestao/lancamentos-
// centro-custo`). Mesmo molde de Contas a receber: sem RPC `status_*`, o card mostra a contagem e a data
// da ÚLTIMA CARGA APLICADA (`ingestao_carga_ultima`). A raw é substituída inteira a cada carga. Antes da
// 0304 a RPC recusa a base: vira `{ error }` aqui e a página usa 0 no "antes".
// ---------------------------------------------------------------------------

export async function getCentroCustoStatusAction(): Promise<
  { total: number; ultima_atualizacao: string | null } | { error: string }
> {
  await requireAreaAction('admin/uploads')
  try {
    const r = await lerUltimaCargaAplicada('lancamentos-centro-custo')
    if (!r.ok) return { error: r.erro }
    return { total: r.linha?.linhas ?? 0, ultima_atualizacao: r.linha?.concluido_em ?? null }
  } catch (err) {
    return { error: err instanceof Error ? err.message : String(err) }
  }
}

// (A leitura "Sincronização Monde" — `getMondeSincronizacaoStatusAction` — mudou na v6.1.1 para
// `src/app/admin/ingestao/actions.ts`: o cartão passou do Upload para o Log de Ingestão.)
