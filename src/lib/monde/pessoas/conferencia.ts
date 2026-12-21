import type { MondeDb } from '../ingest'
import type { DependenciasAlarme } from '../vendas-produto/conferencia'
import { brasilia } from '../vendas-produto/carga'
import type { AlarmeSombraApi } from '@/lib/email/template'
import { fmtDataHoraSP } from '@/lib/fmt'
import { abrirIncidente, resolverIncidente, marcarNotificado } from '@/lib/ingestao/alarme'
import { enviarAlarmeIngestao } from '@/lib/email/alarme-ingestao'
import { chamar, lerControle, objeto, texto } from '../contas/conferencia'
import {
  chaveAlarmeSombra, decidirAlarmeSombra, lerGravacaoSombra, AMOSTRA_NA_SOMBRA, HORAS_PARADA, TIPO_ALARME_SOMBRA,
} from '../contas/conferencia-sombra'
import { instanteDeControle, CONTROLE_PESSOA_COMPLETA_EM } from './carga'

// Conferência e alarmes de PESSOAS pela API (v6.6.5, D5; desenho §5). É um PASSO do modo `contas-conferencia` da rota (cron
// :05 horário), depois dos passos da sombra e do Demonstrativo e ISOLADO deles. 1×/DIA, a partir das 07h SP (controle
// `pessoa_conferencia_dia` = AAAA-MM-DD SP):
//   1. `monde_sb_conferir_pessoas` (o que o faturamento receberia com a chave em api × o que recebe hoje, em upload) →
//      se `ok`, `monde_sb_conferencia_gravar('pessoas', …)` → alarme de ESTADO `divergencia:pessoas` pelos mesmos helpers
//      da sombra (`reais > 0` abre; completa sem real resolve). `sem_sombra`/`sem_upload` = nada a conferir: sem alarme e
//      sem marcar o dia (a próxima hora tenta de novo). `vinculo_manual`/`vinculo_auto`/`em_transito` nunca alarmam.
//   2. Saúde `parada:pessoas`: última passada COMPLETA (`pessoa_passada_completa_em`) há mais de 28 h. Antes de a 1ª passada
//      fechar, sem alarme.
// O dia só é marcado se a conferência rodou ok E o alarme dela foi aplicado.
// NUNCA lança: erro de RPC/alarme vai para `resumo.erros`. PII: a amostra do e-mail usa só `numero` (código do Monde),
// `grao` (nomes dos CAMPOS que divergem) e classe — nunca nome ou documento (a chave `p:<md5>` também não sai).

export const BASE_CONFERENCIA_PESSOAS = 'pessoas' as const
export const CONTROLE_PESSOA_CONFERENCIA_DIA = 'pessoa_conferencia_dia'
/** Hora (SP) a partir da qual a conferência diária pode rodar. */
export const HORA_CONFERENCIA_PESSOAS = 7

export interface ResumoConferenciaPessoas {
  conferencia?: {
    situacao: string
    gravacao: { reais: number; reaisNovos: number } | null
    alarme: 'aberto' | 'mantido' | 'resolvido' | 'nenhum' | 'falhou'
  }
  saude?: { parada: boolean }
  erros: string[]
}

export interface OpcoesConferenciaPessoas {
  db: MondeDb
  onLog?: (m: string) => void
  /** Relógio injetável (teste). */
  agora?: Date
  /** Camada de alarme injetável (teste); o padrão é a real. */
  alarme?: DependenciasAlarme
}

type ClassePessoa = 'em_transito' | 'real' | 'vinculo_manual' | 'vinculo_auto'
const CLASSES: ReadonlySet<string> = new Set<ClassePessoa>(['em_transito', 'real', 'vinculo_manual', 'vinculo_auto'])
interface ItemPessoa { numero: string | null; grao: string; classe: ClassePessoa }
type LidoConferencia =
  | { situacao: 'ok'; truncado: boolean; itens: ItemPessoa[] }
  | { situacao: 'sem_sombra' | 'sem_upload' }

/** `monde_sb_conferir_pessoas`. `null` = ilegível (nunca vira "zero divergências"). */
export function lerConferenciaPessoas(data: unknown): LidoConferencia | null {
  const o = objeto(data)
  if (!o) return null
  if (o.situacao === 'sem_sombra' || o.situacao === 'sem_upload') return { situacao: o.situacao }
  if (o.situacao !== 'ok' || !Array.isArray(o.divergentes)) return null
  if (o.truncado !== undefined && typeof o.truncado !== 'boolean') return null
  const itens: ItemPessoa[] = []
  for (const el of o.divergentes) {
    const it = objeto(el)
    const chave = it ? texto(it.chave) : null
    const grao = it ? texto(it.grao) : null
    const classe = it?.classe
    if (!it || !chave || !grao || typeof classe !== 'string' || !CLASSES.has(classe)) return null
    const numero = typeof it.numero === 'string' && it.numero !== '' ? it.numero : null
    itens.push({ numero, grao, classe: classe as ClassePessoa })
  }
  return { situacao: 'ok', truncado: o.truncado === true, itens }
}

/** Linha da amostra do e-mail: `código no Monde · campos que divergem · classe`. Nunca nome nem documento. */
export function linhaAmostraPessoas(it: ItemPessoa): string {
  return `${(it.numero ?? '—').slice(0, 20)} · ${it.grao.slice(0, 80)} · ${it.classe}`
}

export async function executarConferenciaPessoas(op: OpcoesConferenciaPessoas): Promise<ResumoConferenciaPessoas> {
  const onLog = op.onLog ?? (() => {})
  const agora = op.agora ?? new Date()
  const alarmes: DependenciasAlarme = op.alarme ?? { abrirIncidente, resolverIncidente, marcarNotificado, enviarAlarmeIngestao }
  const resumo: ResumoConferenciaPessoas = { erros: [] }
  const erro = (etapa: string, e: unknown) => {
    const msg = e instanceof Error ? e.message : String(e)
    onLog(`[pessoas/conferencia] ${etapa}: ${msg}`)
    resumo.erros.push(`${etapa}: ${msg}`.slice(0, 300))
  }

  /** Alarme de ESTADO `sombra_api`: `novo` = ESTA aplicação abriu um incidente que não existia. */
  type Aplicacao = { notificado: boolean; falha: string | null; novo: boolean }
  const abrirEstado = async (chave: string, alarme: AlarmeSombraApi): Promise<Aplicacao> => {
    const aberto = await alarmes.abrirIncidente(TIPO_ALARME_SOMBRA, chave, alarme)
    if (!aberto) return { notificado: false, falha: 'abrir o incidente falhou', novo: false }
    if (!aberto.novo) return { notificado: false, falha: null, novo: false }
    const envio = await alarmes.enviarAlarmeIngestao(alarme)
    if (!envio.ok) {
      onLog(`[pessoas/conferencia] envio do alarme "${TIPO_ALARME_SOMBRA}" (${chave}) falhou — incidente ${aberto.id} fica pendente de notificação (o vigia reenvia): ${envio.erro}`)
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

  try {
    const sp = brasilia(agora)
    const hojeSP = sp.data
    const horaSP = Number(sp.dataHora.slice(11, 13))
    if (horaSP < HORA_CONFERENCIA_PESSOAS) return resumo
    if ((await lerControle(op.db, CONTROLE_PESSOA_CONFERENCIA_DIA)) === hojeSP) return resumo

    let conferenciaOk = false

    // 1. conferir → gravar → alarme de divergência. Erro aqui NÃO impede a saúde (vigias independentes).
    try {
      const bruto = await chamar(op.db, 'monde_sb_conferir_pessoas', {})
      const lido = lerConferenciaPessoas(bruto)
      if (lido === null) {
        erro('conferencia', new Error('retorno ilegível de monde_sb_conferir_pessoas — nada alterado'))
      } else if (lido.situacao !== 'ok') {
        // Sem espelho completo / sem upload: nada a conferir nem a gravar; o dia segue devido (a próxima hora tenta de novo).
        resumo.conferencia = { situacao: lido.situacao, gravacao: null, alarme: 'nenhum' }
      } else {
        // O resultado do banco vai à RPC de gravação COMO VEIO (a classificação é do SQL).
        const g = lerGravacaoSombra(await chamar(op.db, 'monde_sb_conferencia_gravar', {
          p_base: BASE_CONFERENCIA_PESSOAS, p_resultado: { ...objeto(bruto) },
        }))
        const reais = lido.itens.filter((i) => i.classe === 'real')
        const decisao = decidirAlarmeSombra(BASE_CONFERENCIA_PESSOAS, g, !lido.truncado, {
          emTransito: lido.itens.filter((i) => i.classe === 'em_transito').length,
          amostra: reais.slice(0, AMOSTRA_NA_SOMBRA).map(linhaAmostraPessoas),
          semProva: 0,
        })
        resumo.conferencia = { situacao: 'ok', gravacao: g === null ? null : { reais: g.reais, reaisNovos: g.reaisNovos }, alarme: 'nenhum' }
        if (g === null) {
          erro('conferencia', new Error('retorno ilegível de monde_sb_conferencia_gravar — alarme não alterado'))
        } else {
          const chave = chaveAlarmeSombra('divergencia', BASE_CONFERENCIA_PESSOAS)
          let r: Aplicacao | null = null
          if (decisao.acao === 'abrir') r = await abrirEstado(chave, decisao.alarme)
          else if (decisao.acao === 'resolver') r = await resolverEstado(chave)
          if (r === null) {
            // Lista truncada sem real: conferida e gravada; o alarme fica como está.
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
    } catch (e) {
      erro('conferencia', e)
    }

    // 2. Saúde: última passada completa há > 28 h ⇒ `parada:pessoas`. Sem nenhuma passada completa ainda: sem alarme.
    try {
      const completaEm = instanteDeControle(await lerControle(op.db, CONTROLE_PESSOA_COMPLETA_EM))
      if (completaEm === null) {
        onLog('[pessoas/conferencia] saúde: sem passada completa registrada — alarme de parada não alterado.')
      } else {
        const chave = chaveAlarmeSombra('parada', 'pessoas')
        const idade = agora.getTime() - completaEm
        const parada = idade > HORAS_PARADA * 3_600_000
        const r = parada
          ? await abrirEstado(chave, {
            tipo: TIPO_ALARME_SOMBRA, motivo: 'parada', alvo: 'pessoas',
            horasSemRegenerar: Math.floor(idade / 3_600_000),
            ultimaRegeneracaoEm: fmtDataHoraSP(new Date(completaEm).toISOString()),
          })
          : await resolverEstado(chave)
        resumo.saude = { parada }
        if (r.falha !== null) erro('saude', new Error(`${r.falha} — será refeito na próxima hora`))
      }
    } catch (e) {
      erro('saude', e)
    }

    // 3. Só marca o dia se a conferência rodou ok (e o alarme dela foi aplicado).
    if (conferenciaOk) {
      await chamar(op.db, 'monde_ingest_control_set', { p_chave: CONTROLE_PESSOA_CONFERENCIA_DIA, p_valor: hojeSP })
    }
  } catch (e) {
    erro('conferencia', e)
  }
  return resumo
}
