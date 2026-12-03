import type { MondeDb } from '../ingest'
import type { AlarmeVendasApiDivergencia } from '@/lib/email/template'
import { abrirIncidente, resolverIncidente, marcarNotificado } from '@/lib/ingestao/alarme'
import { enviarAlarmeIngestao } from '@/lib/email/alarme-ingestao'

// Conferência DIÁRIA da base de Vendas pela API contra o upload "Vendas por produto" (v6.6.0, ADR-0186):
// `monde_vp_conferir` compara venda a venda (Σ Valor Total e Σ Receitas por `venda_numero`) as duas bases
// na janela que as duas cobrem, EXCLUINDO dias ainda pendentes de leitura, e separa
//   • "em trânsito" — a venda foi editada no Monde DEPOIS da exportação do upload (menos a folga): é
//     esperado que as duas fontes difiram, não é erro de nenhuma;
//   • "real" — diferença sem explicação por edição posterior: é o que alarma.
//
// O alarme é de ESTADO (condição que persiste até a divergência acabar), não de evento:
//   reais > 0  → abre o incidente (chave fixa; só o 1º dia notifica) e mantém aberto;
//   reais = 0  → resolve;
//   sem upload / retorno ilegível → NÃO abre e NÃO resolve (não se sabe nada).
// Por isso NÃO usa `dispararAlarmeDeEvento`, que resolve o incidente logo depois de notificar.

/** `ingestao.alarme.tipo` — snake_case, como os demais tipos de alarme de ingestão. */
export const TIPO_ALARME_DIVERGENCIA = 'vendas_api_divergencia' as const
/** Chave ESTÁVEL do incidente: há uma única condição "base da API diverge do upload". */
export const CHAVE_ALARME_DIVERGENCIA = 'vendas-api'
export const FOLGA_PADRAO_MIN = 5
export const AMOSTRA_PADRAO = 50
/** Linhas de amostra no e-mail (a lista completa fica em `monde.vendas_produto_conferencia`). */
export const AMOSTRA_NO_EMAIL = 5

export interface ResultadoConferencia {
  sem_upload: boolean
  janela_de: string | null
  janela_ate: string | null
  vendas_upload: number
  vendas_api: number
  iguais: number
  reais: number
  em_transito: number
  dias_pendentes: number
  amostra: unknown[]
}

export type DecisaoConferencia =
  | { acao: 'abrir'; alarme: AlarmeVendasApiDivergencia }
  | { acao: 'resolver' }
  | { acao: 'nada'; motivo: 'sem_upload' | 'resultado_ilegivel' | 'parcial' }

function objeto(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
}

function inteiro(v: unknown): number | null {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v.trim() !== '' ? Number(v) : NaN
  return Number.isInteger(n) && n >= 0 ? n : null
}

function dataOuNulo(v: unknown): string | null {
  return typeof v === 'string' && /^\d{4}-\d{2}-\d{2}/.test(v) ? v.slice(0, 10) : null
}

/**
 * Lê o retorno jsonb de `monde_vp_conferir`. `null` = ilegível (nunca vira "zero divergências": um
 * retorno malformado não pode resolver um alarme aberto). `{sem_upload:true}` não traz contagens.
 */
export function lerResultadoConferencia(data: unknown): ResultadoConferencia | null {
  const o = objeto(data)
  if (!o) return null
  // As três flags do SQL significam "não há o que conferir" (sem carga aplicada do upload, carga inicial da API
  // ainda não começou, ou janela vazia): nenhuma abre nem resolve alarme.
  if (o.sem_upload === true || o.sem_cobertura === true || o.janela_vazia === true) {
    return {
      sem_upload: true, janela_de: null, janela_ate: null, vendas_upload: 0, vendas_api: 0,
      iguais: 0, reais: 0, em_transito: 0, dias_pendentes: 0, amostra: [],
    }
  }
  const reais = inteiro(o.reais)
  const emTransito = inteiro(o.em_transito)
  const vendasUpload = inteiro(o.vendas_upload)
  const vendasApi = inteiro(o.vendas_api)
  const iguais = inteiro(o.iguais)
  // `dias_pendentes` ilegível NÃO vira 0: zero é o que autoriza resolver o alarme (comparação completa).
  const diasPendentes = inteiro(o.dias_pendentes)
  if (reais === null || emTransito === null || vendasUpload === null || vendasApi === null || iguais === null
    || diasPendentes === null) return null
  const janela = objeto(o.janela)
  return {
    sem_upload: false,
    janela_de: dataOuNulo(janela?.de ?? janela?.inicio),
    janela_ate: dataOuNulo(janela?.ate ?? janela?.fim),
    vendas_upload: vendasUpload, vendas_api: vendasApi, iguais, reais, em_transito: emTransito,
    dias_pendentes: diasPendentes,
    amostra: Array.isArray(o.amostra) ? o.amostra : [],
  }
}

/** Campos da amostra que podem ir ao e-mail: número da venda e valores/lado. Nada mais é repassado. */
const CHAVES_VENDA = ['venda_numero', 'venda'] as const
const CHAVES_DIFERENCA = [
  'classe', 'lado', 'tipo', 'valor_upload', 'valor_api', 'receitas_upload', 'receitas_api',
  'valor_total_upload', 'valor_total_api', 'upload_valor_total', 'api_valor_total', 'upload_receitas', 'api_receitas',
] as const

/**
 * A amostra do banco por ALLOWLIST: só o número da venda e os campos de valor/lado conhecidos, como
 * texto curto. Elemento sem número de venda é ignorado; nunca se repassa o objeto cru (nem se serializa
 * chave desconhecida — o e-mail não pode vazar pagante/vendedor se a RPC um dia os devolver).
 */
export function formatarAmostra(amostra: readonly unknown[], max = AMOSTRA_NO_EMAIL): string[] {
  const out: string[] = []
  for (const el of amostra) {
    if (out.length >= max) break
    const o = objeto(el)
    if (!o) continue
    const chaveVenda = CHAVES_VENDA.find((k) => typeof o[k] === 'string' || typeof o[k] === 'number')
    if (!chaveVenda) continue
    const partes: string[] = []
    for (const k of CHAVES_DIFERENCA) {
      const v = o[k]
      if (typeof v === 'number' || (typeof v === 'string' && v.length <= 40)) partes.push(`${k}=${String(v)}`)
    }
    out.push(`venda ${String(o[chaveVenda])}${partes.length ? ` — ${partes.join(', ')}` : ''}`)
  }
  return out
}

/** Decisão PURA do alarme a partir do resultado da conferência. */
export function decidirAlarmeConferencia(r: ResultadoConferencia | null): DecisaoConferencia {
  if (r === null) return { acao: 'nada', motivo: 'resultado_ilegivel' }
  if (r.sem_upload) return { acao: 'nada', motivo: 'sem_upload' }
  if (r.reais > 0) {
    return {
      acao: 'abrir',
      alarme: {
        tipo: TIPO_ALARME_DIVERGENCIA,
        reais: r.reais,
        emTransito: r.em_transito,
        vendasUpload: r.vendas_upload,
        vendasApi: r.vendas_api,
        janelaDe: r.janela_de,
        janelaAte: r.janela_ate,
        amostra: formatarAmostra(r.amostra),
      },
    }
  }
  // Comparação parcial (dias ainda pendentes de leitura — ex.: releitura mensal em curso) não prova que a
  // divergência sumiu: resolver aqui fecharia e reabriria o alarme (com e-mail novo) a cada virada de mês.
  if (r.dias_pendentes > 0) return { acao: 'nada', motivo: 'parcial' }
  return { acao: 'resolver' }
}

/** Dependências de alarme injetáveis (teste). Os defaults são as camadas reais, que nunca lançam. */
export interface DependenciasAlarme {
  abrirIncidente: typeof abrirIncidente
  resolverIncidente: typeof resolverIncidente
  marcarNotificado: typeof marcarNotificado
  enviarAlarmeIngestao: typeof enviarAlarmeIngestao
}

export interface OpcoesConferencia {
  db: MondeDb
  folgaMin?: number
  amostra?: number
  alarmes?: DependenciasAlarme
}

export interface SaidaConferencia {
  resultado: ResultadoConferencia | null
  decisao: DecisaoConferencia
  /** `true` se ESTA execução abriu o incidente e o e-mail saiu. */
  notificado: boolean
}

/**
 * Roda `monde_vp_conferir` e aplica a decisão de alarme. Erro da RPC LANÇA (a rota registra a execução
 * como erro); falha de e-mail NÃO lança — o incidente fica aberto sem `notificado_em` e o vigia reenvia.
 */
export async function executarConferenciaVendas(op: OpcoesConferencia): Promise<SaidaConferencia> {
  const alarmes: DependenciasAlarme = op.alarmes ?? { abrirIncidente, resolverIncidente, marcarNotificado, enviarAlarmeIngestao }
  const { data, error } = await op.db.rpc('monde_vp_conferir', {
    p_folga_min: op.folgaMin ?? FOLGA_PADRAO_MIN,
    p_amostra: op.amostra ?? AMOSTRA_PADRAO,
  })
  if (error) throw new Error(`RPC monde_vp_conferir falhou: ${JSON.stringify(error)}`)

  const resultado = lerResultadoConferencia(data)
  const decisao = decidirAlarmeConferencia(resultado)
  let notificado = false

  if (decisao.acao === 'resolver') {
    await alarmes.resolverIncidente(TIPO_ALARME_DIVERGENCIA, CHAVE_ALARME_DIVERGENCIA)
  } else if (decisao.acao === 'abrir') {
    const aberto = await alarmes.abrirIncidente(TIPO_ALARME_DIVERGENCIA, CHAVE_ALARME_DIVERGENCIA, decisao.alarme)
    if (aberto?.novo) {
      const envio = await alarmes.enviarAlarmeIngestao(decisao.alarme)
      if (envio.ok) {
        await alarmes.marcarNotificado(aberto.id)
        notificado = true
      } else {
        console.error(
          `[monde/vendas-conferencia] envio do alarme "${TIPO_ALARME_DIVERGENCIA}" falhou — incidente ${aberto.id} ` +
          `fica pendente de notificação (o vigia reenvia): ${envio.erro}`,
        )
      }
    }
  } else if (decisao.motivo === 'resultado_ilegivel') {
    console.error('[monde/vendas-conferencia] monde_vp_conferir devolveu formato inesperado — alarme não alterado.', data)
  }
  return { resultado, decisao, notificado }
}
