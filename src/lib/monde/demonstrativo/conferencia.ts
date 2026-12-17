import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { brasilia } from '../vendas-produto/carga'
import type { AlarmeIngestao, AlarmeSombraApi } from '@/lib/email/template'
import { fmtDataHoraSP } from '@/lib/fmt'
import { abrirIncidente, resolverIncidente, marcarNotificado } from '@/lib/ingestao/alarme'
import { enviarAlarmeIngestao } from '@/lib/email/alarme-ingestao'
import { chamar, lerControle, objeto, inteiro, numeroOuNulo, texto, instante } from '../contas/conferencia'
import {
  chaveAlarmeSombra, decidirAlarmeSombra, lerGravacaoSombra, AMOSTRA_NA_SOMBRA, HORAS_PARADA, TIPO_ALARME_SOMBRA,
} from '../contas/conferencia-sombra'

// Conferência, alarmes e bandeja do DEMONSTRATIVO pela API (v6.6.4, M6) — spec `docs/specs/v6-6-4-m4-m6-desenho.md` §3/§4.
// É um PASSO do modo `contas-conferencia` da rota (cron :05 horário), depois da conferência da sombra e isolado dela.
// Tudo é vigilância (alarme + registro); nenhuma tela lê daqui. Dois tempos:
//   1. A CADA HORA — bandeja de pares novos (D5): promoções da cópia `api` que trouxeram par novo viram um alarme
//      `par_novo_bandeja` (o do upload, mesmo texto), chave de EVENTO `demonstrativo-competencia:api:<id da promoção>`.
//      O cursor (`dem_par_novo_ultimo_id`) só avança DEPOIS de disparar.
//   2. 1×/DIA, a partir das 07h SP (controle `dem_conferencia_dia` = AAAA-MM-DD SP): conferir a sombra × upload,
//      gravar, alarme de ESTADO `divergencia:demonstrativo` (a regra da v6.6.3: `reais > 0` abre; completa sem real resolve),
//      saúde `parada:demonstrativo` e D6 (`ano_fechado_alterado` por ano, só com a chave em `api`).
//      O controle só é gravado se a conferência rodou ok E o alarme dela foi aplicado: senão a próxima hora tenta de novo
//      (a gravação da conferência é repetível; o alarme de estado é idempotente).
// NUNCA lança: erro de RPC/alarme vai para `resumo.erros`. Nada que seja descrição/nome entra em log, resumo ou e-mail:
// a amostra do e-mail usa só mês · GRUPO (lista fechada do Demonstrativo) · valores — nunca a descrição da linha.

export const BASE_CHAVE_DEMONSTRATIVO = 'demonstrativo-competencia' as const
export const BASE_CONFERENCIA_DEMONSTRATIVO = 'demonstrativo' as const
export const CONTROLE_PAR_NOVO = 'dem_par_novo_ultimo_id'
export const CONTROLE_CONFERENCIA_DIA = 'dem_conferencia_dia'
/** Hora (SP) a partir da qual a conferência diária pode rodar — depois do ciclo da madrugada e do upload da manhã. */
export const HORA_CONFERENCIA_DEMONSTRATIVO = 7

export interface ResumoConferenciaDemonstrativo {
  bandeja: { promocoes: number; alarmes: number }
  conferencia?: {
    situacao: string
    /** Só em `pulado`: `lock_ocupado` | `upload_em_curso`. */
    motivo?: string
    gravacao: { reais: number; reaisNovos: number } | null
    alarme: 'aberto' | 'mantido' | 'resolvido' | 'nenhum' | 'falhou'
  }
  ano_fechado?: { situacao: string; alterados: number; alarmes: number }
  saude?: { parada: boolean }
  erros: string[]
}

export interface OpcoesConferenciaDemonstrativo {
  db: MondeDb
  onLog?: (m: string) => void
  /** Relógio injetável (teste). */
  agora?: Date
  /** Camada de alarme injetável (teste); o padrão é a real. */
  alarme?: DependenciasAlarme
}

// ── Leitura dos retornos (ilegível ⇒ null; nunca vira "zero divergências") ───────────────────────────────────────────

type ClasseDem = 'lista_nominal' | 'em_transito' | 'real'
interface ItemDem { chave: string; mes: string | null; classe: ClasseDem; valorUpload: number | null; valorSombra: number | null }
interface RegeneracaoDem { agora: number; ultimaCompletaEm: number | null }
type LidoConferencia =
  | { situacao: 'ok'; truncado: boolean; itens: ItemDem[]; regeneracao: RegeneracaoDem | null }
  | { situacao: 'sem_sombra' | 'sem_upload'; regeneracao: RegeneracaoDem | null }
  /** `lock_ocupado` / `upload_em_curso`: a RPC não conferiu nada. Situação VÁLIDA (não é erro) — a próxima hora refaz. */
  | { situacao: 'pulado'; motivo: string | null; regeneracao: RegeneracaoDem | null }

function lerRegeneracao(v: unknown): RegeneracaoDem | null {
  const o = objeto(v)
  if (!o) return null
  const agora = instante(o.agora)
  if (agora === null) return null
  if (o.ultima_completa_em === null || o.ultima_completa_em === undefined) return { agora, ultimaCompletaEm: null }
  const t = instante(o.ultima_completa_em)
  return t === null ? null : { agora, ultimaCompletaEm: t }
}

/** `monde_sb_conferir_demonstrativo`. `null` = ilegível. */
export function lerConferenciaDemonstrativo(data: unknown): LidoConferencia | null {
  const o = objeto(data)
  if (!o) return null
  const regeneracao = lerRegeneracao(o.regeneracao)
  if (o.situacao === 'sem_sombra' || o.situacao === 'sem_upload') return { situacao: o.situacao, regeneracao }
  if (o.situacao === 'pulado') {
    // O motivo é lista fechada do SQL; qualquer outro texto não entra no resumo.
    const motivo = o.motivo === 'lock_ocupado' || o.motivo === 'upload_em_curso' ? o.motivo : null
    return { situacao: 'pulado', motivo, regeneracao }
  }
  if (o.situacao !== 'ok' || !Array.isArray(o.divergentes)) return null
  if (o.truncado !== undefined && typeof o.truncado !== 'boolean') return null
  const itens: ItemDem[] = []
  for (const el of o.divergentes) {
    const it = objeto(el)
    const chave = it ? texto(it.chave) : null
    const classe = it?.classe
    if (!it || !chave || (classe !== 'lista_nominal' && classe !== 'em_transito' && classe !== 'real')) return null
    const mes = typeof it.mes === 'string' && it.mes !== '' ? it.mes : null
    itens.push({ chave, mes, classe, valorUpload: numeroOuNulo(it.valor_upload), valorSombra: numeroOuNulo(it.valor_sombra) })
  }
  return { situacao: 'ok', truncado: o.truncado === true, itens, regeneracao }
}

interface AnoAlterado { ano: number; linhasAntes: number; linhasDepois: number; centavosAntes: number; centavosDepois: number }
/** `monde_sb_dem_ano_fechado`. `null` = ilegível. `situacao: 'upload'` (chave em upload) não traz `alterados`. */
export function lerAnoFechado(data: unknown): { situacao: string; alterados: AnoAlterado[] } | null {
  const o = objeto(data)
  if (!o || typeof o.situacao !== 'string') return null
  if (o.situacao === 'upload') return { situacao: o.situacao, alterados: [] }
  if (!Array.isArray(o.alterados)) return null
  const alterados: AnoAlterado[] = []
  for (const el of o.alterados) {
    const a = objeto(el)
    const antes = a ? objeto(a.antes) : null
    const depois = a ? objeto(a.depois) : null
    const ano = a ? inteiro(a.ano) : null
    if (!a || !antes || !depois || ano === null) return null
    const la = numeroOuNulo(antes.linhas), ca = numeroOuNulo(antes.centavos)
    const ld = numeroOuNulo(depois.linhas), cd = numeroOuNulo(depois.centavos)
    if (la === null || ca === null || ld === null || cd === null) return null
    alterados.push({ ano, linhasAntes: la, linhasDepois: ld, centavosAntes: ca, centavosDepois: cd })
  }
  return { situacao: o.situacao, alterados }
}

interface PromocaoComPar { id: number; paresNovos: number }
/** `monde_dem_promocoes_desde`. `null` = ilegível. Devolvidas em ordem crescente de id. */
export function lerPromocoes(data: unknown): PromocaoComPar[] | null {
  if (!Array.isArray(data)) return null
  const out: PromocaoComPar[] = []
  for (const el of data) {
    const o = objeto(el)
    const id = o ? inteiro(o.id) : null
    const pares = o ? inteiro(o.pares_novos) : null
    if (!o || id === null || pares === null) return null
    out.push({ id, paresNovos: pares })
  }
  return out.sort((a, b) => a.id - b.id)
}

const valorPt = (v: number | null) =>
  v === null ? '—' : v.toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 2 })

/** Linha da amostra do e-mail: `mês · grupo · upload × sombra`. A chave é `AAAA-MM|grupo|descricao`: a DESCRIÇÃO não sai. */
export function linhaAmostraDemonstrativo(it: ItemDem): string {
  const grupo = it.chave.split('|')[1] ?? '—'
  return `${it.mes ?? '—'} · ${grupo.slice(0, 60)} · ${valorPt(it.valorUpload)} × ${valorPt(it.valorSombra)}`
}

// ── Execução ─────────────────────────────────────────────────────────────────────────────────────────────────────────

export async function executarConferenciaDemonstrativo(op: OpcoesConferenciaDemonstrativo): Promise<ResumoConferenciaDemonstrativo> {
  const onLog = op.onLog ?? (() => {})
  const agora = op.agora ?? new Date()
  const alarmes: DependenciasAlarme = op.alarme ?? { abrirIncidente, resolverIncidente, marcarNotificado, enviarAlarmeIngestao }
  const resumo: ResumoConferenciaDemonstrativo = { bandeja: { promocoes: 0, alarmes: 0 }, erros: [] }
  const erro = (etapa: string, e: unknown) => {
    const msg = e instanceof Error ? e.message : String(e)
    onLog(`[demonstrativo/conferencia] ${etapa}: ${msg}`)
    resumo.erros.push(`${etapa}: ${msg}`.slice(0, 300))
  }

  /** Alarme de EVENTO (o mesmo mecanismo de `dispararAlarmeDeEvento`, com a camada injetável): abre, notifica se novo e
   *  RESOLVE em seguida. `false` = o incidente não pôde ser aberto (nada foi disparado). */
  const dispararEvento = async (alarme: AlarmeIngestao, chave: string): Promise<boolean> => {
    const aberto = await alarmes.abrirIncidente(alarme.tipo, chave, alarme)
    if (!aberto) return false
    try {
      if (aberto.novo) {
        const envio = await alarmes.enviarAlarmeIngestao(alarme)
        if (envio.ok) await alarmes.marcarNotificado(aberto.id)
        else onLog(`[demonstrativo/conferencia] envio do alarme "${alarme.tipo}" (${chave}) falhou — incidente ${aberto.id} fica pendente de notificação (o vigia reenvia): ${envio.erro}`)
      }
    } catch (e) {
      onLog(`[demonstrativo/conferencia] disparo do alarme "${alarme.tipo}" (${chave}) lançou — segue pendente de notificação: ${e instanceof Error ? e.message : String(e)}`)
    } finally {
      await alarmes.resolverIncidente(alarme.tipo, chave)
    }
    return true
  }

  /** Alarme de ESTADO `sombra_api`: `novo` = ESTA aplicação abriu um incidente que não existia. */
  type Aplicacao = { notificado: boolean; falha: string | null; novo: boolean }
  const abrirEstado = async (chave: string, alarme: AlarmeSombraApi): Promise<Aplicacao> => {
    const aberto = await alarmes.abrirIncidente(TIPO_ALARME_SOMBRA, chave, alarme)
    if (!aberto) return { notificado: false, falha: 'abrir o incidente falhou', novo: false }
    if (!aberto.novo) return { notificado: false, falha: null, novo: false }
    const envio = await alarmes.enviarAlarmeIngestao(alarme)
    if (!envio.ok) {
      onLog(`[demonstrativo/conferencia] envio do alarme "${TIPO_ALARME_SOMBRA}" (${chave}) falhou — incidente ${aberto.id} fica pendente de notificação (o vigia reenvia): ${envio.erro}`)
      return { notificado: false, falha: null, novo: true }
    }
    await alarmes.marcarNotificado(aberto.id)
    return { notificado: true, falha: null, novo: true }
  }
  const resolverEstado = async (chave: string): Promise<Aplicacao> => {
    const ok = await alarmes.resolverIncidente(TIPO_ALARME_SOMBRA, chave)
    return ok === false
      ? { notificado: false, falha: 'resolver o incidente falhou', novo: false }
      : { notificado: false, falha: null, novo: false }
  }

  // ── 1. Bandeja de pares novos (D5) — toda execução ──
  try {
    const bruto = await lerControle(op.db, CONTROLE_PAR_NOVO)
    const cursor = bruto === null ? 0 : inteiro(bruto)
    if (cursor === null) {
      erro('bandeja', new Error(`${CONTROLE_PAR_NOVO} ilegível — bandeja não avaliada`))
    } else {
      const lidas = lerPromocoes(await chamar(op.db, 'monde_dem_promocoes_desde', { p_id: cursor }))
      if (lidas === null) {
        erro('bandeja', new Error('retorno ilegível de monde_dem_promocoes_desde — nada alterado'))
      } else {
        for (const p of lidas) {
          if (p.paresNovos <= 0 || p.id <= cursor) continue
          const alarme: AlarmeIngestao = { tipo: 'par_novo_bandeja', cargaId: `API Monde · promoção ${p.id}`, paresNovos: p.paresNovos }
          const disparou = await dispararEvento(alarme, `${BASE_CHAVE_DEMONSTRATIVO}:api:${p.id}`)
          if (!disparou) { erro('bandeja', new Error(`abrir o incidente da promoção ${p.id} falhou — cursor mantido`)); break }
          resumo.bandeja.promocoes++
          resumo.bandeja.alarmes++
          // O cursor só avança DEPOIS de disparar; falha ao gravá-lo repete o alarme na hora seguinte (chave de evento
          // idempotente, mas o e-mail sairia de novo) — por isso para aqui.
          await chamar(op.db, 'monde_ingest_control_set', { p_chave: CONTROLE_PAR_NOVO, p_valor: String(p.id) })
        }
      }
    }
  } catch (e) {
    erro('bandeja', e)
  }

  // ── 2. Conferência diária (≥ 07h SP, 1×/dia) ──
  try {
    const sp = brasilia(agora)
    const hojeSP = sp.data
    const horaSP = Number(sp.dataHora.slice(11, 13))
    if (horaSP < HORA_CONFERENCIA_DEMONSTRATIVO) return resumo
    if ((await lerControle(op.db, CONTROLE_CONFERENCIA_DIA)) === hojeSP) return resumo

    let conferenciaOk = false
    let regeneracao: RegeneracaoDem | null = null

    // 2a. conferir → gravar → alarme de divergência. Erro aqui NÃO impede a saúde nem o D6 (são vigias independentes).
    try {
      const bruto = await chamar(op.db, 'monde_sb_conferir_demonstrativo', {})
      const lido = lerConferenciaDemonstrativo(bruto)
      if (lido === null) {
        erro('conferencia', new Error('retorno ilegível de monde_sb_conferir_demonstrativo — nada alterado'))
      } else {
        regeneracao = lido.regeneracao
        if (lido.situacao === 'pulado') {
          // Nada foi conferido (lock ocupado / upload em curso): sem erro, sem gravar a conferência, sem marcar o dia
          // (`conferenciaOk` fica falso ⇒ a próxima hora refaz). A `regeneracao` segue valendo para a saúde (2b).
          resumo.conferencia = { situacao: 'pulado', ...(lido.motivo === null ? {} : { motivo: lido.motivo }), gravacao: null, alarme: 'nenhum' }
        } else if (lido.situacao !== 'ok') {
          // Sem sombra/upload não há o que conferir nem gravar: segue devida (a próxima hora tenta de novo).
          resumo.conferencia = { situacao: lido.situacao, gravacao: null, alarme: 'nenhum' }
        } else {
          // O resultado do banco vai à RPC de gravação COMO VEIO (a classificação — lista nominal, em trânsito, real — é do SQL).
          const resultado: Record<string, unknown> = { ...objeto(bruto) }
          delete resultado.regeneracao   // é do alarme de saúde (abaixo), não do registro da conferência
          const g = lerGravacaoSombra(await chamar(op.db, 'monde_sb_conferencia_gravar', {
            p_base: BASE_CONFERENCIA_DEMONSTRATIVO, p_resultado: resultado,
          }))
          const reais = lido.itens.filter((i) => i.classe === 'real')
          const completa = !lido.truncado
          const decisao = decidirAlarmeSombra(BASE_CONFERENCIA_DEMONSTRATIVO, g, completa, {
            emTransito: lido.itens.filter((i) => i.classe === 'em_transito').length,
            amostra: reais.slice(0, AMOSTRA_NA_SOMBRA).map(linhaAmostraDemonstrativo),
            semProva: 0,
          })
          resumo.conferencia = { situacao: 'ok', gravacao: g === null ? null : { reais: g.reais, reaisNovos: g.reaisNovos }, alarme: 'nenhum' }
          if (g === null) {
            erro('conferencia', new Error('retorno ilegível de monde_sb_conferencia_gravar — alarme não alterado'))
          } else {
            const chave = chaveAlarmeSombra('divergencia', BASE_CONFERENCIA_DEMONSTRATIVO)
            let r: Aplicacao | null = null
            if (decisao.acao === 'abrir') r = await abrirEstado(chave, decisao.alarme)
            else if (decisao.acao === 'resolver') r = await resolverEstado(chave)
            if (r === null) {
              // Lista truncada sem real: a conferência rodou e foi gravada; o alarme fica como está (não abre nem resolve).
              resumo.conferencia.alarme = 'nenhum'
              conferenciaOk = true
            } else if (r.falha !== null) {
              resumo.conferencia.alarme = 'falhou'
              erro('conferencia', new Error(`${r.falha} — a conferência de hoje será refeita na próxima hora`))
            } else {
              resumo.conferencia.alarme = decisao.acao === 'resolver' ? 'resolvido' : r.novo ? 'aberto' : 'mantido'
              conferenciaOk = true
            }
          }
        }
      }
    } catch (e) {
      erro('conferencia', e)
    }

    // 2b. Saúde: sem regeneração ok E completa há > HORAS_PARADA h ⇒ `parada:demonstrativo`. `sem_sombra` (nunca regenerou)
    //     já vem com `ultima_completa_em` nulo. Sem leitura legível da regeneração, nada abre nem resolve.
    try {
      if (regeneracao === null) {
        onLog('[demonstrativo/conferencia] saúde: o envelope da conferência não trouxe `regeneracao` legível — alarme de parada não alterado.')
      } else {
        const chave = chaveAlarmeSombra('parada', 'demonstrativo')
        const idade = regeneracao.ultimaCompletaEm === null ? null : regeneracao.agora - regeneracao.ultimaCompletaEm
        const parada = idade === null || idade > HORAS_PARADA * 3_600_000
        const r = parada
          ? await abrirEstado(chave, {
            tipo: TIPO_ALARME_SOMBRA, motivo: 'parada', alvo: 'demonstrativo',
            horasSemRegenerar: idade === null ? null : Math.floor(idade / 3_600_000),
            ultimaRegeneracaoEm: regeneracao.ultimaCompletaEm === null ? null : fmtDataHoraSP(new Date(regeneracao.ultimaCompletaEm).toISOString()),
          })
          : await resolverEstado(chave)
        resumo.saude = { parada }
        if (r.falha !== null) erro('saude', new Error(`${r.falha} — será refeito na próxima hora`))
      }
    } catch (e) {
      erro('saude', e)
    }

    // 2c. D6: ano fechado alterado na cópia `api` (com a chave em `upload` a RPC devolve `situacao: 'upload'` e nada se faz;
    //     o alarme do upload segue no caminho da carga). A foto é atualizada pela própria RPC, então roda uma vez por dia.
    try {
      const a = lerAnoFechado(await chamar(op.db, 'monde_sb_dem_ano_fechado', {}))
      if (a === null) {
        erro('ano_fechado', new Error('retorno ilegível de monde_sb_dem_ano_fechado — nada alterado'))
      } else {
        resumo.ano_fechado = { situacao: a.situacao, alterados: a.alterados.length, alarmes: 0 }
        for (const x of a.alterados) {
          const alarme: AlarmeIngestao = {
            tipo: 'ano_fechado_alterado', base: BASE_CHAVE_DEMONSTRATIVO, ano: x.ano,
            linhasAntes: x.linhasAntes, linhasDepois: x.linhasDepois, centavosAntes: x.centavosAntes, centavosDepois: x.centavosDepois,
            cargaId: `API Monde · ${hojeSP}`,
          }
          if (await dispararEvento(alarme, `${BASE_CHAVE_DEMONSTRATIVO}:${x.ano}:api:${hojeSP}`)) resumo.ano_fechado.alarmes++
          else erro('ano_fechado', new Error(`abrir o incidente do ano ${x.ano} falhou`))
        }
      }
    } catch (e) {
      erro('ano_fechado', e)
    }

    // 2d. Só marca o dia se a conferência rodou ok (e o alarme dela foi aplicado).
    if (conferenciaOk) {
      await chamar(op.db, 'monde_ingest_control_set', { p_chave: CONTROLE_CONFERENCIA_DIA, p_valor: hojeSP })
    }
  } catch (e) {
    erro('conferencia', e)
  }
  return resumo
}
