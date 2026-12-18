import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import type { AlarmeSombraApi, BaseSombra, TipoRegeneracaoSombra } from '@/lib/email/template'
import { dataEmSP } from '@/lib/ingestao/grafo'
import { fmtDataHoraSP } from '@/lib/fmt'
import type { BaseIngestao } from '@/lib/ingestao/bases'
import { abrirIncidente, resolverIncidente, marcarNotificado, comoAlarmeIngestao } from '@/lib/ingestao/alarme'
import { enviarAlarmeIngestao } from '@/lib/email/alarme-ingestao'
import {
  chamar, lerControle, objeto, inteiro, numeroOuNulo, texto, instante, instantesDaConta, maiorInstante,
  FOLGA_PADRAO_MIN, TETOS_PADRAO, type ApiConferencia, type Orcamento, type Tetos,
} from './conferencia'

// Conferência DIÁRIA da SOMBRA das bases financeiras (v6.6.3, M5) — `monde.sb_*`, a leitura das cinco bases pelo espelho
// de contas que roda em paralelo ao upload. Com a base em `upload` (chave de fonte) nenhuma tela usa a sombra; com a base em
// `api` a tela lê a cópia promovida dela — por isso `parada`/`encolheu`/promoção recusada importam. Tudo aqui é vigilância
// (alarme + registro).
// É um PASSO do modo `contas-conferencia` da rota (o cron :05 de hora em hora, já vigiado), depois da conferência do
// espelho (v6.6.2) e isolado dela. Dois tempos:
//   1. SAÚDE (toda execução, só banco): regeneração parada (> 28 h ou inexistente) e sombra que ENCOLHEU viram alarme de
//      estado; condição que sumiu resolve. Sombra que encolheu NÃO é conferida nesta execução.
//   2. CONFERÊNCIA (DIÁRIA: base sem conferência hoje (SP) e com regeneração do seu tipo concluída hoje (SP) — a regeneração
//      roda pelo ciclo da 0324 (horário; mais de uma vez por dia), a conferência não): `monde_sb_conferir*`,
//      classificação item a item (lista nominal, provisória, agregado, sem operação, em trânsito pela PROVA no banco;
//      o resto passa pela Fase B sob o lock da API — releitura do detalhe e /logs, a mesma decisão da v6.6.2),
//      gravação (`monde_sb_conferencia_gravar`) e alarme de estado por base (`reais > 0` abre; execução completa com
//      `reais = 0` resolve). "Sem operação" e `sem_operacao` NUNCA alarmam (D7/D11).
// D6: nada que seja nome/descrição entra em log, resumo ou e-mail. A `chave` do item (a do grão `dre` carrega o centro de
// custo; a de `operacao_tipo_mes`, a operação) só vai ao banco, NUNCA ao log nem ao e-mail: a amostra usa só item COM número.

export const TIPO_ALARME_SOMBRA = 'sombra_api' as const
/** As 4 bases conferidas por ESTE arquivo (a sombra principal e a da Operação). O `demonstrativo` (v6.6.4) é `BaseSombra`
 *  para alarme/rótulo, mas tem regeneração e conferência próprias em `../demonstrativo/conferencia.ts`. */
export const BASES_SOMBRA = ['fluxo', 'centro', 'contas-receber', 'operacao'] as const
export type BaseSombraConferida = (typeof BASES_SOMBRA)[number]

/** De qual regeneração cada base depende. */
export const REGENERACAO_DA_BASE: Record<BaseSombraConferida, TipoRegeneracaoSombra> = {
  fluxo: 'principal', centro: 'principal', 'contas-receber': 'principal', operacao: 'operacao',
}

/** Regeneração mais velha que isto (ou inexistente) = parada. Desde a 0324 o ciclo é horário (só regenera quando o espelho
 *  mudou); o limite de 28 h vem da época da regeneração diária e segue valendo. */
export const HORAS_PARADA = 28
/** Tabela-sombra abaixo de 90% da regeneração anterior (ou zerada) = encolheu. */
export const PISO_ENCOLHEU = 0.9
/** Linhas de amostra no e-mail (a lista completa fica em `monde.sb_divergencia`). */
export const AMOSTRA_NA_SOMBRA = 10
export const PREFIXO_ALARME_PENDENTE_SOMBRA = 'sb_alarme_pendente:'
export const chaveAlarmePendenteSombra = (base: BaseSombra) => `${PREFIXO_ALARME_PENDENTE_SOMBRA}${base}`
/** Chave estável do incidente: motivo + alvo (a base para `divergencia`; o tipo de regeneração para os outros). */
export const chaveAlarmeSombra = (motivo: AlarmeSombraApi['motivo'], alvo: string) => `${motivo}:${alvo}`

const GRAOS_AGREGADOS: ReadonlySet<string> = new Set(['dre', 'operacao_tipo_mes'])
const PEDACO = 2000   // `monde_sb_prova` aceita até 2000 números por chamada

export type ClasseSombra =
  | 'em_transito' | 'real' | 'provisoria' | 'lista_nominal' | 'nao_classificada' | 'agregado' | 'sem_operacao'

// ── Leitura dos retornos das RPCs (ilegível ⇒ null; nunca vira "zero divergências") ────────────────────────────────

function dia(v: unknown): string | null {
  return typeof v === 'string' && /^\d{4}-\d{2}-\d{2}/.test(v) ? v.slice(0, 10) : null
}
function lerJanela(v: unknown): { inicio: string | null; fim: string | null } | null {
  const o = objeto(v)
  return o ? { inicio: dia(o.inicio), fim: dia(o.fim) } : null
}
/** Campo opcional: ausente/nulo ⇒ `null`; presente mas do tipo errado ⇒ `undefined` (o item inteiro fica ilegível). */
function opcional<T>(v: unknown, ler: (x: unknown) => T | null): T | null | undefined {
  if (v === null || v === undefined) return null
  const r = ler(v)
  return r === null ? undefined : r
}
const textoOuVazio = (v: unknown): string | null => (typeof v === 'string' ? v : null)

export interface ItemSombra {
  chave: string
  grao: string
  numero: string | null
  mes: string | null
  valorUpload: number | null
  valorSombra: number | null
  diferenca: number
  listaNominal: boolean
  provisoria: boolean
}

function lerItem(v: unknown): ItemSombra | null {
  const o = objeto(v)
  if (!o) return null
  const chave = texto(o.chave)
  const grao = texto(o.grao)
  if (!chave || !grao) return null
  const numeroBruto = opcional(o.numero, textoOuVazio)
  const mes = opcional(o.mes, textoOuVazio)
  const vu = opcional(o.valor_upload, numeroOuNulo)
  const vs = opcional(o.valor_sombra, numeroOuNulo)
  const dif = opcional(o.diferenca, numeroOuNulo)
  if (numeroBruto === undefined || mes === undefined || vu === undefined || vs === undefined || dif === undefined) return null
  const ln = o.lista_nominal === undefined || o.lista_nominal === null ? false : o.lista_nominal
  const pv = o.provisoria === undefined || o.provisoria === null ? false : o.provisoria
  if (typeof ln !== 'boolean' || typeof pv !== 'boolean') return null
  return {
    chave, grao,
    numero: numeroBruto === null || numeroBruto === '' ? null : numeroBruto,
    mes: mes === null || mes === '' ? null : mes,
    valorUpload: vu, valorSombra: vs,
    diferenca: dif ?? Math.round(((vs ?? 0) - (vu ?? 0)) * 1e9) / 1e9,
    listaNominal: ln, provisoria: pv,
  }
}

export type SituacaoSemConferencia = 'sem_sombra' | 'sem_upload' | 'sem_janela'
export interface ConferirSombraOk {
  situacao: 'ok'
  janela: { inicio: string | null; fim: string | null } | null
  contagens: Record<string, unknown>
  divergentes: ItemSombra[]
  truncado: boolean
  /** `t_upload` (ms) do envelope — só `monde_sb_conferir_operacao` o devolve; as outras três bases: `null`. */
  tUpload: number | null
}
export type ConferirSombraLido =
  | { situacao: SituacaoSemConferencia; janela: { inicio: string | null; fim: string | null } | null }
  | ConferirSombraOk

/** Lê o envelope de `monde_sb_conferir` / `monde_sb_conferir_operacao`. `null` = ilegível. */
export function lerConferirSombra(data: unknown): ConferirSombraLido | null {
  const o = objeto(data)
  if (!o) return null
  if (o.situacao === 'sem_sombra' || o.situacao === 'sem_upload' || o.situacao === 'sem_janela') {
    return { situacao: o.situacao, janela: lerJanela(o.janela) }
  }
  if (o.situacao !== 'ok') return null
  const contagens = objeto(o.contagens)
  if (!contagens || !Array.isArray(o.divergentes)) return null
  if (o.truncado !== undefined && typeof o.truncado !== 'boolean') return null
  // 0323: o teto é POR GRÃO (`contagens.<grao>.truncado`); o `truncado` de topo, se vier, vale em OU com os dos grãos.
  const truncado = o.truncado === true || Object.values(contagens).some((v) => objeto(v)?.truncado === true)
  const divergentes: ItemSombra[] = []
  for (const el of o.divergentes) {
    const it = lerItem(el)
    if (!it) return null
    divergentes.push(it)
  }
  return { situacao: 'ok', janela: lerJanela(o.janela), contagens, divergentes, truncado, tUpload: instante(texto(o.t_upload)) }
}

export interface ProvaLida {
  contas: string[]
  /** Início (ms) da alteração conhecida da conta; `null` = nenhuma. */
  altInicio: number | null
  /** Quando o detalhe da conta foi lido pela última vez (ms); `null` = nunca. */
  detLidoEm: number | null
  comissao: boolean
}
export interface ProvasLidas {
  tUpload: number
  porNumero: Map<string, ProvaLida>
  /** `true` se os lotes de `monde_sb_prova` (≤ 2000 números cada) vieram com `t_upload` diferente ⇒ upload mudou no meio. */
  tUploadDivergente?: boolean
}
const PROVA_VAZIA: ProvaLida = { contas: [], altInicio: null, detLidoEm: null, comissao: false }

/** Lê o retorno de `monde_sb_prova`. `null` = ilegível. */
export function lerProvas(data: unknown): ProvasLidas | null {
  const o = objeto(data)
  if (!o) return null
  const t = instante(texto(o.t_upload))
  if (t === null || !Array.isArray(o.provas)) return null
  const porNumero = new Map<string, ProvaLida>()
  for (const el of o.provas) {
    const p = objeto(el)
    const numero = p ? texto(p.numero) : null
    if (!p || !numero) return null
    const ids = p.conta_ids === null || p.conta_ids === undefined ? [] : p.conta_ids
    if (!Array.isArray(ids) || !ids.every((c) => typeof c === 'string')) return null
    const alt = p.alt_inicio === null || p.alt_inicio === undefined ? null : instante(p.alt_inicio)
    const det = p.det_lido_em === null || p.det_lido_em === undefined ? null : instante(p.det_lido_em)
    if ((p.alt_inicio !== null && p.alt_inicio !== undefined && alt === null)
      || (p.det_lido_em !== null && p.det_lido_em !== undefined && det === null)) return null
    if (p.comissao !== undefined && p.comissao !== null && typeof p.comissao !== 'boolean') return null
    porNumero.set(numero, { contas: ids as string[], altInicio: alt, detLidoEm: det, comissao: p.comissao === true })
  }
  return { tUpload: t, porNumero }
}

export interface RegeneracaoLida {
  concluidaEm: number
  contagens: Record<string, unknown>
  avisos: Record<string, unknown>
}
export interface SaudeLida {
  /** Relógio DO BANCO (ms) — a idade da regeneração não depende do relógio do servidor da rota. */
  agora: number
  regeneracao: Record<TipoRegeneracaoSombra, RegeneracaoLida[]>
  /** Instante (ms) da última conferência da base; `null` = nunca. */
  conferencias: Record<BaseSombraConferida, number | null>
  /** Última promoção de cada base com chave `api` (0325). `[]` = nenhuma base em `api`; `null` = a chave `promocao` não veio
   *  ou não é lista (ILEGÍVEL: nenhum alarme de promoção abre nem resolve). */
  promocao: PromocaoLida[] | null
  /** Bases da chave cujo item de `promocao` veio malformado: o alarme delas não abre nem resolve. */
  promocaoIlegivel: BaseIngestao[]
}

export type SituacaoPromocao = 'ok' | 'sem_mudanca' | 'encolheu' | 'pulado'
export interface PromocaoLida {
  base: BaseIngestao
  situacao: SituacaoPromocao
  linhas: number | null
  linhasAntes: number | null
}

/** As seis bases da chave de fonte (`monde.sb_fonte`, 0325; o Demonstrativo entrou na v6.6.4). */
export const BASES_FONTE: readonly BaseIngestao[] = [
  'lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber', 'lancamentos-centro-custo', 'lancamentos-operacao',
  'demonstrativo-competencia',
]

/** `promocao` não derruba a saúde, mas NUNCA vira "voltou a upload" por palpite (fail-open): chave ausente/não-array ou item
 *  que não se atribui a uma base ⇒ `null` (ilegível: nenhum alarme de promoção abre nem resolve); item de base conhecida com
 *  `situacao` ausente/não textual ⇒ aquela base fica em `ilegiveis` (não abre nem resolve o dela); base desconhecida é ignorada.
 *  Array vazio é legível: nenhuma base em `api`. */
function lerPromocoes(v: unknown): { lidas: PromocaoLida[]; ilegiveis: BaseIngestao[] } | null {
  if (!Array.isArray(v)) {
    console.error('[contas/conferencia-sombra] monde_sb_saude: a chave `promocao` não veio ou não é uma lista — alarmes de promoção não alterados.')
    return null
  }
  const lidas: PromocaoLida[] = []
  const ilegiveis: BaseIngestao[] = []
  for (const el of v) {
    const p = objeto(el)
    if (!p || typeof p.base !== 'string') {
      console.error('[contas/conferencia-sombra] monde_sb_saude: item de `promocao` sem base legível — alarmes de promoção não alterados.')
      return null
    }
    if (!BASES_FONTE.includes(p.base as BaseIngestao)) continue
    const base = p.base as BaseIngestao
    if (typeof p.situacao !== 'string') {
      console.error(`[contas/conferencia-sombra] monde_sb_saude: item de \`promocao\` malformado para a base ${base} — alarme dela não alterado.`)
      ilegiveis.push(base)
      continue
    }
    const situacao: SituacaoPromocao = p.situacao === 'ok' || p.situacao === 'sem_mudanca' || p.situacao === 'encolheu' ? p.situacao : 'pulado'
    lidas.push({ base, situacao, linhas: numeroOuNulo(p.linhas) ?? null, linhasAntes: numeroOuNulo(p.linhas_antes) ?? null })
  }
  return { lidas, ilegiveis }
}

function lerRegeneracoes(v: unknown): RegeneracaoLida[] | null {
  const o = objeto(v)
  if (!o || !Array.isArray(o.ultimas)) return null
  const out: RegeneracaoLida[] = []
  for (const el of o.ultimas) {
    const r = objeto(el)
    const t = r ? instante(r.concluida_em) : null
    if (!r || t === null) return null
    out.push({ concluidaEm: t, contagens: objeto(r.contagens) ?? {}, avisos: objeto(r.avisos) ?? {} })
  }
  return out
}

/** Lê o retorno de `monde_sb_saude`. `null` = ilegível (não abre, não resolve, não confere). */
export function lerSaude(data: unknown): SaudeLida | null {
  const o = objeto(data)
  if (!o) return null
  const agora = instante(o.agora)
  const principal = lerRegeneracoes(o.regeneracao)
  const operacao = lerRegeneracoes(o.operacao)
  const conf = objeto(o.conferencias)
  if (agora === null || principal === null || operacao === null || !conf) return null
  const conferencias = {} as Record<BaseSombraConferida, number | null>
  for (const base of BASES_SOMBRA) {
    const v = conf[base]
    if (v === null || v === undefined) { conferencias[base] = null; continue }
    const t = instante(v)
    if (t === null) return null
    conferencias[base] = t
  }
  const promocao = lerPromocoes(o.promocao)
  return {
    agora, regeneracao: { principal, operacao }, conferencias,
    promocao: promocao === null ? null : promocao.lidas, promocaoIlegivel: promocao === null ? [] : promocao.ilegiveis,
  }
}

export interface GravacaoSombra {
  reais: number
  reaisNovos: number
  /** `nao_classificadas` que a RPC promoveu a real NESTA execução (3ª sem prova); `null` = o retorno não informou. */
  promovidas: number | null
  /** Reais desta execução com 3+ execuções SEM prova (0323) — o que o e-mail chama de "sem prova"; `null` = não informou. */
  reaisSemProva: number | null
}
/** Lê o retorno de `monde_sb_conferencia_gravar` (o da sombra NÃO traz `completa`: ela é calculada aqui). */
export function lerGravacaoSombra(data: unknown): GravacaoSombra | null {
  const o = objeto(data)
  if (!o) return null
  const reais = inteiro(o.reais)
  if (reais === null) return null
  return { reais, reaisNovos: inteiro(o.reais_novos) ?? 0, promovidas: inteiro(o.promovidas), reaisSemProva: inteiro(o.reais_sem_prova) }
}

// ── Saúde (pura) ──────────────────────────────────────────────────────────────────────────────────────────────────

const numPt = (n: number) => n.toLocaleString('pt-BR')

/** Tabelas-sombra vigiadas (lista FECHADA: `fato_sem_*`/`*_numeros`/fotos caírem não é encolher). */
const TABELAS_PRINCIPAL: { rotulo: string; chaves: string[] }[] = [
  { rotulo: 'Movimentação', chaves: ['movimentacao'] },
  { rotulo: 'Em aberto', chaves: ['aberto'] },
  { rotulo: 'Contas a receber', chaves: ['contas_receber'] },
  { rotulo: 'Rateio de centro de custo', chaves: ['rateio'] },
  { rotulo: 'Fato de fluxo (realizado + previsto)', chaves: ['fato_realizado', 'fato_previsto'] },
]
const TABELAS_OPERACAO: { rotulo: string; chaves: string[] }[] = [
  { rotulo: 'Linhas da Operação', chaves: ['linhas'] },
]

/** Soma das chaves; `null` se alguma não for número (retorno estranho não vira "zero"). */
function contagemDe(c: Record<string, unknown>, chaves: string[]): number | null {
  let s = 0
  for (const k of chaves) {
    const v = c[k]
    if (typeof v !== 'number' || !Number.isFinite(v)) return null
    s += v
  }
  return s
}

/** Linhas 'rótulo: antes → depois' das tabelas que encolheram (vazio = saudável). Pura. */
export function tabelasQueEncolheram(
  tipo: TipoRegeneracaoSombra, atual: RegeneracaoLida, anterior: RegeneracaoLida | null,
): string[] {
  const out: string[] = []
  for (const t of tipo === 'principal' ? TABELAS_PRINCIPAL : TABELAS_OPERACAO) {
    const a = contagemDe(atual.contagens, t.chaves)
    if (a === null) continue
    const p = anterior ? contagemDe(anterior.contagens, t.chaves) : null
    if (a === 0 || (p !== null && p > 0 && a < PISO_ENCOLHEU * p)) {
      out.push(p === null ? `${t.rotulo}: ${numPt(a)}` : `${t.rotulo}: ${numPt(p)} → ${numPt(a)}`)   // sem anterior: só o atual
    }
  }
  // `linhas_venda_sem_operacao` NÃO entra: varia com a fila de vendas ainda não lidas, não é encolhimento (vai ao resumo).
  return out
}

/** Rótulos (fixos, sem nome) das tabelas vigiadas cuja contagem veio ausente ou não numérica na regeneração — nunca mudo. */
export function tabelasSemContagem(tipo: TipoRegeneracaoSombra, atual: RegeneracaoLida): string[] {
  return (tipo === 'principal' ? TABELAS_PRINCIPAL : TABELAS_OPERACAO)
    .filter((t) => contagemDe(atual.contagens, t.chaves) === null).map((t) => t.rotulo)
}

/** Dia ('YYYY-MM-DD') de um instante (ms) no fuso de São Paulo — o helper único `dataEmSP`, sem fatiar string ISO. */
const diaSP = (ms: number): string => dataEmSP(new Date(ms).toISOString())

/** 'DD/MM/AAAA às HH:MM' (SP) — o helper único `fmtDataHoraSP`. */
const dataHoraSP = (ms: number): string => fmtDataHoraSP(new Date(ms).toISOString())

export interface AvaliacaoSaude {
  /** Todas as condições de saúde PRESENTES agora; as ausentes resolvem. */
  parada: Partial<Record<TipoRegeneracaoSombra, Extract<AlarmeSombraApi, { motivo: 'parada' }>>>
  encolheu: Partial<Record<TipoRegeneracaoSombra, Extract<AlarmeSombraApi, { motivo: 'encolheu' }>>>
  /** Promoção que encolheu, por base da chave de fonte (a última promoção da base é `encolheu`). */
  promocaoEncolheu: Partial<Record<BaseIngestao, Extract<AlarmeSombraApi, { motivo: 'promocao_encolheu' }>>>
  /** Bases da chave cujo alarme de promoção deve RESOLVER: última promoção `ok`/`sem_mudanca` ou base sem promoção
   *  (voltou a upload, com a lista LEGÍVEL). Base com `pulado` ou item ilegível, e toda base se a `promocao` é ilegível,
   *  não entram aqui nem em `promocaoEncolheu`: não abre nem resolve. */
  promocaoResolver: BaseIngestao[]
  /** Bases sem conferência hoje (SP) e com regeneração do seu tipo concluída hoje (SP), que NÃO estão bloqueadas. */
  devidas: BaseSombra[]
  /** Bases cujo tipo de regeneração encolheu: não são conferidas nesta execução. */
  bloqueadas: BaseSombra[]
  /** `avisos.linhas_venda_sem_operacao` da última regeneração da Operação — só número no resumo, sem alarme. */
  linhasVendaSemOperacao: number | null
}

export function avaliarSaude(s: SaudeLida): AvaliacaoSaude {
  const parada: AvaliacaoSaude['parada'] = {}
  const encolheu: AvaliacaoSaude['encolheu'] = {}
  for (const tipo of ['principal', 'operacao'] as const) {
    const regs = s.regeneracao[tipo]
    const ultima = regs[0] ?? null
    if (ultima === null || s.agora - ultima.concluidaEm > HORAS_PARADA * 3_600_000) {
      parada[tipo] = {
        tipo: TIPO_ALARME_SOMBRA, motivo: 'parada', alvo: tipo,
        horasSemRegenerar: ultima === null ? null : Math.floor((s.agora - ultima.concluidaEm) / 3_600_000),
        ultimaRegeneracaoEm: ultima === null ? null : dataHoraSP(ultima.concluidaEm),
      }
    }
    if (ultima !== null) {
      const detalhes = tabelasQueEncolheram(tipo, ultima, regs[1] ?? null)
      if (detalhes.length > 0) encolheu[tipo] = { tipo: TIPO_ALARME_SOMBRA, motivo: 'encolheu', alvo: tipo, detalhes }
    }
  }
  const promocaoEncolheu: AvaliacaoSaude['promocaoEncolheu'] = {}
  const promocaoResolver: BaseIngestao[] = []
  // `promocao` ilegível (null) ⇒ nada abre nem resolve; só lista LEGÍVEL sem a base significa "voltou a upload".
  for (const base of s.promocao === null ? [] : BASES_FONTE) {
    if (s.promocaoIlegivel.includes(base)) continue
    const p = s.promocao!.find((x) => x.base === base)
    if (!p) { promocaoResolver.push(base); continue }
    if (p.situacao === 'encolheu') {
      promocaoEncolheu[base] = { tipo: TIPO_ALARME_SOMBRA, motivo: 'promocao_encolheu', alvo: base, linhasAntes: p.linhasAntes, linhasDepois: p.linhas }
    } else if (p.situacao !== 'pulado') promocaoResolver.push(base)
  }
  const devidas: BaseSombra[] = []
  const bloqueadas: BaseSombra[] = []
  for (const base of BASES_SOMBRA) {
    const tipo = REGENERACAO_DA_BASE[base]
    if (encolheu[tipo]) { bloqueadas.push(base); continue }
    // v6.6.3/M6a: a regeneração roda pelo ciclo (várias vezes por dia); a conferência segue DIÁRIA. Devida = sem conferência hoje (SP) E
    // com regeneração do tipo da base concluída hoje (SP). "Hoje" = o dia SP do relógio do BANCO (`s.agora`).
    const hoje = diaSP(s.agora)
    if (!s.regeneracao[tipo].some((r) => diaSP(r.concluidaEm) === hoje)) continue
    const conf = s.conferencias[base]
    if (conf === null || diaSP(conf) !== hoje) devidas.push(base)
  }
  const sem = s.regeneracao.operacao[0]?.avisos.linhas_venda_sem_operacao
  return { parada, encolheu, promocaoEncolheu, promocaoResolver, devidas, bloqueadas, linhasVendaSemOperacao: typeof sem === 'number' ? sem : null }
}

// ── Classificação estática (pura) ─────────────────────────────────────────────────────────────────────────────────

/**
 * Classe que NÃO precisa de prova, ou `'prova'` (item com número que ainda precisa dela). Ordem: lista nominal →
 * provisória → grão agregado → sem número (`nao_classificada` NÃO bloqueante) → prova. O critério de "sem número" é o
 * NÚMERO nulo, não o grão (o `fluxo` também emite `numero_mes` com número vazio).
 */
export function classificarEstatico(item: ItemSombra): ClasseSombra | 'prova' {
  if (item.listaNominal) return 'lista_nominal'
  if (item.provisoria) return 'provisoria'
  if (GRAOS_AGREGADOS.has(item.grao)) return 'agregado'
  // `sem_numero_venda_mes` (chave `sv|…`, campo `venda_numero`) é sem número por definição, mesmo que o campo venha preenchido.
  if (item.numero === null || item.grao === 'sem_numero_venda_mes') return 'nao_classificada'
  return 'prova'
}

const valorPt = (v: number | null) =>
  v === null ? '—' : v.toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 6 })

/** Linha da amostra do e-mail: `número · mês · upload × sombra`. SÓ para item COM número (a chave pode ter nome). */
export function linhaAmostraSombra(item: ItemSombra & { numero: string }): string {
  return `${item.numero.slice(0, 40)} · ${item.mes ?? '—'} · ${valorPt(item.valorUpload)} × ${valorPt(item.valorSombra)}`
}

// ── Decisão de alarme (pura) ──────────────────────────────────────────────────────────────────────────────────────

export type DecisaoAlarmeSombra =
  | { acao: 'abrir'; alarme: AlarmeSombraApi }
  | { acao: 'resolver' }
  | { acao: 'nada'; motivo: 'resultado_ilegivel' | 'incompleta' }

/**
 * `g` = retorno LIDO de `monde_sb_conferencia_gravar` (`null` = ilegível: não abre nem resolve). `completa` é calculada
 * aqui (situação ok, lista não truncada, nenhum item COM número `nao_classificada`, Fase B não cortada para a base).
 * `reais > 0` abre; completa com `reais = 0` resolve; o resto não mexe. `em_transito`, `sem_operacao`, `agregado`,
 * `lista_nominal` e `provisoria` nunca alarmam.
 */
export function decidirAlarmeSombra(
  base: BaseSombra, g: GravacaoSombra | null, completa: boolean,
  info: { emTransito: number; amostra: string[]; semProva: number },
): DecisaoAlarmeSombra {
  if (g === null) return { acao: 'nada', motivo: 'resultado_ilegivel' }
  if (g.reais > 0) {
    return {
      acao: 'abrir',
      alarme: {
        tipo: TIPO_ALARME_SOMBRA, motivo: 'divergencia', alvo: base, reais: g.reais,
        emTransito: info.emTransito, semProva: info.semProva, amostra: info.amostra.slice(0, AMOSTRA_NA_SOMBRA),
      },
    }
  }
  return completa ? { acao: 'resolver' } : { acao: 'nada', motivo: 'incompleta' }
}

type DecisaoAplicavel = Extract<DecisaoAlarmeSombra, { acao: 'abrir' | 'resolver' }>

/** Lê a decisão guardada em `sb_alarme_pendente:<base>`. `null` = ilegível (a chave fica; a base sai `erro`). */
export function lerDecisaoPendenteSombra(valor: string, base: BaseSombra): (DecisaoAplicavel & { em: number | null }) | null {
  let o: Record<string, unknown> | null
  try { o = objeto(JSON.parse(valor)) } catch { return null }
  if (!o) return null
  const em = typeof o.em === 'string' ? instante(o.em) : null   // quando a decisão foi guardada (ausente ⇒ não envelhece)
  if (o.acao === 'resolver') return { acao: 'resolver', em }
  if (o.acao !== 'abrir') return null
  const alarme = comoAlarmeIngestao(TIPO_ALARME_SOMBRA, o.alarme)
  if (!alarme || alarme.tipo !== TIPO_ALARME_SOMBRA || alarme.motivo !== 'divergencia' || alarme.alvo !== base) return null
  return { acao: 'abrir', alarme, em }
}

/** Decisão de ABRIR guardada há mais que isto é descartada: a conferência do dia seguinte decide de novo. */
export const HORAS_PENDENTE_ABRIR_VELHO = 26

// ── Execução ──────────────────────────────────────────────────────────────────────────────────────────────────────

export interface ContagensSombra {
  /** Itens divergentes lidos (até 2000; `truncado` diz se há mais). */
  divergentes: number
  truncado: boolean
  emTransito: number
  /** Itens que ESTA execução classificou como reais (a RPC pode contar mais: promoção da 3ª execução). */
  reaisLocais: number
  listaNominal: number
  provisoria: number
  agregado: number
  semOperacao: number
  /** Itens SEM número `nao_classificada` — não bloqueiam. */
  semNumero: number
  /** Itens COM número `nao_classificada` — bloqueiam a resolução do alarme. */
  naoClassificadas: number
  /** `reais` e `reais_novos` do retorno da gravação; `null` = gravação ilegível. */
  reais: number | null
  reaisNovos: number | null
}

export interface SaidaBaseSombra {
  base: BaseSombra
  situacao: 'nao_devida' | 'bloqueada' | 'parcial' | 'conferida' | 'pulado' | 'erro'
  /** Texto curto, sem nome. */
  motivo: string | null
  contagens: ContagensSombra | null
  /** `true` se ESTA execução abriu o incidente de divergência e o e-mail saiu. */
  notificado: boolean
}

export interface ResumoSombra {
  saude: {
    parada: Record<TipoRegeneracaoSombra, boolean>
    encolheu: Record<TipoRegeneracaoSombra, boolean>
    /** Bases da chave de fonte cuja última promoção encolheu (a cópia anterior segue valendo). */
    promocaoEncolheu: BaseIngestao[]
    /** Alarmes de saúde: `abertos` = aberturas NOVAS desta execução (incidente já aberto não conta); `resolvidos` = resoluções
     *  chamadas (a RPC é tolerante); `falhas` = os que não puderam ser aplicados (serão refeitos na próxima hora). */
    alarmes: { abertos: number; notificados: number; resolvidos: number; falhas: number }
    /** `linhas_venda_sem_operacao` da última regeneração da Operação (só número; sem alarme, sem bloqueio). */
    linhasVendaSemOperacao: number | null
  }
  bases: SaidaBaseSombra[]
  /** Contas relidas / consultas de /logs / buscas por número gastas na Fase B (`null` = a Fase B não rodou). */
  faseB: { releituras: number; logs: number; buscas: number; falha: boolean } | null
}

/** `erro` se alguma base (ou a saúde, via exceção) falhou; o resto não muda o status da execução do vigia. */
export function statusDaSombra(r: ResumoSombra): 'ok' | 'erro' {
  return r.bases.some((b) => b.situacao === 'erro') ? 'erro' : 'ok'
}

export interface OpcoesConferenciaSombra {
  db: MondeDb
  /** Toma o lock e entrega a API; `null` = lock não obtido. Só é chamado se houver item que precise de prova na API. */
  comApi: <T>(fn: (api: ApiConferencia) => Promise<T>) => Promise<T | null>
  onLog: (msg: string) => void
  alarme?: DependenciasAlarme
  tetos?: Partial<Tetos>
  folgaMin?: number
  /** Recuo-base (ms) entre as tentativas de gravar a decisão pendente (1×, 2×). Padrão 1000; 0 = sem espera (testes). */
  recuoPendenteMs?: number
}

const RECUO_PENDENTE_PADRAO_MS = 1000
const TENTATIVAS_PENDENTE = 3

interface EmAndamento {
  base: BaseSombra
  lido: ConferirSombraOk
  /** Paralelo a `lido.divergentes`; `'prova'` = ainda precisa da Fase B. */
  classes: (ClasseSombra | 'prova')[]
  /** Paralelo a `lido.divergentes`: a Fase B de fato TENTOU provar o número (releitura, /logs ou busca) — vai ao banco como
   *  `prova_tentada`, o único que conta para a 3ª execução sem prova. */
  provaTentada: boolean[]
  tUpload: number | null
  corte: number | null
  provas: Map<string, ProvaLida>
}

function conferirDe(base: BaseSombra): { fn: string; args: Record<string, unknown> } {
  return base === 'operacao'
    ? { fn: 'monde_sb_conferir_operacao', args: {} }
    : { fn: 'monde_sb_conferir', args: { p_base: base } }
}

/** `monde_sb_prova` em pedaços de 2000 números. `null` = ilegível em algum pedaço. */
async function provaDe(db: MondeDb, base: BaseSombra, numeros: string[]): Promise<ProvasLidas | null> {
  let tUpload: number | null = null
  let divergente = false
  const porNumero = new Map<string, ProvaLida>()
  const distintos = [...new Set(numeros)]
  for (let i = 0; i < distintos.length; i += PEDACO) {
    const r = lerProvas(await chamar(db, 'monde_sb_prova', { p_base: base, p_numeros: distintos.slice(i, i + PEDACO) }))
    if (r === null) return null
    if (tUpload !== null && r.tUpload !== tUpload) divergente = true   // upload novo entre os lotes
    tUpload = tUpload ?? r.tUpload
    for (const [n, p] of r.porNumero) porNumero.set(n, p)
  }
  return tUpload === null ? null : { tUpload, porNumero, tUploadDivergente: divergente }
}

interface RegistroAlteracao { conta_id: string; inicio: string; fim: string; fonte: 'logs' }

export async function executarConferenciaSombra(op: OpcoesConferenciaSombra): Promise<ResumoSombra> {
  const alarmes: DependenciasAlarme = op.alarme ?? { abrirIncidente, resolverIncidente, marcarNotificado, enviarAlarmeIngestao }
  const tetos: Tetos = { ...TETOS_PADRAO, ...op.tetos }
  const folgaMs = (op.folgaMin ?? FOLGA_PADRAO_MIN) * 60_000
  const saidas = new Map<BaseSombra, SaidaBaseSombra>()
  const pendenteRetido = new Map<BaseSombra, { msg: string; ilegivel: boolean }>()
  const notificadoNaReaplicacao = new Set<BaseSombra>()

  const saida = (base: BaseSombra, situacao: SaidaBaseSombra['situacao'], motivo: string | null, contagens: ContagensSombra | null = null): SaidaBaseSombra =>
    ({ base, situacao, motivo, contagens, notificado: false })
  const falhou = (base: BaseSombra, e: unknown) => {
    const msg = e instanceof Error ? e.message : String(e)
    op.onLog(`[contas/conferencia-sombra] ${base}: erro — ${msg}`)
    saidas.set(base, saida(base, 'erro', msg.slice(0, 300)))
  }

  // ── Alarmes (genérico: motivo + alvo) ──
  /** `novo` = ESTA aplicação abriu um incidente que não existia (abertura nova). */
  type Aplicacao = { notificado: boolean; falha: string | null; novo: boolean }
  const abrir = async (chave: string, alarme: AlarmeSombraApi): Promise<Aplicacao> => {
    const aberto = await alarmes.abrirIncidente(TIPO_ALARME_SOMBRA, chave, alarme)
    if (!aberto) return { notificado: false, falha: 'abrir o incidente falhou', novo: false }
    if (!aberto.novo) return { notificado: false, falha: null, novo: false }
    const envio = await alarmes.enviarAlarmeIngestao(alarme)
    if (!envio.ok) {
      op.onLog(`[contas/conferencia-sombra] envio do alarme "${TIPO_ALARME_SOMBRA}" (${chave}) falhou — incidente ${aberto.id} fica pendente de notificação (o vigia reenvia): ${envio.erro}`)
      return { notificado: false, falha: null, novo: true }
    }
    await alarmes.marcarNotificado(aberto.id)
    return { notificado: true, falha: null, novo: true }
  }
  const resolver = async (chave: string): Promise<Aplicacao> => {
    const ok = await alarmes.resolverIncidente(TIPO_ALARME_SOMBRA, chave)
    return ok === false ? { notificado: false, falha: 'resolver o incidente falhou', novo: false } : { notificado: false, falha: null, novo: false }
  }
  const aplicar = (base: BaseSombra, d: DecisaoAlarmeSombra): Promise<Aplicacao> => {
    const chave = chaveAlarmeSombra('divergencia', base)
    if (d.acao === 'abrir') return abrir(chave, d.alarme)
    if (d.acao === 'resolver') return resolver(chave)
    if (d.motivo === 'resultado_ilegivel') op.onLog(`[contas/conferencia-sombra] ${base}: monde_sb_conferencia_gravar devolveu formato inesperado — alarme não alterado.`)
    return Promise.resolve({ notificado: false, falha: null, novo: false })
  }

  const gravarPendente = async (base: BaseSombra, valor: string): Promise<boolean> => {
    try {
      // `monde_ct_controle_gravar` só aceita `ct_*`: a chave `sb_*` vai pelo set genérico do controle (0178).
      await chamar(op.db, 'monde_ingest_control_set', { p_chave: chaveAlarmePendenteSombra(base), p_valor: valor })
      return true
    } catch (e) {
      op.onLog(`[contas/conferencia-sombra] ${base}: não foi possível ${valor === '' ? 'limpar' : 'gravar'} ${chaveAlarmePendenteSombra(base)}: ${e instanceof Error ? e.message : String(e)}`)
      return false
    }
  }

  // 1. Reaplica, em TODA execução e ANTES de decidir "quando conferir", a decisão que falhou numa execução anterior
  //    (depois de gravada a conferência a base deixa de estar devida: sem isto a decisão ficaria presa).
  for (const base of BASES_SOMBRA) {
    try {
      const valor = await lerControle(op.db, chaveAlarmePendenteSombra(base))
      if (valor === null) continue
      const d = lerDecisaoPendenteSombra(valor, base)
      if (d === null) {
        op.onLog(`[contas/conferencia-sombra] ${base}: ${chaveAlarmePendenteSombra(base)} ilegível — mantido para análise.`)
        pendenteRetido.set(base, { msg: 'alarme pendente ilegível — mantido para análise', ilegivel: true })
        continue
      }
      if (d.acao === 'abrir' && d.em !== null && Date.now() - d.em > HORAS_PENDENTE_ABRIR_VELHO * 3_600_000) {
        // Abertura velha demais: o estado que ela descrevia pode já não valer (e a conferência de hoje decide de novo).
        op.onLog(`[contas/conferencia-sombra] ${base}: alarme pendente de abertura com mais de ${HORAS_PENDENTE_ABRIR_VELHO} h (${d.alarme.motivo === 'divergencia' ? d.alarme.reais : 0} divergência(s)) descartado.`)
        if (!(await gravarPendente(base, ''))) {
          pendenteRetido.set(base, { msg: 'alarme pendente velho descartado, mas a chave não pôde ser limpa', ilegivel: false })
        }
        continue
      }
      const r = await aplicar(base, d)
      if (r.falha !== null) {
        op.onLog(`[contas/conferencia-sombra] ${base}: reaplicação do alarme pendente falhou (${r.falha}) — mantido.`)
        pendenteRetido.set(base, { msg: `alarme pendente não reaplicado (${r.falha}) — mantido para a próxima execução`, ilegivel: false })
        continue
      }
      if (r.notificado) notificadoNaReaplicacao.add(base)
      if (!(await gravarPendente(base, ''))) {
        pendenteRetido.set(base, { msg: 'alarme pendente reaplicado, mas a chave não pôde ser limpa', ilegivel: false })
      }
    } catch (e) {
      op.onLog(`[contas/conferencia-sombra] ${base}: leitura do alarme pendente falhou: ${e instanceof Error ? e.message : String(e)}`)
      pendenteRetido.set(base, { msg: 'alarme pendente não pôde ser lido — verificar na próxima execução', ilegivel: false })
    }
  }

  // 2. Saúde (toda execução). Ilegível ⇒ exceção: nada se abre, resolve ou confere por palpite.
  const saude = lerSaude(await chamar(op.db, 'monde_sb_saude', {}))
  if (saude === null) throw new Error('retorno ilegível de monde_sb_saude — nada alterado')
  const av = avaliarSaude(saude)
  for (const tipo of ['principal', 'operacao'] as const) {
    const ultima = saude.regeneracao[tipo][0]
    const sem = ultima ? tabelasSemContagem(tipo, ultima) : []
    if (sem.length > 0) op.onLog(`[contas/conferencia-sombra] regeneração ${tipo}: contagem ausente ou não numérica em ${sem.join(', ')} — não avaliada para "encolheu".`)
  }
  const alarmesSaude = { abertos: 0, notificados: 0, resolvidos: 0, falhas: 0 }
  // Uma condição de saúde = (chave do incidente, alarme presente ou `null` para resolver). Promoção `pulado` nem entra.
  const condicoes: { chave: string; alarme: AlarmeSombraApi | null }[] = []
  for (const tipo of ['principal', 'operacao'] as const) {
    for (const [motivo, alarme] of [['parada', av.parada[tipo]], ['encolheu', av.encolheu[tipo]]] as const) {
      condicoes.push({ chave: chaveAlarmeSombra(motivo, tipo), alarme: alarme ?? null })
    }
  }
  for (const base of BASES_FONTE) {
    const aberto = av.promocaoEncolheu[base]
    if (aberto) condicoes.push({ chave: chaveAlarmeSombra('promocao_encolheu', base), alarme: aberto })
    else if (av.promocaoResolver.includes(base)) condicoes.push({ chave: chaveAlarmeSombra('promocao_encolheu', base), alarme: null })
  }
  for (const { chave, alarme } of condicoes) {
    try {
      const r = alarme ? await abrir(chave, alarme) : await resolver(chave)
      if (r.falha !== null) { alarmesSaude.falhas++; op.onLog(`[contas/conferencia-sombra] alarme ${chave}: ${r.falha} — será refeito na próxima execução.`) }
      else if (alarme) { if (r.novo) alarmesSaude.abertos++; if (r.notificado) alarmesSaude.notificados++ }
      else alarmesSaude.resolvidos++
    } catch (e) {
      alarmesSaude.falhas++
      op.onLog(`[contas/conferencia-sombra] alarme ${chave}: erro — ${e instanceof Error ? e.message : String(e)}`)
    }
  }

  // ── gravação + alarme por base (comum à Fase A e à Fase B) ──
  const finalizar = async (b: EmAndamento, faseBCortada: boolean) => {
    const itens = b.lido.divergentes.map((d, i) => {
      const c = b.classes[i]
      return { d, classe: (c === 'prova' ? 'nao_classificada' : c) as ClasseSombra, tentada: b.provaTentada[i] === true && c === 'nao_classificada' }
    })
    const resultado: Record<string, unknown> = {
      situacao: 'ok', truncado: b.lido.truncado, contagens: b.lido.contagens,
      divergentes: itens.map(({ d, classe, tentada }) => ({
        chave: d.chave, grao: d.grao, numero: d.numero, mes: d.mes, classe,
        lista_nominal: d.listaNominal, provisoria: d.provisoria,
        valor_upload: d.valorUpload, valor_sombra: d.valorSombra, diferenca: d.diferenca,
        // 0323: só `true` quando a Fase B de fato tentou provar o número e ele terminou não classificado — é o único
        // que conta para a 3ª execução sem prova (item que o prazo/orçamento não alcançou, ou sem Fase B, vai `false`).
        prova_tentada: tentada,
      })),
    }
    if (b.lido.janela && b.lido.janela.inicio) resultado.janela = { inicio: b.lido.janela.inicio, fim: b.lido.janela.fim }
    const g = lerGravacaoSombra(await chamar(op.db, 'monde_sb_conferencia_gravar', { p_base: b.base, p_resultado: resultado }))

    const conta = (c: ClasseSombra) => itens.filter((x) => x.classe === c)
    const semNum = (d: ItemSombra) => d.numero === null || d.grao === 'sem_numero_venda_mes'
    const semNumero = itens.filter((x) => x.classe === 'nao_classificada' && semNum(x.d)).length
    const naoClassificadas = itens.filter((x) => x.classe === 'nao_classificada' && !semNum(x.d))
    const reaisLocais = conta('real')
    const contagens: ContagensSombra = {
      divergentes: itens.length, truncado: b.lido.truncado, emTransito: conta('em_transito').length,
      reaisLocais: reaisLocais.length, listaNominal: conta('lista_nominal').length, provisoria: conta('provisoria').length,
      agregado: conta('agregado').length, semOperacao: conta('sem_operacao').length,
      semNumero, naoClassificadas: naoClassificadas.length, reais: g?.reais ?? null, reaisNovos: g?.reaisNovos ?? null,
    }
    const completa = !faseBCortada && !b.lido.truncado && naoClassificadas.length === 0
    // Amostra (só item COM número): reais primeiro; se a RPC promoveu "não classificadas" a real, elas completam.
    const comNumero = (x: { d: ItemSombra }) => x.d.numero !== null
    const fonteAmostra = g !== null && g.reais > reaisLocais.length ? [...reaisLocais, ...naoClassificadas] : reaisLocais
    const amostra = fonteAmostra.filter(comNumero).slice(0, AMOSTRA_NA_SOMBRA)
      .map((x) => linhaAmostraSombra(x.d as ItemSombra & { numero: string }))
    const semProva = g === null ? 0 : g.reaisSemProva ?? g.promovidas ?? Math.max(0, g.reais - reaisLocais.length)
    const decisao = decidirAlarmeSombra(b.base, g, completa, { emTransito: contagens.emTransito, amostra, semProva })

    const s = g === null
      ? saida(b.base, 'erro', 'retorno ilegível de monde_sb_conferencia_gravar', contagens)
      : saida(b.base, completa ? 'conferida' : 'parcial',
        completa ? null : b.lido.truncado ? 'lista truncada' : 'itens com número ainda não classificados', contagens)
    // A conferência já foi GRAVADA (a base deixa de estar devida): exceção ao aplicar o alarme vira `falha` e segue o ramo
    // do pendente — senão a decisão se perderia.
    let r: Aplicacao
    try { r = await aplicar(b.base, decisao) }
    catch (e) {
      op.onLog(`[contas/conferencia-sombra] ${b.base}: aplicar o alarme lançou: ${e instanceof Error ? e.message : String(e)}`)
      r = { notificado: false, falha: 'aplicar o alarme lançou', novo: false }
    }
    s.notificado = r.notificado
    if (decisao.acao !== 'nada') {
      const antigo = pendenteRetido.get(b.base)
      if (r.falha !== null) {
        // A decisão NÃO se perde: fica gravada (a base já saiu devida) e é reaplicada no início da próxima execução.
        const recuo = op.recuoPendenteMs ?? RECUO_PENDENTE_PADRAO_MS
        let gravado = false
        for (let t = 1; t <= TENTATIVAS_PENDENTE && !gravado; t++) {
          if (t > 1 && recuo > 0) await new Promise<void>((ok) => setTimeout(ok, recuo * (t - 1)))
          gravado = await gravarPendente(b.base, JSON.stringify({ ...decisao, em: new Date().toISOString() }))
        }
        op.onLog(`[contas/conferencia-sombra] ${b.base}: alarme não aplicado (${r.falha}) — decisão ${gravado ? 'gravada como pendente' : 'NÃO pôde ser gravada'}.`)
        s.situacao = 'erro'
        s.motivo = gravado
          ? 'conferência gravada, mas o alarme não foi aplicado — pendente para a próxima execução'
          : 'conferência gravada, mas o alarme não foi aplicado e a decisão pendente NÃO pôde ser gravada'
        if (antigo && !antigo.ilegivel) pendenteRetido.delete(b.base)
      } else if (antigo && !antigo.ilegivel && await gravarPendente(b.base, '')) {
        pendenteRetido.delete(b.base)   // decisão nova aplicada: supera o pendente antigo
      }
    }
    saidas.set(b.base, s)
  }

  // ── Fase A (só banco): conferir, prova, classificação estática ──
  const filaFaseB: EmAndamento[] = []
  for (const base of av.devidas) {
    try {
      const { fn, args } = conferirDe(base)
      const lido = lerConferirSombra(await chamar(op.db, fn, args))
      if (lido === null) {
        op.onLog(`[contas/conferencia-sombra] ${base}: ${fn} devolveu formato inesperado — nada alterado.`)
        saidas.set(base, saida(base, 'erro', `retorno ilegível de ${fn}`))
        continue
      }
      if (lido.situacao !== 'ok') {
        // Sem sombra/upload/janela: registra a execução parcial (não mexe em divergências nem em alarme).
        const parcial: Record<string, unknown> = { situacao: lido.situacao, divergentes: [] }
        if (lido.janela && lido.janela.inicio) parcial.janela = { inicio: lido.janela.inicio, fim: lido.janela.fim }
        await chamar(op.db, 'monde_sb_conferencia_gravar', { p_base: base, p_resultado: parcial })
        saidas.set(base, saida(base, 'parcial', lido.situacao))
        continue
      }
      const b: EmAndamento = {
        base, lido, classes: lido.divergentes.map(classificarEstatico), provaTentada: lido.divergentes.map(() => false),
        tUpload: null, corte: null, provas: new Map(),
      }
      const numeros = [...new Set(lido.divergentes.flatMap((d, i) => (b.classes[i] === 'prova' && d.numero !== null ? [d.numero] : [])))]
      if (numeros.length > 0) {
        const provas = await provaDe(op.db, base, numeros)
        if (provas === null) {
          // Sem prova legível: ausência de prova ≠ real.
          op.onLog(`[contas/conferencia-sombra] ${base}: monde_sb_prova devolveu formato inesperado — itens ficam não classificados.`)
          b.classes = b.classes.map((c) => (c === 'prova' ? 'nao_classificada' : c))
        } else if (provas.tUploadDivergente) {
          op.onLog(`[contas/conferencia-sombra] ${base}: o upload mudou durante as provas — nada gravado.`)
          saidas.set(base, saida(base, 'pulado', 'o upload mudou durante a conferência — nada gravado'))
          continue
        } else if (base === 'operacao' && lido.tUpload !== null && lido.tUpload !== provas.tUpload) {
          // LIMITAÇÃO registrada: só a Operação devolve `t_upload` no envelope do `conferir`; o `monde_sb_conferir` da 0319
          // (fluxo, centro, contas-receber) não devolve, e um upload novo entre o `conferir` e a prova nessas três bases
          // não é detectado aqui (só o intervalo prova→reprova, na Fase B, é).
          op.onLog(`[contas/conferencia-sombra] ${base}: o upload mudou entre o conferir e a prova — nada gravado.`)
          saidas.set(base, saida(base, 'pulado', 'o upload mudou durante a conferência — nada gravado'))
          continue
        } else {
          b.tUpload = provas.tUpload
          b.corte = provas.tUpload - folgaMs
          b.provas = provas.porNumero
          lido.divergentes.forEach((d, i) => {
            if (b.classes[i] !== 'prova' || d.numero === null) return
            const p = b.provas.get(d.numero) ?? PROVA_VAZIA
            if (base === 'operacao' && p.comissao) b.classes[i] = 'sem_operacao'   // D7/D11: contada, sem alarme
            else if (p.altInicio !== null && p.altInicio >= (b.corte as number)) b.classes[i] = 'em_transito'
          })
        }
      }
      if (b.classes.includes('prova')) filaFaseB.push(b)
      else await finalizar(b, false)
    } catch (e) {
      falhou(base, e)
    }
  }

  // ── Fase B (API): UMA aquisição do lock para todas as bases; tetos da v6.6.2 somados nesta execução ──
  let faseB: ResumoSombra['faseB'] = null
  if (filaFaseB.length > 0) {
    try {
      const orc: Orcamento = {
        releitura: tetos.releitura, numero: tetos.numero, logs: tetos.logs,
        logsCache: new Map(), busca: new Set(), relidas: new Set(),
      }
      // Falha POR BASE: a interrupção de uma não marca as outras como incompletas.
      const falhaBase = new Set<EmAndamento>()
      // Base cuja reprova falhou (ilegível/lançou): NUNCA decide pela prova velha — tudo o que dependia dela fica não classificado.
      const semReprova = new Set<EmAndamento>()
      // Base cujo `t_upload` mudou entre a 1ª prova e a reprova (upload novo no meio): não grava, segue devida.
      const mudouUpload = new Set<EmAndamento>()
      // Contas cuja releitura terminou SEM falha nesta execução (base do `prova_tentada`).
      const relidasOk = new Set<string>()
      let buscas = 0
      const registros: RegistroAlteracao[] = []

      const feito = await op.comApi(async (api) => {
        interface Cand { b: EmAndamento; idx: number; numero: string; dif: number }
        const cands: Cand[] = []
        for (const b of filaFaseB) {
          b.lido.divergentes.forEach((d, idx) => {
            if (b.classes[idx] === 'prova' && d.numero !== null) cands.push({ b, idx, numero: d.numero, dif: Math.abs(d.diferenca) })
          })
        }
        cands.sort((x, y) => y.dif - x.dif)   // prioridade: maior |diferença| primeiro, entre TODAS as bases

        // a. Releitura do detalhe e busca por número (só quem não tem conta no espelho), sob os tetos.
        const ids: string[] = []
        const basesDaReleitura = new Set<EmAndamento>()
        const buscaTentada = new Set<string>()
        for (const c of cands) {
          const contas = (c.b.provas.get(c.numero) ?? PROVA_VAZIA).contas
          if (contas.length === 0) {
            if (orc.busca.has(c.numero) || buscaTentada.has(c.numero) || orc.numero <= 0) continue
            orc.numero--
            buscaTentada.add(c.numero)
            buscas++
            try { await api.buscarPorNumero(c.numero); orc.busca.add(c.numero) }
            catch { falhaBase.add(c.b); op.onLog(`[contas/conferencia-sombra] ${c.b.base}: busca por número falhou para um item.`) }
            continue
          }
          for (const id of contas) {
            if (!orc.relidas.has(id)) {
              if (orc.releitura <= 0) break
              orc.releitura--
              orc.relidas.add(id)
              ids.push(id)
            }
            basesDaReleitura.add(c.b)
          }
        }
        if (ids.length > 0) {
          try {
            const r = await api.relerDetalhes(ids)
            if (r.falhas > 0) op.onLog(`[contas/conferencia-sombra] ${r.falhas} detalhe(s) não lido(s) na releitura`)
            // `relerDetalhes` não diz QUAIS ids falharam: lote com falhas conta como não lido para todos (conservador).
            else for (const id of ids) relidasOk.add(id)
          } catch (e) {
            for (const b of basesDaReleitura) falhaBase.add(b)
            op.onLog(`[contas/conferencia-sombra] releitura interrompida: ${e instanceof Error ? e.message : String(e)}`)
          }
        }

        // b. Prova de novo: o `det_lido_em` e a alteração conhecida da primeira chamada ficaram velhos (a releitura grava no espelho).
        for (const b of filaFaseB) {
          const numeros = [...new Set(cands.filter((c) => c.b === b).map((c) => c.numero))]
          try {
            const nova = await provaDe(op.db, b.base, numeros)
            if (nova === null) {
              falhaBase.add(b); semReprova.add(b)
              op.onLog(`[contas/conferencia-sombra] ${b.base}: monde_sb_prova (reprova) ilegível — itens ficam não classificados.`)
              continue
            }
            if (nova.tUpload !== b.tUpload || nova.tUploadDivergente) {
              mudouUpload.add(b)
              op.onLog(`[contas/conferencia-sombra] ${b.base}: o upload mudou durante a conferência — nada gravado.`)
              continue
            }
            for (const [n, p] of nova.porNumero) b.provas.set(n, p)
          } catch (e) {
            falhaBase.add(b); semReprova.add(b)
            op.onLog(`[contas/conferencia-sombra] ${b.base}: monde_sb_prova (reprova) falhou: ${e instanceof Error ? e.message : String(e)}`)
          }
        }

        // c. Decisão por (base, número) — a mesma da v6.6.2.
        const memo = new Map<string, { classe: ClasseSombra; tentada: boolean }>()
        const decidir = async (b: EmAndamento, numero: string): Promise<{ classe: ClasseSombra; tentada: boolean }> => {
          const p = b.provas.get(numero) ?? PROVA_VAZIA
          const corte = b.corte as number
          const tUpload = b.tUpload as number
          if (p.altInicio !== null && p.altInicio >= corte) return { classe: 'em_transito', tentada: false }
          // Nem no espelho nem depois da busca ⇒ o título do upload não existe na API; sem busca (teto/falha), não dá para dizer.
          if (p.contas.length === 0) {
            // `orc.busca` só recebe o número DEPOIS de a busca terminar sem lançar: falha/teto ⇒ não tentada.
            return { classe: orc.busca.has(numero) ? 'real' : 'nao_classificada', tentada: orc.busca.has(numero) }
          }
          // Espelho lido ANTES do upload não prova nada: ausência de prova ≠ real.
          let incerto = !(p.detLidoEm !== null && p.detLidoEm >= tUpload)
          let semResposta = false   // alguma conta sem resposta LEGÍVEL (/logs null ou sem orçamento)
          for (const conta of p.contas) {
            const inst = await instantesDaConta(orc, api, conta)   // cache por CONTA (o corte é por base)
            if (inst === 'sem_orcamento') { incerto = true; semResposta = true; break }
            if (inst === null) { incerto = true; semResposta = true; continue }
            const maior = maiorInstante(inst)
            if (maior >= corte) {
              const iso = new Date(maior).toISOString()
              registros.push({ conta_id: conta, inicio: iso, fim: iso, fonte: 'logs' })
              return { classe: 'em_transito', tentada: false }
            }
          }
          // "Tentada" = houve RESPOSTA LEGÍVEL para o número nesta execução: todas as contas responderam em /logs (lista) e
          // nenhuma releitura pedida para elas falhou. Tentativa que falhou (exceção, null, teto) NÃO conta para a 3ª execução.
          const releituraFalhou = p.contas.some((id) => orc.relidas.has(id) && !relidasOk.has(id))
          const tentada = !semResposta && !releituraFalhou
          return { classe: incerto ? 'nao_classificada' : 'real', tentada }
        }
        for (const c of cands) {
          if (mudouUpload.has(c.b)) continue
          if (semReprova.has(c.b)) { c.b.classes[c.idx] = 'nao_classificada'; c.b.provaTentada[c.idx] = false; continue }
          const k = `${c.b.base}\u0000${c.numero}`
          let r = memo.get(k)
          if (r === undefined) {
            try { r = await decidir(c.b, c.numero) }
            catch (e) {
              falhaBase.add(c.b)
              op.onLog(`[contas/conferencia-sombra] ${c.b.base}: decisão de um item falhou: ${e instanceof Error ? e.message : String(e)}`)
              r = { classe: 'nao_classificada', tentada: false }
            }
            memo.set(k, r)
          }
          c.b.classes[c.idx] = r.classe
          c.b.provaTentada[c.idx] = r.tentada
        }
        return true
      })

      if (feito === null) {
        // Sem lock (ou sem tempo para a Fase B): NÃO grava (gravar `nao_classificada` queimaria uma das 3 execuções sem
        // ter tentado); a base segue devida e a próxima hora tenta de novo com orçamento cheio.
        for (const b of filaFaseB) saidas.set(b.base, saida(b.base, 'pulado', 'lock da API do Monde não obtido (ou sem tempo para a Fase B)'))
      } else {
        faseB = {
          releituras: orc.relidas.size, logs: orc.logsCache.size, buscas, falha: falhaBase.size > 0,
        }
        if (registros.length > 0) {
          try { await chamar(op.db, 'monde_ct_alteracoes_registrar', { p_itens: registros }) }
          catch (e) { op.onLog(`[contas/conferencia-sombra] registro das alterações por /logs falhou: ${e instanceof Error ? e.message : String(e)}`) }
        }
        for (const b of filaFaseB) {
          if (mudouUpload.has(b)) { saidas.set(b.base, saida(b.base, 'pulado', 'o upload mudou durante a conferência — nada gravado')); continue }
          try { await finalizar(b, falhaBase.has(b)) }
          catch (e) { falhou(b.base, e) }
        }
      }
    } catch (e) {
      for (const b of filaFaseB) if (!saidas.has(b.base)) falhou(b.base, e)
    }
  }

  const bases = BASES_SOMBRA.map((b): SaidaBaseSombra => {
    const base = saidas.get(b)
      ?? (av.bloqueadas.includes(b) ? saida(b, 'bloqueada', 'a sombra encolheu — conferência suspensa até a próxima regeneração')
        : saida(b, 'nao_devida', null))
    if (notificadoNaReaplicacao.has(b)) base.notificado = true
    const p = pendenteRetido.get(b)
    if (!p) return base
    // Pendente retido (falhou/ilegível): a base sai `erro`, nunca "ok" por cima de um alarme não aplicado.
    const motivo = base.situacao === 'erro' && base.motivo ? `${p.msg}; ${base.motivo}` : p.msg
    return { ...base, situacao: 'erro', motivo: motivo.slice(0, 300) }
  })

  return {
    saude: {
      parada: { principal: !!av.parada.principal, operacao: !!av.parada.operacao },
      encolheu: { principal: !!av.encolheu.principal, operacao: !!av.encolheu.operacao },
      promocaoEncolheu: BASES_FONTE.filter((b) => !!av.promocaoEncolheu[b]),
      alarmes: alarmesSaude,
      linhasVendaSemOperacao: av.linhasVendaSemOperacao,
    },
    bases,
    faseB,
  }
}
